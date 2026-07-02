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
    
    #if DEBUG
    // Writes a handful of recent samples into the (empty) Simulator HealthKit
    // store so exports have something to send. Requires write authorization,
    // which is only requested here — the normal flow stays read-only.
    func seedSampleData() async {
        guard HKHealthStore.isHealthDataAvailable() else {
            self.statusMessage = "HealthKit is not available on this device."
            return
        }
        
        let heartRate = HKQuantityType.quantityType(forIdentifier: .heartRate)!
        let stepCount = HKQuantityType.quantityType(forIdentifier: .stepCount)!
        let bodyMass = HKQuantityType.quantityType(forIdentifier: .bodyMass)!
        let sleep = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis)!
        let writeTypes: Set<HKSampleType> = [heartRate, stepCount, bodyMass, sleep]
        
        do {
            try await healthStore.requestAuthorization(toShare: writeTypes, read: typesToRead)
        } catch {
            self.statusMessage = "Seed authorization failed: \(error.localizedDescription)"
            return
        }
        
        let now = Date()
        var samples: [HKSample] = []
        
        // A few heart-rate readings over the last hour.
        let bpm = HKUnit.count().unitDivided(by: .minute())
        for (offset, value) in [(5, 72.0), (20, 81.0), (45, 65.0)] {
            let date = now.addingTimeInterval(TimeInterval(-offset * 60))
            samples.append(HKQuantitySample(
                type: heartRate,
                quantity: HKQuantity(unit: bpm, doubleValue: value),
                start: date, end: date))
        }
        
        // A step-count total over the last hour.
        samples.append(HKQuantitySample(
            type: stepCount,
            quantity: HKQuantity(unit: .count(), doubleValue: 1234),
            start: now.addingTimeInterval(-3600), end: now))
        
        // A single body-mass reading.
        samples.append(HKQuantitySample(
            type: bodyMass,
            quantity: HKQuantity(unit: .gramUnit(with: .kilo), doubleValue: 74.5),
            start: now, end: now))
        
        // A category sample: ~7 hours of sleep ending this morning.
        let sleepEnd = now.addingTimeInterval(-3600)
        let sleepStart = sleepEnd.addingTimeInterval(-7 * 3600)
        samples.append(HKCategorySample(
            type: sleep,
            value: HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue,
            start: sleepStart, end: sleepEnd))
        
        do {
            try await healthStore.save(samples)
            self.statusMessage = "✅ Seeded \(samples.count) sample records."
        } catch {
            self.statusMessage = "Seeding failed: \(error.localizedDescription)"
        }
    }
    #endif
    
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
        } catch let urlError as URLError {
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
            // Anything else here is a Protobuf serialization failure.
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
                record.uuid = sample.uuid.uuidString
                // Preserve the full sample interval; keep `timestamp` as the end
                // date for backwards compatibility.
                record.timestamp = Google_Protobuf_Timestamp(date: sample.endDate)
                record.startDate = Google_Protobuf_Timestamp(date: sample.startDate)
                record.endDate = Google_Protobuf_Timestamp(date: sample.endDate)

                // Provenance and metadata shared by every sample type.
                record.sourceRevision = sourceRevision(from: sample.sourceRevision)
                if let device = sample.device {
                    record.device = deviceInfo(from: device)
                }
                if let metadata = sample.metadata {
                    record.metadata = metadata.reduce(into: [String: String]()) { dict, entry in
                        dict[entry.key] = Self.stringifyMetadataValue(entry.value)
                    }
                }

                // Differentiate between numeric records (Quantity), categorical
                // state records (Sleep), and workouts.
                if let quantitySample = sample as? HKQuantitySample {
                    let unit = preferredUnit(for: quantitySample.quantityType)
                    // Guard against a unit/quantity mismatch, which would make
                    // doubleValue(for:) throw an uncatchable ObjC exception.
                    guard quantitySample.quantity.is(compatibleWith: unit) else {
                        print("⚠️ Skipping \(quantitySample.quantityType.identifier): value not compatible with unit \(unit.unitString)")
                        return nil
                    }
                    record.unit = unit.unitString
                    record.value = quantitySample.quantity.doubleValue(for: unit)
                    record.count = Int64(quantitySample.count)
                    return record
                } else if let categorySample = sample as? HKCategorySample {
                    record.unit = "state"
                    record.value = Double(categorySample.value)
                    return record
                } else if let workoutSample = sample as? HKWorkout {
                    record.unit = "s"
                    record.value = workoutSample.duration
                    record.workout = workoutInfo(from: workoutSample)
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
        // Frequencies: beats/breaths per minute.
        case HKQuantityTypeIdentifier.heartRate.rawValue,
             HKQuantityTypeIdentifier.restingHeartRate.rawValue,
             HKQuantityTypeIdentifier.walkingHeartRateAverage.rawValue,
             HKQuantityTypeIdentifier.respiratoryRate.rawValue:
            return HKUnit.count().unitDivided(by: .minute())

        // Heart-rate variability is a duration (milliseconds).
        case HKQuantityTypeIdentifier.heartRateVariabilitySDNN.rawValue:
            return HKUnit.secondUnit(with: .milli)

        // Blood pressure.
        case HKQuantityTypeIdentifier.bloodPressureSystolic.rawValue,
             HKQuantityTypeIdentifier.bloodPressureDiastolic.rawValue:
            return HKUnit.millimeterOfMercury()

        // Temperatures.
        case HKQuantityTypeIdentifier.bodyTemperature.rawValue,
             HKQuantityTypeIdentifier.basalBodyTemperature.rawValue,
             HKQuantityTypeIdentifier.waterTemperature.rawValue:
            return HKUnit.degreeCelsius()

        // Percentages (stored as a 0.0–1.0 fraction).
        case HKQuantityTypeIdentifier.oxygenSaturation.rawValue,
             HKQuantityTypeIdentifier.bodyFatPercentage.rawValue,
             HKQuantityTypeIdentifier.walkingAsymmetryPercentage.rawValue,
             HKQuantityTypeIdentifier.appleWalkingSteadiness.rawValue:
            return HKUnit.percent()

        // Blood glucose (mg/dL).
        case HKQuantityTypeIdentifier.bloodGlucose.rawValue:
            return HKUnit.gramUnit(with: .milli).unitDivided(by: HKUnit.literUnit(with: .deci))

        // Masses (kg).
        case HKQuantityTypeIdentifier.bodyMass.rawValue,
             HKQuantityTypeIdentifier.leanBodyMass.rawValue:
            return HKUnit.gramUnit(with: .kilo)

        // Lengths / distances (meters).
        case HKQuantityTypeIdentifier.height.rawValue,
             HKQuantityTypeIdentifier.distanceWalkingRunning.rawValue,
             HKQuantityTypeIdentifier.distanceCycling.rawValue,
             HKQuantityTypeIdentifier.distanceWheelchair.rawValue,
             HKQuantityTypeIdentifier.sixMinuteWalkTestDistance.rawValue,
             HKQuantityTypeIdentifier.walkingStepLength.rawValue,
             HKQuantityTypeIdentifier.underwaterDepth.rawValue:
            return HKUnit.meter()

        // Energy (kcal).
        case HKQuantityTypeIdentifier.basalEnergyBurned.rawValue,
             HKQuantityTypeIdentifier.activeEnergyBurned.rawValue,
             HKQuantityTypeIdentifier.dietaryEnergyConsumed.rawValue:
            return HKUnit.kilocalorie()

        // Durations reported in minutes.
        case HKQuantityTypeIdentifier.appleExerciseTime.rawValue,
             HKQuantityTypeIdentifier.appleMoveTime.rawValue,
             HKQuantityTypeIdentifier.appleStandTime.rawValue:
            return HKUnit.minute()

        // Speeds (m/s).
        case HKQuantityTypeIdentifier.walkingSpeed.rawValue,
             HKQuantityTypeIdentifier.stairAscentSpeed.rawValue,
             HKQuantityTypeIdentifier.stairDescentSpeed.rawValue:
            return HKUnit.meter().unitDivided(by: .second())

        // Dietary water is a volume (liters).
        case HKQuantityTypeIdentifier.dietaryWater.rawValue:
            return HKUnit.liter()

        // Dietary nutrients are masses (grams).
        case HKQuantityTypeIdentifier.dietaryCarbohydrates.rawValue,
             HKQuantityTypeIdentifier.dietaryFatTotal.rawValue,
             HKQuantityTypeIdentifier.dietaryProtein.rawValue,
             HKQuantityTypeIdentifier.dietaryFatSaturated.rawValue,
             HKQuantityTypeIdentifier.dietaryFatPolyunsaturated.rawValue,
             HKQuantityTypeIdentifier.dietaryFatMonounsaturated.rawValue,
             HKQuantityTypeIdentifier.dietaryCholesterol.rawValue,
             HKQuantityTypeIdentifier.dietarySodium.rawValue,
             HKQuantityTypeIdentifier.dietaryPotassium.rawValue,
             HKQuantityTypeIdentifier.dietaryFiber.rawValue,
             HKQuantityTypeIdentifier.dietarySugar.rawValue,
             HKQuantityTypeIdentifier.dietaryVitaminC.rawValue,
             HKQuantityTypeIdentifier.dietaryCalcium.rawValue,
             HKQuantityTypeIdentifier.dietaryIron.rawValue:
            return HKUnit.gram()

        // Audio exposure (dB SPL, A-weighted).
        case HKQuantityTypeIdentifier.environmentalAudioExposure.rawValue,
             HKQuantityTypeIdentifier.headphoneAudioExposure.rawValue:
            return HKUnit.decibelAWeightedSoundPressureLevel()

        // Dimensionless counts.
        case HKQuantityTypeIdentifier.stepCount.rawValue,
             HKQuantityTypeIdentifier.flightsClimbed.rawValue,
             HKQuantityTypeIdentifier.nikeFuel.rawValue,
             HKQuantityTypeIdentifier.bodyMassIndex.rawValue:
            return HKUnit.count()

        default:
            return HKUnit.count()
        }
    }

    // Maps HKSourceRevision provenance onto the Protobuf message.
    private func sourceRevision(from revision: HKSourceRevision) -> Health_SourceRevision {
        var source = Health_SourceRevision()
        source.name = revision.source.name
        source.bundleIdentifier = revision.source.bundleIdentifier
        source.version = revision.version ?? ""
        if let os = revision.operatingSystemVersion as OperatingSystemVersion? {
            source.operatingSystemVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        }
        return source
    }

    // Maps HKDevice hardware details onto the Protobuf message.
    private func deviceInfo(from device: HKDevice) -> Health_Device {
        var info = Health_Device()
        info.name = device.name ?? ""
        info.manufacturer = device.manufacturer ?? ""
        info.model = device.model ?? ""
        info.hardwareVersion = device.hardwareVersion ?? ""
        info.firmwareVersion = device.firmwareVersion ?? ""
        info.softwareVersion = device.softwareVersion ?? ""
        info.localIdentifier = device.localIdentifier ?? ""
        info.udiDeviceIdentifier = device.udiDeviceIdentifier ?? ""
        return info
    }

    // Maps an HKWorkout and its aggregate statistics onto the Protobuf message.
    private func workoutInfo(from workout: HKWorkout) -> Health_Workout {
        var info = Health_Workout()
        info.activityType = UInt64(workout.workoutActivityType.rawValue)
        info.duration = workout.duration
        if let energy = workoutSum(workout, .activeEnergyBurned, unit: .kilocalorie()) {
            info.totalEnergyBurned = energy
        }
        // Distance no longer has a single accessor; sum whichever distance type
        // this workout recorded (running, cycling, swimming, etc.).
        let distanceTypes: [HKQuantityTypeIdentifier] = [
            .distanceWalkingRunning, .distanceCycling, .distanceSwimming,
            .distanceWheelchair, .distanceDownhillSnowSports
        ]
        for identifier in distanceTypes {
            if let distance = workoutSum(workout, identifier, unit: .meter()) {
                info.totalDistance = distance
                break
            }
        }
        if let flights = workoutSum(workout, .flightsClimbed, unit: .count()) {
            info.totalFlightsClimbed = flights
        }
        if let strokes = workoutSum(workout, .swimmingStrokeCount, unit: .count()) {
            info.totalSwimmingStrokeCount = strokes
        }
        if let events = workout.workoutEvents {
            info.events = events.map { event in
                var e = Health_WorkoutEvent()
                e.type = Int64(event.type.rawValue)
                e.startDate = Google_Protobuf_Timestamp(date: event.dateInterval.start)
                e.endDate = Google_Protobuf_Timestamp(date: event.dateInterval.end)
                return e
            }
        }
        return info
    }

    // Reads a summed workout statistic via the iOS 18+ statistics(for:) API,
    // replacing the deprecated HKWorkout total* accessors.
    private func workoutSum(_ workout: HKWorkout, _ identifier: HKQuantityTypeIdentifier, unit: HKUnit) -> Double? {
        guard let type = HKQuantityType.quantityType(forIdentifier: identifier),
              let sum = workout.statistics(for: type)?.sumQuantity() else {
            return nil
        }
        return sum.doubleValue(for: unit)
    }

    // Serializes a HealthKit metadata value (typed as Any) into a predictable
    // string. NSNumber booleans become "true"/"false" (not "0"/"1"), other
    // numbers use their plain string value, and dates use ISO 8601 so
    // downstream consumers get a stable, locale-independent format.
    private static let metadataDateFormatter = ISO8601DateFormatter()

    static func stringifyMetadataValue(_ value: Any) -> String {
        switch value {
        case let string as String:
            return string
        case let number as NSNumber:
            // CFBoolean is bridged to NSNumber; distinguish it from numerics.
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        case let date as Date:
            return metadataDateFormatter.string(from: date)
        default:
            return String(describing: value)
        }
    }
}
