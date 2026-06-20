import Foundation
import Combine
import HealthKit
import SwiftProtobuf

@MainActor
class HealthKitManager: ObservableObject {
    let healthStore = HKHealthStore()
    
    @Published var isAuthorized = false
    @Published var isExporting = false
    @Published var statusMessage = "Ready"
    @Published var exportProgress: Double = 0.0 // Tracks between 0.0 and 1.0
    
    // Define the core data types Fuente will collect
    let typesToRead: Set<HKSampleType> = [
        HKQuantityType.quantityType(forIdentifier: .heartRate)!,
        HKQuantityType.quantityType(forIdentifier: .stepCount)!,
        HKQuantityType.quantityType(forIdentifier: .bodyMass)!,
        HKCategoryType.categoryType(forIdentifier: .sleepAnalysis)!
    ]
    
    func requestAuthorization() async {
        guard HKHealthStore.isHealthDataAvailable() else {
            self.statusMessage = "HealthKit is not available on this device."
            return
        }
        
        do {
            try await healthStore.requestAuthorization(toShare: [], read: typesToRead)
            self.isAuthorized = true
            self.statusMessage = "Authorized successfully."
        } catch {
            self.statusMessage = "Authorization failed: \(error.localizedDescription)"
        }
    }
    
    func exportAllData() async -> Data? {
        self.isExporting = true
        self.exportProgress = 0.0
        var allRecords = [Health_HealthRecord]()
        
        let totalTypes = Double(typesToRead.count)
        
        for (index, sampleType) in typesToRead.enumerated() {
            let friendlyName = sampleType.identifier
                .replacingOccurrences(of: "HKQuantityTypeIdentifier", with: "")
                .replacingOccurrences(of: "HKCategoryTypeIdentifier", with: "")
                
            self.statusMessage = "Processing \(friendlyName)..."
            
            let records = await fetchSamples(for: sampleType)
            allRecords.append(contentsOf: records)
            
            // Update fractional progress (e.g., 1/4 = 0.25, 2/4 = 0.50...)
            self.exportProgress = Double(index + 1) / totalTypes
        }
        
        self.statusMessage = "Serializing to Protobuf format..."
        
        // Construct the top-level Protobuf export payload
        var payload = Health_HealthExportPayload()
        payload.userID = "pat-v" // Replace with dynamic user config or device ID later
        payload.records = allRecords
        
        self.statusMessage = "Serializing to Protobuf format..."
        
        do {
            // Serialize the entire structure into a lightning-fast binary stream
            let binaryData = try payload.serializedData()
            self.isExporting = false
            self.statusMessage = "Export complete! Total records: \(allRecords.count)"
            return binaryData
        } catch {
            self.isExporting = false
            self.statusMessage = "Protobuf serialization failed."
            print("Serialization error: \(error)")
            return nil
        }
    }
    
    private func fetchSamples(for sampleType: HKSampleType) async -> [Health_HealthRecord] {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.sample(type: sampleType)],
            sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
            limit: 10
        )
        
        do {
            let samples = try await descriptor.result(for: healthStore)
            return samples.compactMap { sample in
                var record = Health_HealthRecord()
                record.type = sampleType.identifier
                record.timestamp = Google_Protobuf_Timestamp(date: sample.endDate)
                
                // Differentiate between numeric records (Quantity) and categorical state records (Sleep)
                if let quantitySample = sample as? HKQuantitySample {
                    let unit = preferredUnit(for: quantitySample.quantityType)
                    record.unit = unit.unitString
                    record.value = quantitySample.quantity.doubleValue(for: unit)
                    return record
                } else if let categorySample = sample as? HKCategorySample {
                    record.unit = "state"
                    record.value = Double(categorySample.value)
                    return record
                }
                
                return nil
            }
        } catch {
            print("Error querying \(sampleType.identifier): \(error.localizedDescription)")
            return []
        }
    }
    
    // Safely assign corresponding scientific units to prevent runtime app panics
    private func preferredUnit(for type: HKQuantityType) -> HKUnit {
        switch type.identifier {
        case HKQuantityTypeIdentifier.heartRate.rawValue:
            return HKUnit.count().unitDivided(by: .minute())
        case HKQuantityTypeIdentifier.stepCount.rawValue:
            return HKUnit.count()
        case HKQuantityTypeIdentifier.bodyMass.rawValue:
            return HKUnit.gramUnit(with: .kilo)
        default:
            return HKUnit.count()
        }
    }
}
