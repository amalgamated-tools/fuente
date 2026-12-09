//
//  HealthRecordDetailTests.swift
//  FuenteTests
//

import CoreLocation
import Foundation
import HealthKit
import SwiftProtobuf
import Testing
@testable import Fuente

struct HealthRecordDetailTests {

    private func bloodPressure(systolic: Double, diastolic: Double) -> HKCorrelation {
        let now = Date()
        let mmHg = HKUnit.millimeterOfMercury()
        let s = HKQuantitySample(type: HKQuantityType(.bloodPressureSystolic),
                                 quantity: HKQuantity(unit: mmHg, doubleValue: systolic), start: now, end: now)
        let d = HKQuantitySample(type: HKQuantityType(.bloodPressureDiastolic),
                                 quantity: HKQuantity(unit: mmHg, doubleValue: diastolic), start: now, end: now)
        return HKCorrelation(type: HKCorrelationType(.bloodPressure), start: now, end: now, objects: [s, d])
    }

    @Test func bloodPressurePairsSystolicAndDiastolic() throws {
        let correlation = bloodPressure(systolic: 121, diastolic: 79)

        let record = try #require(HealthRecordMapper.record(from: correlation))

        #expect(record.uuid == correlation.uuid.uuidString)
        #expect(record.type == HKCorrelationTypeIdentifier.bloodPressure.rawValue)
        let bp = record.detail.bloodPressure
        #expect(bp.systolicMmhg == 121)
        #expect(bp.diastolicMmhg == 79)
        let samples = correlation.objects.compactMap { $0 as? HKQuantitySample }
        let systolic = try #require(samples.first { $0.quantityType == HKQuantityType(.bloodPressureSystolic) })
        #expect(bp.systolicUuid == systolic.uuid.uuidString)
        #expect(!bp.diastolicUuid.isEmpty && bp.diastolicUuid != bp.systolicUuid)
    }

    @Test func otherCorrelationsAreSkipped() {
        let now = Date()
        let food = HKCorrelation(type: HKCorrelationType(.food), start: now, end: now, objects: [
            HKQuantitySample(type: HKQuantityType(.dietaryEnergyConsumed),
                             quantity: HKQuantity(unit: .kilocalorie(), doubleValue: 200), start: now, end: now)
        ])
        #expect(HealthRecordMapper.record(from: food) == nil)
    }

    @Test func electrocardiogramKeepsClassificationRatesAndVoltages() {
        let detail = HealthRecordDetail.electrocardiogram(
            classification: HKElectrocardiogram.Classification.atrialFibrillation.rawValue,
            symptomsStatus: HKElectrocardiogram.SymptomsStatus.present.rawValue,
            averageHeartRate: HKQuantity(unit: .count().unitDivided(by: .minute()), doubleValue: 88),
            samplingFrequency: HKQuantity(unit: .hertz(), doubleValue: 512),
            numberOfVoltageMeasurements: 3,
            voltages: [1.5, -2, 30]
        )

        #expect(detail.classification == "atrialFibrillation")
        #expect(detail.symptomsStatus == "present")
        #expect(detail.averageHeartRateBpm == 88)
        #expect(detail.samplingFrequencyHz == 512)
        #expect(detail.numberOfVoltageMeasurements == 3)
        #expect(detail.voltagesMicrovolts == [1.5, -2, 30])
    }

    @Test func stateOfMindUsesReadableNames() throws {
        let sample = HKStateOfMind(date: Date(), kind: .dailyMood, valence: 0.4,
                                   labels: [.calm, .grateful], associations: [.family, .selfCare])

        let record = try #require(HealthRecordMapper.record(from: sample))

        let mood = record.detail.stateOfMind
        #expect(mood.kind == "dailyMood")
        #expect(mood.valence == 0.4)
        #expect(mood.valenceClassification == "slightlyPleasant")
        #expect(mood.labels == ["calm", "grateful"])
        #expect(mood.associations == ["family", "selfCare"])
    }

    @Test func audiogramKeepsEveryTestPerFrequency() throws {
        let dBHL = HKUnit.decibelHearingLevel()
        let left = try HKAudiogramSensitivityTest(
            sensitivity: HKQuantity(unit: dBHL, doubleValue: 15), type: .air, masked: false, side: .left, clampingRange: nil)
        let right = try HKAudiogramSensitivityTest(
            sensitivity: HKQuantity(unit: dBHL, doubleValue: 25), type: .air, masked: true, side: .right, clampingRange: nil)
        let point = try HKAudiogramSensitivityPoint(
            frequency: HKQuantity(unit: .hertz(), doubleValue: 1000), tests: [left, right])
        let now = Date()
        let sample = HKAudiogramSample(sensitivityPoints: [point], start: now, end: now, device: nil, metadata: nil)

        let record = try #require(HealthRecordMapper.record(from: sample))

        let points = record.detail.audiogram.points
        #expect(points.count == 1)
        #expect(points.first?.frequencyHz == 1000)
        let tests = try #require(points.first?.tests)
        #expect(tests.map(\.side) == ["left", "right"])
        #expect(tests.map(\.sensitivityDbhl) == [15, 25])
        #expect(tests.map(\.masked) == [false, true])
        #expect(tests.allSatisfy { $0.conduction == "air" && !$0.hasClampLowerDbhl })
    }

