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
    
    // Max samples fetched per HealthKit type. Capped in DEBUG builds for fast
    // iteration; unlimited in release so a full export is streamed.
    #if DEBUG
    var sampleLimit: Int? = 10
    #else
    var sampleLimit: Int? = nil
    #endif
    
    // Holds the in-flight export so it can be cancelled from the UI.
    private var exportTask: Task<Void, Never>?
    
    let fullQuantityTypes: [HKQuantityTypeIdentifier] = [
        // Vital Signs & Body Metrics
        .heartRate, .restingHeartRate, .walkingHeartRateAverage, .heartRateVariabilitySDNN,
        .bloodPressureSystolic, .bloodPressureDiastolic, .bodyTemperature, .basalBodyTemperature,
        .oxygenSaturation, .respiratoryRate, .bloodGlucose, .bodyMass, .height, .bodyMassIndex, .bodyFatPercentage,
        .leanBodyMass,
        
        // Activity & Mobility
        .stepCount, .distanceWalkingRunning, .distanceCycling, .distanceWheelchair,
        .basalEnergyBurned, .activeEnergyBurned, .flightsClimbed, .nikeFuel,
        .appleExerciseTime, .appleMoveTime, .appleStandTime,
        .walkingSpeed, .walkingStepLength, .walkingAsymmetryPercentage, .appleWalkingSteadiness,
        .sixMinuteWalkTestDistance, .stairAscentSpeed, .stairDescentSpeed,
        
        // Nutrition
        .dietaryEnergyConsumed, .dietaryCarbohydrates, .dietaryFatTotal, .dietaryProtein,
        .dietaryFatSaturated, .dietaryFatPolyunsaturated, .dietaryFatMonounsaturated,
        .dietaryCholesterol, .dietarySodium, .dietaryPotassium, .dietaryFiber, .dietarySugar,
        .dietaryWater, .dietaryVitaminC, .dietaryCalcium, .dietaryIron,
        
        // Hearing & Environment
        .environmentalAudioExposure, .headphoneAudioExposure, .underwaterDepth, .waterTemperature
    ]

    let fullCategoryTypes: [HKCategoryTypeIdentifier] = [
        .sleepAnalysis, .appleStandHour, .cervicalMucusQuality, .ovulationTestResult,
        .menstrualFlow, .intermenstrualBleeding, .sexualActivity, .mindfulSession,
        .highHeartRateEvent, .lowHeartRateEvent, .irregularHeartRhythmEvent,
        .environmentalAudioExposureEvent, .toothbrushingEvent, .handwashingEvent
    ]
    
    // Every HealthKit sample type Fuente reads: all quantity + category
    // types above, plus workouts. Used for both authorization and export so
    // we request permission for exactly what we later query.
    var typesToRead: Set<HKSampleType> {
        var types: Set<HKSampleType> = []
        for id in fullQuantityTypes {
            if let type = HKQuantityType.quantityType(forIdentifier: id) { types.insert(type) }
        }
        for id in fullCategoryTypes {
            if let type = HKCategoryType.categoryType(forIdentifier: id) { types.insert(type) }
        }
        types.insert(HKObjectType.workoutType())
        return types
    }
    
    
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
    
    // Kicks off an export, retaining the Task so it can be cancelled.
    func startExport() {
        guard exportTask == nil else { return }
        exportTask = Task { [weak self] in
            _ = await self?.exportAllData()
            self?.exportTask = nil
        }
    }
    
    // Cancels an in-flight export and resets UI state.
    func cancelExport() {
        exportTask?.cancel()
        exportTask = nil
        self.isExporting = false
        self.exportProgress = 0.0
        self.statusMessage = "Export cancelled."
    }
    
    func exportAllData() async -> Data? {
        self.isExporting = true
        self.exportProgress = 0.0
        
        let typesToRead = self.typesToRead
        
        var allRecords = [Health_HealthRecord]()
        
        let totalTypes = Double(typesToRead.count)
        
        for (index, sampleType) in typesToRead.enumerated() {
            if Task.isCancelled {
                self.isExporting = false
                self.statusMessage = "Export cancelled."
                return nil
            }
            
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
            self.statusMessage = "Streaming bytes to Home Lab..."
            
            // 3. Set up the networking request.
            // The Simulator shares the Mac's network, so localhost reaches the
            // host directly. A physical device must use the Mac's LAN IP.
            #if targetEnvironment(simulator)
            let host = "127.0.0.1"
            #else
            let host = "192.168.1.251" // <-- Swap this with your actual ipconfig output!
            #endif
            guard let url = URL(string: "http://\(host):8080/api/v1/tracks/stream") else {
                self.statusMessage = "❌ Invalid endpoint URL configuration"
                self.isExporting = false
                return nil
            }
            
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            // Inform the Go server it's receiving a raw binary protobuf stream
            request.setValue("application/x-protobuf", forHTTPHeaderField: "Content-Type")
            request.httpBody = binaryData
            
            // 4. Transmit the payload over the network
            let (responseData, response) = try await URLSession.shared.data(for: request)
            
            if let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 {
                let serverReply = String(data: responseData, encoding: .utf8) ?? "OK"
                self.statusMessage = "🚀 Success: \(serverReply)"
            } else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                self.statusMessage = "❌ Server rejected payload with status: \(code)"
            }
            
            self.isExporting = false
            return binaryData
//            self.statusMessage = "Export complete! Total records: \(allRecords.count)"
//            return binaryData
        } catch {
            self.isExporting = false
            if Task.isCancelled {
                self.statusMessage = "Export cancelled."
            } else {
                self.statusMessage = "Protobuf serialization failed."
                print("Serialization error: \(error)")
            }
            return nil
        }
    }
    
    private func fetchSamples(for sampleType: HKSampleType) async -> [Health_HealthRecord] {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.sample(type: sampleType)],
            sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
            limit: sampleLimit ?? HKObjectQueryNoLimit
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
