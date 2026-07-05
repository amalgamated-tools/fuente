//
//  ExportViewModel.swift
//  Fuente
//
//  UI-facing orchestrator: owns published state for the export screen and
//  coordinates HealthKitService (fetch), HealthRecordMapper (HK -> proto),
//  and ExportClient (network). Contains no HealthKit or URLSession calls
//  of its own.
//

import Foundation
import HealthKit
import SwiftProtobuf

@MainActor
final class ExportViewModel: ObservableObject {
    @Published var isAuthorized = false
    @Published var isExporting = false
    @Published var statusMessage = "Ready"
    @Published var exportProgress: Double = 0.0 // Tracks between 0.0 and 1.0

    let healthKit: HealthKitService
    let client: ExportClient

    // Holds the in-flight export so it can be cancelled from the UI.
    private var exportTask: Task<Void, Never>?
    private var exportGeneration: UInt64 = 0

    init(healthKit: HealthKitService = HealthKitService(), client: ExportClient = ExportClient()) {
        self.healthKit = healthKit
        self.client = client
    }

    func requestAuthorization() async {
        do {
            try await healthKit.requestAuthorization()
            self.isAuthorized = true
            self.statusMessage = "Authorized successfully."
        } catch let error as HealthKitServiceError {
            self.statusMessage = error.localizedDescription
        } catch {
            self.statusMessage = "Authorization failed: \(error.localizedDescription)"
        }
    }

    #if DEBUG
    func seedSampleData() async {
        do {
            let count = try await healthKit.seedSampleData()
            self.statusMessage = "✅ Seeded \(count) sample records."
        } catch let error as HealthKitServiceError {
            self.statusMessage = error.localizedDescription
        } catch {
            self.statusMessage = "Seeding failed: \(error.localizedDescription)"
        }
    }
    #endif

    // Kicks off an export, retaining the Task so it can be cancelled.
    func startExport() {
        exportTask?.cancel()
        exportGeneration &+= 1
        let generation = exportGeneration
        exportTask = Task { [weak self] in
            _ = await self?.exportAllData(generation: generation)
            if self?.exportGeneration == generation {
                self?.exportTask = nil
            }
        }
    }

    // Cancels an in-flight export; the task itself resets UI state on exit.
    func cancelExport() {
        exportTask?.cancel()
    }

    func exportAllData(generation: UInt64) async -> Data? {
        self.isExporting = true
        self.exportProgress = 0.0

        let typesToRead = healthKit.typesToRead.sorted { $0.identifier < $1.identifier }
        var allRecords = [Health_HealthRecord]()
        var failedTypes = [String]()
        let totalTypes = Double(typesToRead.count)
        for (index, sampleType) in typesToRead.enumerated() {
if Task.isCancelled {
    self.isExporting = false
    self.statusMessage = "Export cancelled."
    return nil
}
if exportGeneration != generation {
    return nil
}

            // Strip the HK identifier prefix for a human-readable status line;
            // the raw identifier is what goes over the wire.
            let friendlyName = sampleType.identifier
                .replacingOccurrences(of: "HKQuantityTypeIdentifier", with: "")
                .replacingOccurrences(of: "HKCategoryTypeIdentifier", with: "")

            self.statusMessage = "Processing \(friendlyName)..."

            do {
                let samples = try await healthKit.fetchSamples(for: sampleType)
                allRecords.append(contentsOf: samples.compactMap(HealthRecordMapper.record(from:)))
            } catch {
                failedTypes.append(friendlyName)
            }

            // Update fractional progress (e.g., 1/4 = 0.25, 2/4 = 0.50...)
            self.exportProgress = Double(index + 1) / totalTypes
        }

        if !failedTypes.isEmpty {
            self.isExporting = false
            self.statusMessage = "Export aborted — failed to read: \(failedTypes.joined(separator: ", "))"
            return nil
        }

        self.statusMessage = "Serializing to Protobuf format..."

        // Construct the top-level Protobuf export payload
        var payload = Health_HealthExportPayload()
        payload.userID = Bundle.main.bundleIdentifier ?? "unknown"
        payload.records = allRecords

        let binaryData: Data
        do {
            binaryData = try payload.serializedData()
        } catch {
            self.isExporting = false
            self.statusMessage = Task.isCancelled ? "Export cancelled." : "Protobuf serialization failed."
            print("Serialization error: \(error)")
            return nil
        }

        self.statusMessage = "Streaming bytes to Home Lab..."

        if exportGeneration != generation {
            return nil
        }
        if Task.isCancelled {
            self.isExporting = false
            self.statusMessage = "Export cancelled."
            return nil
        }

        do {
            let serverReply = try await client.upload(binaryData)

            if exportGeneration != generation {
                return nil
            }
            if Task.isCancelled {
                self.isExporting = false
                self.statusMessage = "Export cancelled."
                return nil
            }

    self.statusMessage = "🚀 Success: \(serverReply)"
    self.isExporting = false
    return binaryData

} catch let clientError as ExportClientError {
    if exportGeneration != generation {
        return nil
    }
    self.isExporting = false
    self.statusMessage = "❌ \(clientError.localizedDescription)"
    return nil
} catch let urlError as URLError {
    if exportGeneration != generation {
        return nil
    }
    // Network-layer failure (server down, unreachable host, cancelled, etc.)
    self.isExporting = false
    if urlError.code == .cancelled || Task.isCancelled {
        self.statusMessage = "Export cancelled."
    } else {
        self.statusMessage = "❌ Network error: \(urlError.localizedDescription)"
        print("Network error (\(urlError.code.rawValue)): \(urlError)")
    }
    return nil
} catch {
    if exportGeneration != generation {
        return nil
    }
    self.isExporting = false
    self.statusMessage = "❌ Upload failed: \(error.localizedDescription)"
    print("Upload error: \(error)")
    return nil
}
        }
    }
}
