//
//  HealthKitService.swift
//  Fuente
//
//  Owns all direct HealthKit access: authorization, the list of sample types
//  Fuente reads, raw sample queries, and (in DEBUG) seeding the Simulator
//  store. Contains no UI state and no knowledge of the wire format.
//

import Foundation
import HealthKit

// Samples added and deleted after an anchor, plus the anchor to resume from.
struct SampleChanges {
    let added: [HKSample]
    let deletedUUIDs: [UUID]
    let newAnchor: HKQueryAnchor
}

protocol HealthKitServiceProtocol {
    var typesToRead: Set<HKSampleType> { get }
    func requestAuthorization() async throws
    // Returns at most `limit` changes after `anchor` (nil = from the start).
    func fetchChanges(for sampleType: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> SampleChanges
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
        .lowCardioFitnessEvent, .hypertensionEvent, .sleepApneaEvent,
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
        return types
    }

    func requestAuthorization() async throws {
        guard HKHealthStore.isHealthDataAvailable() else {
            throw HealthKitServiceError.healthDataUnavailable
        }
        try await healthStore.requestAuthorization(toShare: [], read: typesToRead)
    }

    func fetchChanges(for sampleType: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> SampleChanges {
        let descriptor = HKAnchoredObjectQueryDescriptor(
            predicates: [.sample(type: sampleType)],
            anchor: anchor,
            limit: limit
        )

        do {
            let result = try await descriptor.result(for: healthStore)
            return SampleChanges(
                added: result.addedSamples,
                deletedUUIDs: result.deletedObjects.map(\.uuid),
                newAnchor: result.newAnchor
            )
        } catch {
            throw HealthKitServiceError.queryFailed(type: sampleType.identifier, underlying: error)
        }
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
