//
//  HealthProtoTests.swift
//  FuenteTests
//
//  Exercises the generated Protobuf wire model that keeps the iOS app and the
//  Go backend in sync. These tests assert that a payload survives a
//  serialize -> deserialize round trip unchanged, since that binary stream is
//  exactly what gets POSTed to the backend.
//

import Foundation
import Testing
import SwiftProtobuf
@testable import Fuente

struct HealthProtoTests {

    // A single quantity record should round-trip every scalar field intact.
    @Test func healthRecordRoundTripsScalarFields() throws {
        var record = Health_HealthRecord()
        record.type = "HKQuantityTypeIdentifierHeartRate"
        record.value = 72.5
        record.unit = "count/min"
        record.uuid = "1E2D3C4B-5A69-4788-9605-1122334455AA"

        let bytes = try record.serializedData()
        let decoded = try Health_HealthRecord(serializedBytes: bytes)

        #expect(decoded.type == record.type)
        #expect(decoded.value == record.value)
        #expect(decoded.unit == record.unit)
        #expect(decoded.uuid == record.uuid)
    }

    // The timestamp is a nested google.protobuf.Timestamp; verify it survives
    // the round trip to the same instant the app read off a HealthKit sample.
    @Test func healthRecordPreservesTimestamp() throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        var record = Health_HealthRecord()
        record.type = "HKCategoryTypeIdentifierSleepAnalysis"
        record.timestamp = Google_Protobuf_Timestamp(date: date)

        let decoded = try Health_HealthRecord(serializedBytes: try record.serializedData())

        #expect(decoded.hasTimestamp)
        #expect(decoded.timestamp.date.timeIntervalSince1970 == date.timeIntervalSince1970)
    }

    // A full export payload with several records is what the backend ingests;
    // confirm the user id and every record round-trip in order.
    @Test func exportPayloadRoundTripsAllRecords() throws {
        var first = Health_HealthRecord()
        first.type = "HKQuantityTypeIdentifierStepCount"
        first.value = 1234
        first.unit = "count"

        var second = Health_HealthRecord()
        second.type = "HKQuantityTypeIdentifierBodyMass"
        second.value = 74.5
        second.unit = "kg"

        var payload = Health_HealthExportPayload()
        payload.userID = "pat-v"
        payload.records = [first, second]

        let decoded = try Health_HealthExportPayload(serializedBytes: try payload.serializedData())

        #expect(decoded.userID == "pat-v")
        #expect(decoded.records.count == 2)
        #expect(decoded.records[0].type == "HKQuantityTypeIdentifierStepCount")
        #expect(decoded.records[0].value == 1234)
        #expect(decoded.records[1].type == "HKQuantityTypeIdentifierBodyMass")
        #expect(decoded.records[1].unit == "kg")
    }

    // An empty payload should still serialize and decode with proto3 defaults.
    @Test func emptyPayloadSerializes() throws {
        let payload = Health_HealthExportPayload()

        let decoded = try Health_HealthExportPayload(serializedBytes: try payload.serializedData())

        #expect(decoded.userID.isEmpty)
        #expect(decoded.records.isEmpty)
    }

    // Unset optional fields carry proto3 defaults, and the message-typed
    // timestamp reports as absent until assigned.
    @Test func unsetFieldsUseProto3Defaults() {
        let record = Health_HealthRecord()

        #expect(record.type.isEmpty)
        #expect(record.value == 0)
        #expect(record.unit.isEmpty)
        #expect(record.uuid.isEmpty)
        #expect(!record.hasTimestamp)
    }
}
