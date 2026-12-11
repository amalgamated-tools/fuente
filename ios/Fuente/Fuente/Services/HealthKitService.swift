//
//  HealthKitService.swift
//  Fuente
//
//  Owns all direct HealthKit access: authorization, the list of sample types
//  Fuente reads, raw sample queries, and (in DEBUG) seeding the Simulator
//  store. Contains no UI state and no knowledge of the wire format.
//

import CoreLocation
import Foundation
import HealthKit
import OSLog

// Samples added and deleted after an anchor, plus the anchor to resume from.
struct SampleChanges {
    let added: [HKSample]
    let deletedUUIDs: [UUID]
    let newAnchor: HKQueryAnchor
    // Voltage measurements for each added ECG, in microvolts.
    var voltages: [UUID: [Float]] = [:]
    // Detail for added workout routes and medication doses, which need
    // their own queries: route points and the medication's name.
    var details: [UUID: Health_RecordDetail] = [:]
}

protocol HealthKitServiceProtocol {
    // Types to request read access for.
    var typesToRead: Set<HKSampleType> { get }
    // Types to sync, in order. Can include types that can't be requested
    // directly, such as the blood pressure correlation.
    var typesToSync: [HKSampleType] { get }
    // Shows the Health permissions sheet.
    func requestAuthorization() async throws
    // Shows the medication picker, which iOS shows only once. Optional:
    // failures are logged, not thrown.
    func requestMedicationAuthorization() async
    // False once the Health sheet has been answered for every type, so a
    // relaunch doesn't ask again.
    func needsAuthorizationRequest() async -> Bool
    // Returns at most `limit` changes after `anchor` (nil = from the start).
    func fetchChanges(for sampleType: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> SampleChanges
    // The current profile snapshot, or nil if nothing is set or shared.
    // Throws if HealthKit can't be read (e.g. the phone is locked), so a
    // partial profile is never exported.
    func fetchProfile() async throws -> Health_HealthRecord?
}

extension HealthKitServiceProtocol {
    var typesToSync: [HKSampleType] { typesToRead.sorted { $0.identifier < $1.identifier } }
    func fetchProfile() async throws -> Health_HealthRecord? { nil }
    func requestMedicationAuthorization() async {}
    func needsAuthorizationRequest() async -> Bool { true }
}

enum HealthKitServiceError: LocalizedError {
    case healthDataUnavailable
    case queryFailed(type: String, underlying: Error)

    var errorDescription: String? {
        switch self {
        case .healthDataUnavailable:
            return "HealthKit is not available on this device."
        case .queryFailed(let type, let underlying):
            return "Failed to query \(type): \(underlying.localizedDescription)"
        }
    }
}

final class HealthKitService: HealthKitServiceProtocol {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.fuente", category: "HealthKit")
    let healthStore = HKHealthStore()

    // Every current HealthKit quantity type available on the deployment
    // target. Types added in a later iOS are appended at runtime below.
    let fullQuantityTypes: [HKQuantityTypeIdentifier] = [
        // Heart
        .heartRate, .restingHeartRate, .walkingHeartRateAverage, .heartRateVariabilitySDNN,
        .heartRateRecoveryOneMinute, .atrialFibrillationBurden, .peripheralPerfusionIndex,

        // Vital signs & lab results
        .bloodPressureSystolic, .bloodPressureDiastolic, .bodyTemperature, .basalBodyTemperature,
        .appleSleepingWristTemperature, .oxygenSaturation, .respiratoryRate,
        .appleSleepingBreathingDisturbances, .bloodGlucose, .bloodAlcoholContent,
        .electrodermalActivity, .insulinDelivery, .inhalerUsage, .numberOfTimesFallen,
        .forcedExpiratoryVolume1, .forcedVitalCapacity, .peakExpiratoryFlowRate,

        // Body measurements
        .bodyMass, .height, .bodyMassIndex, .bodyFatPercentage, .leanBodyMass, .waistCircumference,

        // Activity & fitness
        .stepCount, .pushCount, .flightsClimbed, .nikeFuel,
        .basalEnergyBurned, .activeEnergyBurned, .physicalEffort, .vo2Max,
        .appleExerciseTime, .appleMoveTime, .appleStandTime, .timeInDaylight,
        .workoutEffortScore, .estimatedWorkoutEffortScore,

        // Distances
        .distanceWalkingRunning, .distanceCycling, .distanceWheelchair, .distanceSwimming,
        .distanceDownhillSnowSports, .distanceCrossCountrySkiing, .distancePaddleSports,
        .distanceRowing, .distanceSkatingSports,

        // Running, cycling, swimming & other sports
        .runningSpeed, .runningPower, .runningStrideLength, .runningGroundContactTime,
        .runningVerticalOscillation, .cyclingSpeed, .cyclingPower, .cyclingCadence,
        .cyclingFunctionalThresholdPower, .swimmingStrokeCount, .crossCountrySkiingSpeed,
        .paddleSportsSpeed, .rowingSpeed,

        // Mobility
        .walkingSpeed, .walkingStepLength, .walkingAsymmetryPercentage,
        .walkingDoubleSupportPercentage, .appleWalkingSteadiness, .sixMinuteWalkTestDistance,
        .stairAscentSpeed, .stairDescentSpeed,

        // Nutrition
        .dietaryEnergyConsumed, .dietaryCarbohydrates, .dietaryFatTotal, .dietaryProtein,
        .dietaryFatSaturated, .dietaryFatPolyunsaturated, .dietaryFatMonounsaturated,
        .dietaryCholesterol, .dietarySodium, .dietaryPotassium, .dietaryFiber, .dietarySugar,
        .dietaryWater, .dietaryCaffeine, .numberOfAlcoholicBeverages,
        .dietaryVitaminA, .dietaryVitaminB6, .dietaryVitaminB12, .dietaryVitaminC,
        .dietaryVitaminD, .dietaryVitaminE, .dietaryVitaminK, .dietaryThiamin,
        .dietaryRiboflavin, .dietaryNiacin, .dietaryFolate, .dietaryBiotin,
        .dietaryPantothenicAcid, .dietaryCalcium, .dietaryIron, .dietaryPhosphorus,
        .dietaryIodine, .dietaryMagnesium, .dietaryZinc, .dietarySelenium, .dietaryCopper,
        .dietaryManganese, .dietaryChromium, .dietaryMolybdenum, .dietaryChloride,

        // Hearing & environment
        .environmentalAudioExposure, .headphoneAudioExposure, .environmentalSoundReduction,
        .uvExposure, .underwaterDepth, .waterTemperature
    ]

