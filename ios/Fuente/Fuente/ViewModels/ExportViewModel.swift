//
//  ExportViewModel.swift
//  Fuente
//
//  UI-facing orchestrator: owns published state for the export screen and
//  coordinates HealthKitService (fetch), HealthRecordMapper (HK -> proto),
//  and ExportClient (network). Contains no HealthKit or URLSession calls
//  of its own.
//

import Combine
import Foundation
import HealthKit
import OSLog
import SwiftProtobuf

@MainActor
final class ExportViewModel: ObservableObject {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.fuente", category: "Export")

    @Published var isAuthorized = false
    @Published var isExporting = false
    @Published var statusMessage = "Ready"
    @Published var exportProgress: Double = 0.0 // Tracks between 0.0 and 1.0

    let healthKit: any HealthKitServiceProtocol
    let client: any ExportClientProtocol

    // Holds the in-flight export so it can be cancelled from the UI.
    private var exportTask: Task<Void, Never>?
    private var exportGeneration: UInt64 = 0

    // A parameterless initializer (rather than default argument values, which
    // are evaluated in a nonisolated context) so the MainActor-isolated
    // dependencies can be constructed in the MainActor-isolated body.
    convenience init() {
        self.init(healthKit: HealthKitService(), client: ExportClient())
    }

    init(healthKit: any HealthKitServiceProtocol, client: any ExportClientProtocol) {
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
        guard let service = healthKit as? HealthKitService else { return }
        do {
            let count = try await service.seedSampleData()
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

    // Cancels an in-flight export and resets UI state immediately.
    func cancelExport() {
        exportTask?.cancel()
        self.isExporting = false
        self.exportProgress = 0.0
        self.statusMessage = "Export cancelled."
    }

    func exportAllData(generation: UInt64) async -> Data? {
        guard exportGeneration == generation else { return nil }
        self.isExporting = true
        self.exportProgress = 0.0

        // Re-request authorization before every export. HealthKit only
        // presents UI for types whose status is still "not determined" (e.g.
        // types added to typesToRead after the user first granted access) and
        // returns immediately otherwise — without this, queries for those
        // types fail with "Authorization not determined".
        do {
            try await healthKit.requestAuthorization()
        } catch {
            guard exportGeneration == generation else { return nil }
            self.isExporting = false
            self.statusMessage = "Export aborted — authorization failed: \(error.localizedDescription)"
            Self.logger.error("Authorization failed before export: \(error.localizedDescription)")
            return nil
        }
        guard exportGeneration == generation, !Task.isCancelled else {
            return cancelIfOwned(generation: generation)
        }

        let typesToRead = healthKit.typesToRead.sorted { $0.identifier < $1.identifier }
        var allRecords = [Health_HealthRecord]()
        var failedTypes = [String]()
        let totalTypes = Double(typesToRead.count)

        for (index, sampleType) in typesToRead.enumerated() {
            guard exportGeneration == generation, !Task.isCancelled else {
                return cancelIfOwned(generation: generation)
            }

            let friendlyName = sampleType.identifier
                .replacingOccurrences(of: "HKQuantityTypeIdentifier", with: "")
                .replacingOccurrences(of: "HKCategoryTypeIdentifier", with: "")

            self.statusMessage = "Processing \(friendlyName)..."

            do {
                let samples = try await healthKit.fetchSamples(for: sampleType)
                guard exportGeneration == generation, !Task.isCancelled else {
                    return cancelIfOwned(generation: generation)
                }
                // Map off the main actor: HealthRecordMapper is a pure,
                // `nonisolated` transform, so a full history won't stall the UI.
                let mapped = await Task.detached(priority: .userInitiated) {
                    samples.compactMap(HealthRecordMapper.record(from:))
                }.value
                allRecords.append(contentsOf: mapped)
            } catch {
                Self.logger.error("Failed to fetch \(friendlyName): \(error.localizedDescription)")
                failedTypes.append(friendlyName)
            }

            self.exportProgress = Double(index + 1) / totalTypes
        }

        guard exportGeneration == generation, !Task.isCancelled else {
            return cancelIfOwned(generation: generation)
        }

        if !failedTypes.isEmpty {
            guard exportGeneration == generation else { return nil }
            self.isExporting = false
            self.statusMessage = "Export aborted — failed to read: \(failedTypes.joined(separator: ", "))"
            return nil
        }

        self.statusMessage = "Serializing to Protobuf format..."

        // Assemble and serialize off the main actor — for a full export this is
        // the largest single chunk of CPU work and would otherwise block the UI.
        let records = allRecords
        let userID = Bundle.main.bundleIdentifier ?? "unknown"

        let binaryData: Data
        do {
            binaryData = try await Task.detached(priority: .userInitiated) {
                var payload = Health_HealthExportPayload()
                payload.userID = userID
                payload.records = records
                return try payload.serializedData()
            }.value
        } catch {
            guard exportGeneration == generation else { return nil }
            self.isExporting = false
            self.statusMessage = "Protobuf serialization failed."
            Self.logger.error("Serialization error: \(error.localizedDescription)")
            return nil
        }

        self.statusMessage = "Streaming bytes to Home Lab..."

        guard exportGeneration == generation, !Task.isCancelled else {
            return cancelIfOwned(generation: generation)
        }

        do {
            let serverReply = try await client.upload(binaryData)

            guard exportGeneration == generation else { return nil }

            self.statusMessage = "🚀 Success: \(serverReply)"
            self.isExporting = false
            return binaryData
        } catch let clientError as ExportClientError {
            guard exportGeneration == generation else { return nil }
            self.isExporting = false
            self.statusMessage = "❌ \(clientError.localizedDescription)"
            return nil
        } catch let urlError as URLError {
            guard exportGeneration == generation else { return nil }
            self.isExporting = false
            if urlError.code == .cancelled || Task.isCancelled {
                self.statusMessage = "Export cancelled."
            } else {
                self.statusMessage = "❌ Network error: \(urlError.localizedDescription)"
                Self.logger.error("Network error (\(urlError.code.rawValue)): \(urlError.localizedDescription)")
            }
            return nil
        } catch {
            guard exportGeneration == generation else { return nil }
            self.isExporting = false
            self.statusMessage = "❌ Upload failed: \(error.localizedDescription)"
            Self.logger.error("Upload error: \(error.localizedDescription)")
            return nil
        }
    }

    private func cancelIfOwned(generation: UInt64) -> Data? {
        guard exportGeneration == generation else { return nil }
        self.isExporting = false
        self.exportProgress = 0.0
        self.statusMessage = "Export cancelled."
        return nil
    }
}
