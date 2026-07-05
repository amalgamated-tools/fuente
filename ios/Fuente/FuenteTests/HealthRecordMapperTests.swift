//
//  HealthRecordMapperTests.swift
//  FuenteTests
//
//  The mapper is pure (no store, no network), so its unit table and
//  metadata stringification can be tested directly.
//

import Foundation
import HealthKit
import SwiftProtobuf
import Testing
@testable import Fuente

struct HealthRecordMapperTests {

    // Spot-check the unit table for representative quantity types.
    @Test func preferredUnitMapsKnownTypes() throws {
        let heartRate = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        let bodyMass = try #require(HKQuantityType.quantityType(forIdentifier: .bodyMass))
        let stepCount = try #require(HKQuantityType.quantityType(forIdentifier: .stepCount))
        let water = try #require(HKQuantityType.quantityType(forIdentifier: .dietaryWater))

        #expect(HealthRecordMapper.preferredUnit(for: heartRate) == HKUnit.count().unitDivided(by: .minute()))
        #expect(HealthRecordMapper.preferredUnit(for: bodyMass) == HKUnit.gramUnit(with: .kilo))
        #expect(HealthRecordMapper.preferredUnit(for: stepCount) == HKUnit.count())
        #expect(HealthRecordMapper.preferredUnit(for: water) == HKUnit.liter())
    }

    // A quantity sample maps onto the wire model with value, unit, interval,
    // and identifiers intact.
    @Test func quantitySampleMapsToRecord() throws {
        let heartRate = try #require(HKQuantityType.quantityType(forIdentifier: .heartRate))
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let end = start.addingTimeInterval(60)
        let sample = HKQuantitySample(
            type: heartRate,
            quantity: HKQuantity(unit: HKUnit.count().unitDivided(by: .minute()), doubleValue: 72),
            start: start, end: end)

        let record = try #require(HealthRecordMapper.record(from: sample))

        #expect(record.type == "HKQuantityTypeIdentifierHeartRate")
        #expect(record.value == 72)
        #expect(record.unit == "count/min")
        #expect(record.uuid == sample.uuid.uuidString)
        #expect(record.startDate.date.timeIntervalSince1970 == start.timeIntervalSince1970)
        #expect(record.endDate.date.timeIntervalSince1970 == end.timeIntervalSince1970)
        // `timestamp` stays the end date for backwards compatibility.
        #expect(record.timestamp.date.timeIntervalSince1970 == end.timeIntervalSince1970)
    }

    // A category sample maps to the "state" pseudo-unit with its raw value.
    @Test func categorySampleMapsToStateRecord() throws {
        let sleep = try #require(HKCategoryType.categoryType(forIdentifier: .sleepAnalysis))
        let end = Date(timeIntervalSince1970: 1_700_000_000)
        let sample = HKCategorySample(
            type: sleep,
            value: HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue,
            start: end.addingTimeInterval(-7 * 3600), end: end)

        let record = try #require(HealthRecordMapper.record(from: sample))

        #expect(record.type == "HKCategoryTypeIdentifierSleepAnalysis")
        #expect(record.unit == "state")
        #expect(record.value == Double(HKCategoryValueSleepAnalysis.asleepUnspecified.rawValue))
    }

    // Metadata values stringify predictably: booleans as true/false, numbers
    // plainly, dates as ISO 8601, strings verbatim.
    @Test func stringifyMetadataValueHandlesCommonTypes() {
        #expect(HealthRecordMapper.stringifyMetadataValue("hello") == "hello")
        #expect(HealthRecordMapper.stringifyMetadataValue(NSNumber(value: true)) == "true")
        #expect(HealthRecordMapper.stringifyMetadataValue(NSNumber(value: false)) == "false")
        #expect(HealthRecordMapper.stringifyMetadataValue(NSNumber(value: 42)) == "42")
        #expect(HealthRecordMapper.stringifyMetadataValue(NSNumber(value: 1.5)) == "1.5")
        #expect(HealthRecordMapper.stringifyMetadataValue(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00Z")
    }
}