    // Every current HealthKit category type available on the deployment
    // target. Types added in a later iOS are appended at runtime below.
    let fullCategoryTypes: [HKCategoryTypeIdentifier] = [
        // Sleep & activity
        .sleepAnalysis, .appleStandHour, .mindfulSession,
        .toothbrushingEvent, .handwashingEvent,

        // Heart, hearing & health alerts
        .highHeartRateEvent, .lowHeartRateEvent, .irregularHeartRhythmEvent,
        .lowCardioFitnessEvent, .sleepApneaEvent,
        .appleWalkingSteadinessEvent,
        .environmentalAudioExposureEvent, .headphoneAudioExposureEvent,

        // Cycle tracking & reproductive health
        .menstrualFlow, .intermenstrualBleeding, .persistentIntermenstrualBleeding,
        .infrequentMenstrualCycles, .irregularMenstrualCycles, .prolongedMenstrualPeriods,
        .cervicalMucusQuality, .ovulationTestResult, .pregnancyTestResult,
        .progesteroneTestResult, .sexualActivity, .contraceptive, .pregnancy, .lactation,
        .bleedingAfterPregnancy, .bleedingDuringPregnancy,

        // Symptoms
        .abdominalCramps, .acne, .appetiteChanges, .bladderIncontinence, .bloating,
        .breastPain, .chestTightnessOrPain, .chills, .constipation, .coughing, .diarrhea,
        .dizziness, .drySkin, .fainting, .fatigue, .fever, .generalizedBodyAche, .hairLoss,
        .headache, .heartburn, .hotFlashes, .lossOfSmell, .lossOfTaste, .lowerBackPain,
        .memoryLapse, .moodChanges, .nausea, .nightSweats, .pelvicPain,
        .rapidPoundingOrFlutteringHeartbeat, .runnyNose, .shortnessOfBreath,
        .sinusCongestion, .skippedHeartbeat, .sleepChanges, .soreThroat, .vaginalDryness,
        .vomiting, .wheezing
    ]

    // Types that need a newer iOS than the deployment target. Read only when
    // the device supports them. They're built from raw strings because older
    // SDKs (such as the one CI builds with) don't declare the constants.
    var newerQuantityTypes: [HKQuantityTypeIdentifier] {
        var ids: [HKQuantityTypeIdentifier] = []
        if #available(iOS 27.0, *) {
            ids.append(HKQuantityTypeIdentifier(rawValue: "HKQuantityTypeIdentifierHeartRateVariabilityRMSSD"))
        }
        return ids
    }

