//
//  HealthRecordDetail.swift
//  Fuente
//
//  Maps the sample kinds that don't fit value + unit (blood pressure, ECGs,
//  audiograms, State of Mind, workout routes, medication doses) and the
//  profile characteristics onto
//  Health_RecordDetail. Pure and deterministic, like HealthRecordMapper.
//

import Foundation
import CoreLocation
import HealthKit
import SwiftProtobuf

nonisolated enum HealthRecordDetail {

    // The profile is a snapshot, not a HealthKit sample, so it gets a fixed
    // type and uuid. Each sync replaces the previous snapshot.
    static let profileType = "FuenteProfile"
    static let profileUUID = "profile"

    // MARK: Samples

    static func bloodPressure(from correlation: HKCorrelation) -> Health_BloodPressure? {
        guard
            let systolicType = HKQuantityType.quantityType(forIdentifier: .bloodPressureSystolic),
            let diastolicType = HKQuantityType.quantityType(forIdentifier: .bloodPressureDiastolic),
            let systolic = correlation.objects(for: systolicType).first as? HKQuantitySample,
            let diastolic = correlation.objects(for: diastolicType).first as? HKQuantitySample
        else { return nil }
        let mmHg = HKUnit.millimeterOfMercury()
        guard systolic.quantity.is(compatibleWith: mmHg), diastolic.quantity.is(compatibleWith: mmHg) else { return nil }

        var detail = Health_BloodPressure()
        detail.systolicMmhg = systolic.quantity.doubleValue(for: mmHg)
        detail.diastolicMmhg = diastolic.quantity.doubleValue(for: mmHg)
        detail.systolicUuid = systolic.uuid.uuidString
        detail.diastolicUuid = diastolic.uuid.uuidString
        return detail
    }

    static func electrocardiogram(from ecg: HKElectrocardiogram, voltages: [Float]) -> Health_Electrocardiogram {
        electrocardiogram(
            classification: ecg.classification.rawValue,
            symptomsStatus: ecg.symptomsStatus.rawValue,
            averageHeartRate: ecg.averageHeartRate,
            samplingFrequency: ecg.samplingFrequency,
            numberOfVoltageMeasurements: ecg.numberOfVoltageMeasurements,
            voltages: voltages
        )
    }

    // Split out because HKElectrocardiogram has no public initializer, so
    // tests drive the mapping through this.
    static func electrocardiogram(
        classification: Int,
        symptomsStatus: Int,
        averageHeartRate: HKQuantity?,
        samplingFrequency: HKQuantity?,
        numberOfVoltageMeasurements: Int,
        voltages: [Float]
    ) -> Health_Electrocardiogram {
        var detail = Health_Electrocardiogram()
        detail.classification = name(classification, in: ecgClassifications)
        detail.symptomsStatus = name(symptomsStatus, in: ecgSymptomsStatuses)
        let bpm = HKUnit.count().unitDivided(by: .minute())
        if let hr = averageHeartRate, hr.is(compatibleWith: bpm) {
            detail.averageHeartRateBpm = hr.doubleValue(for: bpm)
        }
        if let hz = samplingFrequency, hz.is(compatibleWith: .hertz()) {
            detail.samplingFrequencyHz = hz.doubleValue(for: .hertz())
        }
        detail.numberOfVoltageMeasurements = Int32(clamping: numberOfVoltageMeasurements)
        detail.voltagesMicrovolts = voltages
        return detail
    }

    static func audiogram(from sample: HKAudiogramSample) -> Health_Audiogram {
        let dBHL = HKUnit.decibelHearingLevel()
        var detail = Health_Audiogram()
        for point in sample.sensitivityPoints {
            var out = Health_AudiogramPoint()
            if point.frequency.is(compatibleWith: .hertz()) {
                out.frequencyHz = point.frequency.doubleValue(for: .hertz())
            }
            for test in point.tests where test.sensitivity.is(compatibleWith: dBHL) {
                var t = Health_AudiogramTest()
                t.side = name(test.side.rawValue, in: audiogramSides)
                t.conduction = name(test.type.rawValue, in: conductionTypes)
                t.sensitivityDbhl = test.sensitivity.doubleValue(for: dBHL)
                t.masked = test.masked
                if let lower = test.clampingRange?.lowerBound, lower.is(compatibleWith: dBHL) {
                    t.clampLowerDbhl = lower.doubleValue(for: dBHL)
                }
                if let upper = test.clampingRange?.upperBound, upper.is(compatibleWith: dBHL) {
                    t.clampUpperDbhl = upper.doubleValue(for: dBHL)
                }
                out.tests.append(t)
            }
            detail.points.append(out)
        }
        return detail
    }

    static func stateOfMind(from sample: HKStateOfMind) -> Health_StateOfMind {
        var detail = Health_StateOfMind()
        detail.kind = name(sample.kind.rawValue, in: stateOfMindKinds)
        detail.valence = sample.valence
        detail.valenceClassification = name(sample.valenceClassification.rawValue, in: valenceClassifications)
        detail.labels = sample.labels.map { name($0.rawValue, in: stateOfMindLabels) }
        detail.associations = sample.associations.map { name($0.rawValue, in: stateOfMindAssociations) }
        return detail
    }

    static func workoutRoute(workoutUUID: UUID?, locations: [CLLocation]) -> Health_WorkoutRoute {
        var detail = Health_WorkoutRoute()
        detail.workoutUuid = workoutUUID?.uuidString ?? ""
        detail.points = locations.map { location in
            var point = Health_RoutePoint()
            point.timestamp = location.timestamp.timeIntervalSince1970
            point.latitude = location.coordinate.latitude
            point.longitude = location.coordinate.longitude
            point.altitudeM = location.altitude
            point.horizontalAccuracyM = location.horizontalAccuracy
            point.verticalAccuracyM = location.verticalAccuracy
            point.speedMps = location.speed
            point.speedAccuracyMps = location.speedAccuracy
            point.courseDegrees = location.course
            point.courseAccuracyDegrees = location.courseAccuracy
            return point
        }
        return detail
    }

    // The workout a route was recorded during: the one overlapping it the
    // most. HealthKit doesn't link a route back to its workout directly.
    static func matchingWorkout(start: Date, end: Date, in workouts: [(uuid: UUID, start: Date, end: Date)]) -> UUID? {
        var best: (uuid: UUID, overlap: TimeInterval)?
        for workout in workouts {
            let overlap = min(end, workout.end).timeIntervalSince(max(start, workout.start))
            // A route needs real overlap, except a single-point route,
            // which has no duration and only has to fall inside the workout.
            guard overlap > 0 || (overlap == 0 && start == end) else { continue }
            if best == nil || overlap > best!.overlap { best = (workout.uuid, overlap) }
        }
        return best?.uuid
    }

    // The parts of HKUserAnnotatedMedication a dose record names.
    struct MedicationInfo: Equatable {
        var name: String
        var nickname: String?
        var form: String
    }

    static func medicationInfo(from medication: HKUserAnnotatedMedication) -> MedicationInfo {
        MedicationInfo(
            name: medication.medication.displayText,
            nickname: medication.nickname,
            form: medication.medication.generalForm.rawValue
        )
    }

    // Pairs each dose with its medication. A dose with no match may be a
    // race, sharing having changed between the dose query and the
    // medication query, so the medications are fetched once more. A dose
    // still unmatched after that belongs to a medication that's no longer
    // shared or no longer exists. It's left out of the result and exported
    // without a name, so one such dose never holds back the others.
    static func matchMedications<ID: Hashable>(
        doses: [(uuid: UUID, medication: ID)],
        fetchMedications: () async throws -> [(id: ID, info: MedicationInfo)]
    ) async throws -> (matched: [UUID: MedicationInfo], unmatched: [UUID]) {
        func match(_ medications: [(id: ID, info: MedicationInfo)]) -> ([UUID: MedicationInfo], [UUID]) {
            let byID = Dictionary(medications.map { ($0.id, $0.info) }, uniquingKeysWith: { first, _ in first })
            var matched: [UUID: MedicationInfo] = [:]
            var unmatched: [UUID] = []
            for dose in doses {
                if let info = byID[dose.medication] { matched[dose.uuid] = info } else { unmatched.append(dose.uuid) }
            }
            return (matched, unmatched)
        }
        let first = match(try await fetchMedications())
        if first.1.isEmpty { return first }
        return match(try await fetchMedications())
    }

    static func medicationDose(from event: HKMedicationDoseEvent, medication: MedicationInfo?) -> Health_MedicationDose {
        medicationDose(
            logStatus: event.logStatus.rawValue,
            scheduleType: event.scheduleType.rawValue,
            scheduledDate: event.scheduledDate,
            doseQuantity: event.doseQuantity,
            scheduledDoseQuantity: event.scheduledDoseQuantity,
            unit: event.unit.unitString,
            medication: medication
        )
    }

    // Split out because HKMedicationDoseEvent has no public initializer, so
    // tests drive the mapping through this.
    static func medicationDose(
        logStatus: Int,
        scheduleType: Int,
        scheduledDate: Date?,
        doseQuantity: Double?,
        scheduledDoseQuantity: Double?,
        unit: String,
        medication: MedicationInfo?
    ) -> Health_MedicationDose {
        var detail = Health_MedicationDose()
        if let medication {
            detail.medicationName = medication.name
            detail.medicationNickname = medication.nickname ?? ""
            detail.form = medication.form
        }
        detail.logStatus = name(logStatus, in: doseLogStatuses)
        detail.scheduleType = name(scheduleType, in: doseScheduleTypes)
        if let scheduledDate {
            detail.scheduledDate = Google_Protobuf_Timestamp(date: scheduledDate)
        }
        if let doseQuantity { detail.doseQuantity = doseQuantity }
        if let scheduledDoseQuantity { detail.scheduledDoseQuantity = scheduledDoseQuantity }
        detail.unit = unit
        return detail
    }

    // MARK: Profile

    // Raw HealthKit characteristic values; nil when unset or not shared.
    struct ProfileValues: Equatable {
        var birthDate: DateComponents?
        var biologicalSex: Int?
        var bloodType: Int?
        var skinType: Int?
        var wheelchairUse: Int?
        var moveMode: Int?
    }

    // Nil when nothing is set or shared, so an empty profile isn't exported.
    static func profileRecord(_ values: ProfileValues, now: Date) -> Health_HealthRecord? {
        var profile = Health_Profile()
        if let d = values.birthDate, let year = d.year, let month = d.month, let day = d.day {
            profile.birthDate = String(format: "%04d-%02d-%02d", year, month, day)
        }
        // "notSet" (raw 0) means the user never filled the field in.
        func set(_ raw: Int?, _ table: [Int: String]) -> String {
            guard let raw, raw != 0 else { return "" }
            return name(raw, in: table)
        }
        profile.biologicalSex = set(values.biologicalSex, biologicalSexes)
        profile.bloodType = set(values.bloodType, bloodTypes)
        profile.fitzpatrickSkinType = set(values.skinType, skinTypes)
        profile.wheelchairUse = set(values.wheelchairUse, wheelchairUses)
        profile.activityMoveMode = set(values.moveMode, moveModes)
        guard profile != Health_Profile() else { return nil }

        var record = Health_HealthRecord()
        record.uuid = profileUUID
        record.type = profileType
        record.timestamp = Google_Protobuf_Timestamp(date: now)
        record.startDate = record.timestamp
        record.endDate = record.timestamp
        record.detail.profile = profile
        return record
    }

    // MARK: Enum names

    // lowerCamel case names, so exports stay readable and stable even if a
    // future SDK renames a Swift case. Unknown values keep their raw number.
    static func name(_ raw: Int, in table: [Int: String]) -> String {
        table[raw] ?? "unknown(\(raw))"
    }

    // HKStateOfMindLabel
    static let stateOfMindLabels: [Int: String] = [1: "amazed", 2: "amused", 3: "angry", 4: "anxious", 5: "ashamed", 6: "brave", 7: "calm", 8: "content", 9: "disappointed", 10: "discouraged", 11: "disgusted", 12: "embarrassed", 13: "excited", 14: "frustrated", 15: "grateful", 16: "guilty", 17: "happy", 18: "hopeless", 19: "irritated", 20: "jealous", 21: "joyful", 22: "lonely", 23: "passionate", 24: "peaceful", 25: "proud", 26: "relieved", 27: "sad", 28: "scared", 29: "stressed", 30: "surprised", 31: "worried", 32: "annoyed", 33: "confident", 34: "drained", 35: "hopeful", 36: "indifferent", 37: "overwhelmed", 38: "satisfied"]
    // HKStateOfMindAssociation
    static let stateOfMindAssociations: [Int: String] = [1: "community", 2: "currentEvents", 3: "dating", 4: "education", 5: "family", 6: "fitness", 7: "friends", 8: "health", 9: "hobbies", 10: "identity", 11: "money", 12: "partner", 13: "selfCare", 14: "spirituality", 15: "tasks", 16: "travel", 17: "work", 18: "weather"]
    // HKStateOfMindKind
    static let stateOfMindKinds: [Int: String] = [1: "momentaryEmotion", 2: "dailyMood"]
    // HKStateOfMindValenceClassification
    static let valenceClassifications: [Int: String] = [1: "veryUnpleasant", 2: "unpleasant", 3: "slightlyUnpleasant", 4: "neutral", 5: "slightlyPleasant", 6: "pleasant", 7: "veryPleasant"]
    // HKElectrocardiogramClassification
    static let ecgClassifications: [Int: String] = [0: "notSet", 1: "sinusRhythm", 2: "atrialFibrillation", 3: "inconclusiveLowHeartRate", 4: "inconclusiveHighHeartRate", 5: "inconclusivePoorReading", 6: "inconclusiveOther", 100: "unrecognized"]
    // HKElectrocardiogramSymptomsStatus
    static let ecgSymptomsStatuses: [Int: String] = [0: "notSet", 1: "none", 2: "present"]
    // HKBiologicalSex
    static let biologicalSexes: [Int: String] = [0: "notSet", 1: "female", 2: "male", 3: "other"]
    // HKBloodType
    static let bloodTypes: [Int: String] = [0: "notSet", 1: "aPositive", 2: "aNegative", 3: "bPositive", 4: "bNegative", 5: "abPositive", 6: "abNegative", 7: "oPositive", 8: "oNegative"]
    // HKFitzpatrickSkinType
    static let skinTypes: [Int: String] = [0: "notSet", 1: "I", 2: "II", 3: "III", 4: "IV", 5: "V", 6: "VI"]
    // HKWheelchairUse
    static let wheelchairUses: [Int: String] = [0: "notSet", 1: "no", 2: "yes"]
    // HKActivityMoveMode
    static let moveModes: [Int: String] = [1: "activeEnergy", 2: "appleMoveTime"]
    // HKMedicationDoseEvent.LogStatus
    static let doseLogStatuses: [Int: String] = [1: "notInteracted", 2: "notificationNotSent", 3: "snoozed", 4: "taken", 5: "skipped", 6: "notLogged"]
    // HKMedicationDoseEvent.ScheduleType
    static let doseScheduleTypes: [Int: String] = [1: "asNeeded", 2: "schedule"]
    // HKAudiogramSensitivityTestSide
    static let audiogramSides: [Int: String] = [0: "left", 1: "right"]
    // HKAudiogramConductionType
    static let conductionTypes: [Int: String] = [0: "air"]
}