    @Test func profileLeavesOutUnsetFields() throws {
        let values = HealthRecordDetail.ProfileValues(
            birthDate: DateComponents(year: 1984, month: 3, day: 7),
            biologicalSex: HKBiologicalSex.notSet.rawValue,
            bloodType: HKBloodType.abNegative.rawValue,
            skinType: HKFitzpatrickSkinType.IV.rawValue,
            wheelchairUse: HKWheelchairUse.no.rawValue,
            moveMode: nil
        )

        let record = try #require(HealthRecordDetail.profileRecord(values, now: Date()))

        #expect(record.uuid == HealthRecordDetail.profileUUID)
        #expect(record.type == HealthRecordDetail.profileType)
        let profile = record.detail.profile
        #expect(profile.birthDate == "1984-03-07")
        #expect(profile.biologicalSex == "")
        #expect(profile.bloodType == "abNegative")
        #expect(profile.fitzpatrickSkinType == "IV")
        #expect(profile.wheelchairUse == "no")
        #expect(profile.activityMoveMode == "")
    }

    @Test func workoutRouteKeepsEveryLocationField() throws {
        let workout = UUID()
        let location = CLLocation(
            coordinate: CLLocationCoordinate2D(latitude: 40.5, longitude: -74.25),
            altitude: 12, horizontalAccuracy: 5, verticalAccuracy: 3,
            course: 90, courseAccuracy: 10, speed: 2.5, speedAccuracy: 0.5,
            timestamp: Date(timeIntervalSince1970: 1_000)
        )

        let route = HealthRecordDetail.workoutRoute(workoutUUID: workout, locations: [location])

        #expect(route.workoutUuid == workout.uuidString)
        let point = try #require(route.points.first)
        #expect(point.timestamp == 1_000)
        #expect(point.latitude == 40.5 && point.longitude == -74.25)
        #expect(point.altitudeM == 12)
        #expect(point.horizontalAccuracyM == 5 && point.verticalAccuracyM == 3)
        #expect(point.speedMps == 2.5 && point.speedAccuracyMps == 0.5)
        #expect(point.courseDegrees == 90 && point.courseAccuracyDegrees == 10)
        #expect(HealthRecordDetail.workoutRoute(workoutUUID: nil, locations: []).workoutUuid == "")
    }

    @Test func routeMatchesTheWorkoutItOverlapsMost() {
        let t = { (s: TimeInterval) in Date(timeIntervalSince1970: s) }
        let brief = UUID(), main = UUID(), elsewhere = UUID()
        let workouts = [(uuid: brief, start: t(0), end: t(150)),
                        (uuid: main, start: t(100), end: t(1_000)),
                        (uuid: elsewhere, start: t(5_000), end: t(6_000))]

        #expect(HealthRecordDetail.matchingWorkout(start: t(120), end: t(900), in: workouts) == main)
        // A single-point route has no duration but still sits in its workout.
        #expect(HealthRecordDetail.matchingWorkout(start: t(5_500), end: t(5_500), in: workouts) == elsewhere)
        #expect(HealthRecordDetail.matchingWorkout(start: t(2_000), end: t(3_000), in: workouts) == nil)
        // A route with duration that only touches a workout's edge isn't its route.
        #expect(HealthRecordDetail.matchingWorkout(start: t(1_000), end: t(2_000), in: workouts) == nil)
        #expect(HealthRecordDetail.matchingWorkout(start: t(4_000), end: t(5_000), in: workouts) == nil)
        // A single-point route at a workout's edge still matches.
        #expect(HealthRecordDetail.matchingWorkout(start: t(6_000), end: t(6_000), in: workouts) == elsewhere)
    }

    @Test func medicationDoseNamesTheMedicationAndStatus() {
        let scheduled = Date(timeIntervalSince1970: 2_000)
        let dose = HealthRecordDetail.medicationDose(
            logStatus: HKMedicationDoseEvent.LogStatus.taken.rawValue,
            scheduleType: HKMedicationDoseEvent.ScheduleType.schedule.rawValue,
            scheduledDate: scheduled, doseQuantity: 2, scheduledDoseQuantity: 1, unit: "count",
            medication: .init(name: "Vitamin D3", nickname: "Sunshine", form: "tablet")
        )

        #expect(dose.medicationName == "Vitamin D3")
        #expect(dose.medicationNickname == "Sunshine")
        #expect(dose.form == "tablet")
        #expect(dose.logStatus == "taken")
        #expect(dose.scheduleType == "schedule")
        #expect(dose.scheduledDate == Google_Protobuf_Timestamp(date: scheduled))
        #expect(dose.doseQuantity == 2 && dose.scheduledDoseQuantity == 1)
        #expect(dose.unit == "count")
    }