    var newerCategoryTypes: [HKCategoryTypeIdentifier] {
        var ids: [HKCategoryTypeIdentifier] = []
        if #available(iOS 26.2, *) {
            ids.append(HKCategoryTypeIdentifier(rawValue: "HKCategoryTypeIdentifierHypertensionEvent"))
        }
        if #available(iOS 27.0, *) {
            ids += [
                HKCategoryTypeIdentifier(rawValue: "HKCategoryTypeIdentifierMenopausalState"),
                HKCategoryTypeIdentifier(rawValue: "HKCategoryTypeIdentifierBleedingAfterMenopause")
            ]
        }
        return ids
    }

    // Every HealthKit sample type Fuente reads: all quantity + category
    // types above, plus workouts. Used for both authorization and export so
    // we request permission for exactly what we later query.
    var typesToRead: Set<HKSampleType> {
        var types: Set<HKSampleType> = []
        for id in fullQuantityTypes + newerQuantityTypes {
            if let type = HKQuantityType.quantityType(forIdentifier: id) { types.insert(type) }
        }
        for id in fullCategoryTypes + newerCategoryTypes {
            if let type = HKCategoryType.categoryType(forIdentifier: id) { types.insert(type) }
        }
        types.insert(HKObjectType.workoutType())
        types.insert(HKObjectType.electrocardiogramType())
        types.insert(HKObjectType.audiogramSampleType())
        types.insert(HKObjectType.stateOfMindType())
        types.insert(HKSeriesType.workoutRoute())
        return types
    }

    // Blood pressure readings are correlations. Read access comes from the
    // systolic and diastolic types; requesting the correlation itself
    // crashes, so it's only synced, never requested. Medication doses are
    // shared per medication, through the picker in requestAuthorization.
    var typesToSync: [HKSampleType] {
        var types = Array(typesToRead)
        if let bloodPressure = HKCorrelationType.correlationType(forIdentifier: .bloodPressure) {
            types.append(bloodPressure)
        }
        types.append(HKObjectType.medicationDoseEventType())
        return types.sorted { $0.identifier < $1.identifier }
    }

    // Profile details, which aren't samples and have no history.
    var characteristicTypes: Set<HKObjectType> {
        let ids: [HKCharacteristicTypeIdentifier] = [
            .dateOfBirth, .biologicalSex, .bloodType, .fitzpatrickSkinType, .wheelchairUse, .activityMoveMode
        ]
        return Set(ids.compactMap { HKObjectType.characteristicType(forIdentifier: $0) })
    }

    func requestAuthorization() async throws {
        guard HKHealthStore.isHealthDataAvailable() else {
            throw HealthKitServiceError.healthDataUnavailable
        }
        try await healthStore.requestAuthorization(toShare: [], read: readTypes)
    }

    private var readTypes: Set<HKObjectType> {
        Set<HKObjectType>(typesToRead).union(characteristicTypes)
    }

    func needsAuthorizationRequest() async -> Bool {
        guard HKHealthStore.isHealthDataAvailable() else { return true }
        do {
            return try await healthStore.statusForAuthorizationRequest(toShare: [], read: readTypes) != .unnecessary
        } catch {
            return true
        }
    }

    // iOS shows the medication picker only the first time. After that it
    // returns at once, and the person shares each new medication from the
    // Health app, where it also offers to when one is added. Medications
    // are optional: dismissing the picker or a picker error mustn't stop
    // the types already allowed in the Health sheet.
    func requestMedicationAuthorization() async {
        do {
            try await healthStore.requestPerObjectReadAuthorization(
                for: HKObjectType.userAnnotatedMedicationType(), predicate: nil
            )
        } catch {
            Self.logger.notice("Medication sharing not granted: \(error.localizedDescription, privacy: .public)")
        }
    }

    func fetchProfile() async throws -> Health_HealthRecord? {
        let store = healthStore
        let values = HealthRecordDetail.ProfileValues(
            birthDate: try Self.characteristic { try store.dateOfBirthComponents() },
            biologicalSex: try Self.characteristic { try store.biologicalSex().biologicalSex.rawValue },
            bloodType: try Self.characteristic { try store.bloodType().bloodType.rawValue },
            skinType: try Self.characteristic { try store.fitzpatrickSkinType().skinType.rawValue },
            wheelchairUse: try Self.characteristic { try store.wheelchairUse().wheelchairUse.rawValue },
            moveMode: try Self.characteristic { try store.activityMoveMode().activityMoveMode.rawValue }
        )
        return HealthRecordDetail.profileRecord(values, now: Date())
    }

    // A value that isn't shared or set just drops out of the profile. Any
    // other error, such as the database being locked, is thrown so the
    // saved snapshot isn't replaced by a partial one.
    static func characteristic<T>(_ read: () throws -> T) throws -> T? {
        do {
            return try read()
        } catch let error as NSError where isMissingValue(error) {
            return nil
        }
    }

    static func isMissingValue(_ error: NSError) -> Bool {
        // When no date of birth is set, HealthKit returns nil without an
        // error, which Swift reports as Foundation's generic nil error.
        if error.domain == "Foundation._GenericObjCError" { return true }
        guard error.domain == HKErrorDomain else { return false }
        switch HKError.Code(rawValue: error.code) {
        case .errorAuthorizationDenied, .errorAuthorizationNotDetermined, .errorNoData:
            return true
        default:
            return false
        }
    }

    func fetchChanges(for sampleType: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> SampleChanges {
        let descriptor = HKAnchoredObjectQueryDescriptor(
            predicates: [.sample(type: sampleType)],
            anchor: anchor,
            limit: limit
        )

        do {
            let result = try await descriptor.result(for: healthStore)
            var voltages: [UUID: [Float]] = [:]
            for case let ecg as HKElectrocardiogram in result.addedSamples {
                voltages[ecg.uuid] = try await voltageMeasurements(of: ecg)
            }
            var details: [UUID: Health_RecordDetail] = [:]
            for case let route as HKWorkoutRoute in result.addedSamples {
                var detail = Health_RecordDetail()
                detail.workoutRoute = HealthRecordDetail.workoutRoute(
                    workoutUUID: try await workout(containing: route),
                    locations: try await locations(of: route)
                )
                details[route.uuid] = detail
            }
            let doses = result.addedSamples.compactMap { $0 as? HKMedicationDoseEvent }
            if !doses.isEmpty {
                let (infos, unmatched) = try await HealthRecordDetail.matchMedications(
                    doses: doses.map { ($0.uuid, $0.medicationConceptIdentifier) }
                ) { [healthStore] in
                    try await HKUserAnnotatedMedicationQueryDescriptor().result(for: healthStore)
                        .map { ($0.medication.identifier, HealthRecordDetail.medicationInfo(from: $0)) }
                }
                if !unmatched.isEmpty {
                    Self.logger.notice("Exporting \(unmatched.count) medication doses without a name: their medication isn't shared")
                }
                for dose in doses {
                    var detail = Health_RecordDetail()
                    detail.medicationDose = HealthRecordDetail.medicationDose(from: dose, medication: infos[dose.uuid])
                    details[dose.uuid] = detail
                }
            }
            return SampleChanges(
                added: result.addedSamples,
                deletedUUIDs: result.deletedObjects.map(\.uuid),
                newAnchor: result.newAnchor,
                voltages: voltages,
                details: details
            )
        } catch {
            throw HealthKitServiceError.queryFailed(type: sampleType.identifier, underlying: error)
        }
    }

    private func locations(of route: HKWorkoutRoute) async throws -> [CLLocation] {
        var locations: [CLLocation] = []
        locations.reserveCapacity(route.count)
        for try await location in HKWorkoutRouteQueryDescriptor(route).results(for: healthStore) {
            locations.append(location)
        }
        return locations
    }

    private func workout(containing route: HKWorkoutRoute) async throws -> UUID? {
        let workouts = try await HKSampleQueryDescriptor(
            predicates: [.workout(HKQuery.predicateForSamples(withStart: route.startDate, end: route.endDate))],
            sortDescriptors: []
        ).result(for: healthStore)
        return HealthRecordDetail.matchingWorkout(
            start: route.startDate, end: route.endDate,
            in: workouts.map { ($0.uuid, $0.startDate, $0.endDate) }
        )
    }

    private func voltageMeasurements(of ecg: HKElectrocardiogram) async throws -> [Float] {
        let microvolts = HKUnit.voltUnit(with: .micro)
        var values: [Float] = []
        values.reserveCapacity(ecg.numberOfVoltageMeasurements)
        for try await measurement in HKElectrocardiogramQueryDescriptor(ecg).results(for: healthStore) {
            guard let quantity = measurement.quantity(for: .appleWatchSimilarToLeadI),
                  quantity.is(compatibleWith: microvolts) else { continue }
            values.append(Float(quantity.doubleValue(for: microvolts)))
        }
        return values
    }

    #if DEBUG
    // Writes a handful of recent samples into the (empty) Simulator HealthKit
    // store so exports have something to send. Requires write authorization,
    // which is only requested here — the normal flow stays read-only.
    // Returns the number of records written.
    func seedSampleData() async throws -> Int {
        guard HKHealthStore.isHealthDataAvailable() else {
            throw HealthKitServiceError.healthDataUnavailable
        }

        let heartRate = HKQuantityType.quantityType(forIdentifier: .heartRate)!
        let stepCount = HKQuantityType.quantityType(forIdentifier: .stepCount)!
        let bodyMass = HKQuantityType.quantityType(forIdentifier: .bodyMass)!
        let sleep = HKCategoryType.categoryType(forIdentifier: .sleepAnalysis)!
        let writeTypes: Set<HKSampleType> = [heartRate, stepCount, bodyMass, sleep]

        try await healthStore.requestAuthorization(toShare: writeTypes, read: typesToRead)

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

        try await healthStore.save(samples)
        return samples.count
    }
    #endif
}
