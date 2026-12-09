//
//  HealthRecordDetailTests.swift
//  FuenteTests
//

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
    }
}
