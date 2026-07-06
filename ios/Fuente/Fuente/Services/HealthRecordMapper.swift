//
//  HealthRecordMapper.swift
//  Fuente
//
//  Pure mapping from HealthKit samples onto the generated Protobuf wire
//  model (Health_* types). No HealthKit store, UI, or networking — every
//  function here is deterministic and unit-testable.
//

import Foundation
import HealthKit
import OSLog
import SwiftProtobuf

enum HealthRecordMapper {

    private nonisolated static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.fuente", category: "Mapper")
    // ISO8601DateFormatter is documented thread-safe, but isn't marked
    // Sendable, so opt out of isolation checking explicitly.
    private nonisolated(unsafe) static let iso8601Formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        return f
    }()

    // Maps a single sample onto the wire model. Returns nil for sample kinds
    // Fuente doesn't understand or for quantity samples whose value is
    // incompatible with the preferred unit.
    //
    // `nonisolated` so callers can run the (pure, deterministic) mapping off
    // the main actor; the project defaults every declaration to `@MainActor`.
    nonisolated static func record(from sample: HKSample) -> Health_HealthRecord? {
        var record = Health_HealthRecord()
        record.type = sample.sampleType.identifier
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
                dict[entry.key] = stringifyMetadataValue(entry.value)
            }
        }

        // Differentiate between numeric records (Quantity), categorical
        // state records (Sleep), and workouts.
        if let quantitySample = sample as? HKQuantitySample {
            let unit = preferredUnit(for: quantitySample.quantityType)
            // Guard against a unit/quantity mismatch, which would make
            // doubleValue(for:) throw an uncatchable ObjC exception.
            guard quantitySample.quantity.is(compatibleWith: unit) else {
                Self.logger.debug("Skipping \(quantitySample.quantityType.identifier, privacy: .public): value not compatible with unit \(unit.unitString, privacy: .public)")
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

    // Safely assign corresponding scientific units to prevent runtime app panics
    nonisolated static func preferredUnit(for type: HKQuantityType) -> HKUnit {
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
    nonisolated static func sourceRevision(from revision: HKSourceRevision) -> Health_SourceRevision {
        var source = Health_SourceRevision()
        source.name = revision.source.name
        source.bundleIdentifier = revision.source.bundleIdentifier
        source.version = revision.version ?? ""
        let os = revision.operatingSystemVersion
        source.operatingSystemVersion = "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        return source
    }

    // Maps HKDevice hardware details onto the Protobuf message.
    nonisolated static func deviceInfo(from device: HKDevice) -> Health_Device {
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
    nonisolated static func workoutInfo(from workout: HKWorkout) -> Health_Workout {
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
        info.totalDistance = distanceTypes.reduce(0) { total, identifier in
            total + (workoutSum(workout, identifier, unit: .meter()) ?? 0)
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
    private nonisolated static func workoutSum(_ workout: HKWorkout, _ identifier: HKQuantityTypeIdentifier, unit: HKUnit) -> Double? {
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
    nonisolated static func stringifyMetadataValue(_ value: Any) -> String {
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
            return iso8601Formatter.string(from: date)
        default:
            return String(describing: value)
        }
    }
}