    // A skipped as-needed dose has no amounts; they stay unset, not 0.
    @Test func medicationDoseLeavesMissingAmountsUnset() {
        let dose = HealthRecordDetail.medicationDose(
            logStatus: HKMedicationDoseEvent.LogStatus.skipped.rawValue,
            scheduleType: HKMedicationDoseEvent.ScheduleType.asNeeded.rawValue,
            scheduledDate: nil, doseQuantity: nil, scheduledDoseQuantity: nil, unit: "count",
            medication: nil
        )

        #expect(dose.logStatus == "skipped")
        #expect(dose.scheduleType == "asNeeded")
        #expect(!dose.hasDoseQuantity && !dose.hasScheduledDoseQuantity && !dose.hasScheduledDate)
        #expect(dose.medicationName == "")
    }

    @Test func emptyProfileIsNotExported() {
        let values = HealthRecordDetail.ProfileValues(biologicalSex: 0, bloodType: 0)
        #expect(HealthRecordDetail.profileRecord(values, now: Date()) == nil)
    }

    @Test func unknownEnumValuesKeepTheirRawNumber() {
        #expect(HealthRecordDetail.name(999, in: HealthRecordDetail.bloodTypes) == "unknown(999)")
    }

    // Raw values are hard-coded from the SDK headers; check they still match.
    @Test func enumTablesMatchTheSDK() {
        #expect(HealthRecordDetail.ecgClassifications[HKElectrocardiogram.Classification.unrecognized.rawValue] == "unrecognized")
        #expect(HealthRecordDetail.bloodTypes[HKBloodType.oNegative.rawValue] == "oNegative")
        #expect(HealthRecordDetail.skinTypes[HKFitzpatrickSkinType.VI.rawValue] == "VI")
        #expect(HealthRecordDetail.stateOfMindLabels[HKStateOfMind.Label.satisfied.rawValue] == "satisfied")
        #expect(HealthRecordDetail.stateOfMindAssociations[HKStateOfMind.Association.weather.rawValue] == "weather")
        #expect(HealthRecordDetail.valenceClassifications[HKStateOfMind.ValenceClassification.veryPleasant.rawValue] == "veryPleasant")
        #expect(HealthRecordDetail.moveModes[HKActivityMoveMode.appleMoveTime.rawValue] == "appleMoveTime")
        #expect(HealthRecordDetail.audiogramSides[HKAudiogramSensitivityTestSide.right.rawValue] == "right")
        #expect(HealthRecordDetail.wheelchairUses[HKWheelchairUse.yes.rawValue] == "yes")
        #expect(HealthRecordDetail.biologicalSexes[HKBiologicalSex.other.rawValue] == "other")
        #expect(HealthRecordDetail.doseLogStatuses[HKMedicationDoseEvent.LogStatus.notLogged.rawValue] == "notLogged")
        #expect(HealthRecordDetail.doseLogStatuses[HKMedicationDoseEvent.LogStatus.notInteracted.rawValue] == "notInteracted")
        #expect(HealthRecordDetail.doseScheduleTypes[HKMedicationDoseEvent.ScheduleType.schedule.rawValue] == "schedule")
    }
}

struct MedicationMatchTests {
    let vitaminD = HealthRecordDetail.MedicationInfo(name: "Vitamin D", nickname: nil, form: "tablet")
    let iron = HealthRecordDetail.MedicationInfo(name: "Iron", nickname: "morning", form: "capsule")

    @Test func pairsEachDoseWithItsMedication() async throws {
        let a = UUID(), b = UUID(), c = UUID()
        var fetches = 0
        let result = try await HealthRecordDetail.matchMedications(doses: [(a, "d"), (b, "i"), (c, "d")]) {
            fetches += 1
            return [("d", vitaminD), ("i", iron)]
        }
        #expect(result.matched == [a: vitaminD, b: iron, c: vitaminD])
        #expect(result.unmatched.isEmpty)
        #expect(fetches == 1)
    }

    // Sharing changed between the dose and medication queries: the second
    // fetch sees the medication, so the dose keeps its name.
    @Test func refetchesOnceWhenADoseHasNoMatch() async throws {
        let a = UUID()
        var fetches = 0
        let result = try await HealthRecordDetail.matchMedications(doses: [(a, "d")]) {
            fetches += 1
            return fetches == 1 ? [] : [("d", vitaminD)]
        }
        #expect(result.matched == [a: vitaminD])
        #expect(result.unmatched.isEmpty)
        #expect(fetches == 2)
    }

    // A medication that's no longer shared must not hold back the others'
    // doses, or the dose type would fail on every sync.
    @Test func unsharedMedicationDoesNotBlockOtherDoses() async throws {
        let shared = UUID(), gone = UUID()
        var fetches = 0
        let result = try await HealthRecordDetail.matchMedications(doses: [(shared, "d"), (gone, "gone")]) {
            fetches += 1
            return [("d", vitaminD)]
        }
        #expect(result.matched == [shared: vitaminD])
        #expect(result.unmatched == [gone])
        #expect(fetches == 2)
    }
}
