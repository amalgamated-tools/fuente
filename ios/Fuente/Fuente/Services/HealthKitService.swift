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

protocol HealthKitServiceProtocol {
    var typesToRead: Set<HKSampleType> { get }
    func requestAuthorization() async throws
    func fetchSamples(for sampleType: HKSampleType) async throws -> [HKSample]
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

    // Max samples fetched per HealthKit type. Capped in DEBUG builds for fast
    // iteration; unlimited in release so a full export is streamed.
    #if DEBUG
    var sampleLimit: Int? = 10
    #else
    var sampleLimit: Int? = nil
    #endif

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

    func requestAuthorization() async throws {
        guard HKHealthStore.isHealthDataAvailable() else {
            throw HealthKitServiceError.healthDataUnavailable
        }
        try await healthStore.requestAuthorization(toShare: [], read: typesToRead)
    }

    func fetchSamples(for sampleType: HKSampleType) async throws -> [HKSample] {
        let descriptor = HKSampleQueryDescriptor(
            predicates: [.sample(type: sampleType)],
            sortDescriptors: [SortDescriptor(\.endDate, order: .reverse)],
            limit: sampleLimit ?? HKObjectQueryNoLimit
        )

        do {
            return try await descriptor.result(for: healthStore)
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
