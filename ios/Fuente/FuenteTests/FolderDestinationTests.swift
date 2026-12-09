//
//  FolderDestinationTests.swift
//  FuenteTests
//
//  Covers the folder export: the JSON Lines file format and layout, the
//  saved destination choice, and how switching destinations resets sync.
//

import Foundation
import HealthKit
import SwiftProtobuf
import Testing
@testable import Fuente

func isolatedDefaults() -> UserDefaults {
    let suite = "FuenteTests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    return defaults
}

func makeTempDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appending(path: "FuenteTests-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let heartRateID = HKQuantityTypeIdentifier.heartRate.rawValue
private let utc = TimeZone(identifier: "UTC")!

private func record(
    uuid: String = UUID().uuidString,
    start: Date,
    end: Date? = nil,
    value: Double = 70,
    unit: String = "count/min",
    type: String = heartRateID
) -> Health_HealthRecord {
    var r = Health_HealthRecord()
    r.type = type
    r.uuid = uuid
    r.value = value
    r.unit = unit
    r.startDate = Google_Protobuf_Timestamp(date: start)
    r.endDate = Google_Protobuf_Timestamp(date: end ?? start)
    r.timestamp = r.endDate
    return r
}

private func date(_ iso: String) -> Date {
    ISO8601DateFormatter().date(from: iso)!
}

// Splits a .jsonl file into parsed objects; fails the test on a bad line.
private func readLines(_ url: URL) throws -> [[String: Any]] {
    let text = try String(contentsOf: url, encoding: .utf8)
    #expect(text.hasSuffix("\n"))
    return try text.split(separator: "\n").map { line in
        try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }
}

struct FolderExportWriterTests {

    private func makeWriter(now: Date = date("2026-12-09T12:00:00Z")) throws -> FolderExportWriter {
        var writer = FolderExportWriter(root: try makeTempDirectory())
        writer.now = { now }
        writer.timeZone = utc
        return writer
    }

    @Test func writesRecordsAsJSONLinesByTypeAndUTCMonth() throws {
        let writer = try makeWriter()
        let batch = SyncBatch(typeIdentifier: heartRateID, records: [
            record(uuid: "a", start: date("2026-11-30T23:59:00Z")),
            record(uuid: "b", start: date("2026-12-01T00:00:00Z")),
            record(uuid: "c", start: date("2026-12-05T08:00:00Z"), value: 80),
        ], deletedUUIDs: [])

        try writer.write(batch)

        let dir = writer.baseURL.appending(path: "HeartRate")
        let november = try readLines(dir.appending(path: "2026-11.jsonl"))
        let december = try readLines(dir.appending(path: "2026-12.jsonl"))
        #expect(november.map { $0["uuid"] as? String } == ["a"])
        #expect(december.map { $0["uuid"] as? String } == ["b", "c"])

        let line = december[1]
        #expect(line["type"] as? String == "HeartRate")
        #expect(line["value"] as? Double == 80)
        #expect(line["unit"] as? String == "count/min")
        #expect(line["start"] as? String == "2026-12-05T08:00:00.000Z")
        #expect(line["end"] as? String == "2026-12-05T08:00:00.000Z")
        // Empty fields are left out rather than written as "" or 0.
        #expect(line["source"] == nil)
        #expect(line["metadata"] == nil)
        #expect(line["count"] == nil)
        #expect(line["workout"] == nil)
    }

    @Test func laterSyncsAppendWithoutRewriting() throws {
        let writer = try makeWriter()
        let start = date("2026-12-05T08:00:00Z")
        try writer.write(SyncBatch(typeIdentifier: heartRateID, records: [record(uuid: "a", start: start)], deletedUUIDs: []))
        try writer.write(SyncBatch(typeIdentifier: heartRateID, records: [record(uuid: "b", start: start)], deletedUUIDs: []))

        let lines = try readLines(writer.baseURL.appending(path: "HeartRate/2026-12.jsonl"))
        #expect(lines.map { $0["uuid"] as? String } == ["a", "b"])
    }

    @Test func partialLastLineIsClosedBeforeAppending() throws {
        let writer = try makeWriter()
        let file = writer.baseURL.appending(path: "HeartRate/2026-12.jsonl")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"uuid\":\"cut".utf8).write(to: file)

        try writer.write(SyncBatch(typeIdentifier: heartRateID,
                                   records: [record(uuid: "b", start: date("2026-12-05T08:00:00Z"))],
                                   deletedUUIDs: []))

        let text = try String(contentsOf: file, encoding: .utf8)
        let lines = text.split(separator: "\n")
        #expect(lines.count == 2)
        #expect(lines[0] == "{\"uuid\":\"cut")
        let parsed = try JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any]
        #expect(parsed?["uuid"] as? String == "b")
    }

    @Test func deletionsGoToTheMonthTheyWereSynced() throws {
        let writer = try makeWriter(now: date("2027-01-02T03:04:05Z"))

        try writer.write(SyncBatch(typeIdentifier: heartRateID, records: [], deletedUUIDs: ["x", "y"]))

        let lines = try readLines(writer.baseURL.appending(path: "_deletions/2027-01.jsonl"))
        #expect(lines.map { $0["uuid"] as? String } == ["x", "y"])
        #expect(lines.allSatisfy { $0["type"] as? String == "HeartRate" })
        #expect(lines.first?["deletedAt"] as? String == "2027-01-02T03:04:05.000Z")
        #expect(!FileManager.default.fileExists(atPath: writer.baseURL.appending(path: "HeartRate").path))
    }

    @Test func manifestListsEveryTypeWrittenAndReadmeIsCreated() throws {
        let writer = try makeWriter()
        let start = date("2026-12-05T08:00:00Z")
        try writer.write(SyncBatch(typeIdentifier: heartRateID, records: [record(start: start)], deletedUUIDs: []))
        try writer.write(SyncBatch(typeIdentifier: HKQuantityTypeIdentifier.stepCount.rawValue,
                                   records: [record(start: start, type: HKQuantityTypeIdentifier.stepCount.rawValue)],
                                   deletedUUIDs: []))

        let data = try Data(contentsOf: writer.baseURL.appending(path: "manifest.json"))
        let manifest = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(manifest["formatVersion"] as? Int == 1)
        #expect(manifest["types"] as? [String] == ["HeartRate", "StepCount"])
        #expect(manifest["updatedAt"] as? String == "2026-12-09T12:00:00.000Z")

        let readme = try String(contentsOf: writer.baseURL.appending(path: "README.md"), encoding: .utf8)
        #expect(readme.contains("Keep the last line for each `uuid`"))
    }

    @Test func timesUseTheSamplesRecordedTimeZone() throws {
        let writer = try makeWriter()
        var r = record(start: date("2026-12-05T08:00:00Z"))
        r.metadata = ["HKTimeZone": "America/New_York"]

        try writer.write(SyncBatch(typeIdentifier: heartRateID, records: [r], deletedUUIDs: []))

        let line = try #require(try readLines(writer.baseURL.appending(path: "HeartRate/2026-12.jsonl")).first)
        #expect(line["start"] as? String == "2026-12-05T03:00:00.000-05:00")
        #expect(line["metadata"] as? [String: String] == ["HKTimeZone": "America/New_York"])
    }

    @Test func workoutsIncludeTheirSummaryAndEvents() throws {
        let writer = try makeWriter()
        var r = record(start: date("2026-12-05T08:00:00Z"), end: date("2026-12-05T08:30:00Z"),
                       value: 1800, unit: "s", type: "HKWorkoutTypeIdentifier")
        r.workout.activityType = 37
        r.workout.duration = 1800
        r.workout.totalEnergyBurned = 250
        r.workout.totalDistance = 5000
        var event = Health_WorkoutEvent()
        event.type = 1
        event.startDate = Google_Protobuf_Timestamp(date: date("2026-12-05T08:10:00Z"))
        event.endDate = event.startDate
        r.workout.events = [event]
        r.sourceRevision.name = "Apple Watch"
        r.device.model = "Watch7,3"

        try writer.write(SyncBatch(typeIdentifier: "HKWorkoutTypeIdentifier", records: [r], deletedUUIDs: []))

        let line = try #require(try readLines(writer.baseURL.appending(path: "Workout/2026-12.jsonl")).first)
        let workout = try #require(line["workout"] as? [String: Any])
        #expect(workout["activityType"] as? Int == 37)
        #expect(workout["totalEnergyBurnedKcal"] as? Double == 250)
        #expect(workout["totalDistanceMeters"] as? Double == 5000)
        #expect(workout["totalFlightsClimbed"] == nil)
        let events = try #require(workout["events"] as? [[String: Any]])
        #expect(events.first?["start"] as? String == "2026-12-05T08:10:00.000Z")
        #expect((line["source"] as? [String: Any])?["name"] as? String == "Apple Watch")
        #expect((line["device"] as? [String: Any])?.keys.sorted() == ["model"])
    }

    @Test func detailIsWrittenInline() throws {
        let writer = try makeWriter()
        var bp = record(uuid: "bp", start: date("2026-12-01T08:00:00Z"), value: 0, unit: "",
                        type: HKCorrelationTypeIdentifier.bloodPressure.rawValue)
        bp.detail.bloodPressure.systolicMmhg = 120
        bp.detail.bloodPressure.diastolicMmhg = 80

        try writer.write(SyncBatch(typeIdentifier: bp.type, records: [bp], deletedUUIDs: []))

        let line = try #require(try readLines(writer.baseURL.appending(path: "BloodPressure/2026-12.jsonl")).first)
        let detail = try #require(line["detail"] as? [String: Any])
        let reading = try #require(detail["bloodPressure"] as? [String: Any])
        #expect(reading["systolicMmhg"] as? Double == 120)
        #expect(reading["diastolicMmhg"] as? Double == 80)
    }

    @Test func routesAndDosesAreWrittenInline() throws {
        let writer = try makeWriter()
        var route = record(uuid: "route", start: date("2026-12-01T08:00:00Z"), value: 0, unit: "",
                           type: HKSeriesType.workoutRoute().identifier)
        var point = Health_RoutePoint()
        point.latitude = 40.5
        route.detail.workoutRoute.workoutUuid = "w1"
        route.detail.workoutRoute.points = [point]
        var dose = record(uuid: "dose", start: date("2026-12-02T08:00:00Z"), value: 0, unit: "",
                          type: HKObjectType.medicationDoseEventType().identifier)
        dose.detail.medicationDose.medicationName = "Vitamin D3"
        dose.detail.medicationDose.logStatus = "taken"

        try writer.write(SyncBatch(typeIdentifier: route.type, records: [route], deletedUUIDs: []))
        try writer.write(SyncBatch(typeIdentifier: dose.type, records: [dose], deletedUUIDs: []))

        let routeLine = try #require(try readLines(writer.baseURL.appending(path: "WorkoutRoute/2026-12.jsonl")).first)
        let routeDetail = try #require((routeLine["detail"] as? [String: Any])?["workoutRoute"] as? [String: Any])
        #expect(routeDetail["workoutUuid"] as? String == "w1")
        #expect((routeDetail["points"] as? [[String: Any]])?.first?["latitude"] as? Double == 40.5)
        let doseLine = try #require(try readLines(writer.baseURL.appending(path: "MedicationDose/2026-12.jsonl")).first)
        let doseDetail = try #require((doseLine["detail"] as? [String: Any])?["medicationDose"] as? [String: Any])
        #expect(doseDetail["medicationName"] as? String == "Vitamin D3")
        #expect(doseDetail["logStatus"] as? String == "taken")
    }

    @Test func plainSamplesHaveNoDetail() throws {
        let writer = try makeWriter()
        try writer.write(SyncBatch(typeIdentifier: heartRateID, records: [record(start: date("2026-12-01T08:00:00Z"))], deletedUUIDs: []))
        let line = try #require(try readLines(writer.baseURL.appending(path: "HeartRate/2026-12.jsonl")).first)
        #expect(line["detail"] == nil)
    }

    @Test func profileReplacesTheSnapshotFile() throws {
        let writer = try makeWriter()
        let profileURL = writer.baseURL.appending(path: FolderExportWriter.profileFileName)

        for bloodType in [HKBloodType.aPositive, .oNegative] {
            let profile = try #require(HealthRecordDetail.profileRecord(.init(bloodType: bloodType.rawValue), now: Date()))
            try writer.write(SyncBatch(typeIdentifier: HealthRecordDetail.profileType, records: [profile], deletedUUIDs: []))
        }

        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: profileURL)) as? [String: Any])
        let profile = try #require(json["profile"] as? [String: Any])
        #expect(profile as NSDictionary == ["bloodType": "oNegative"] as NSDictionary)
        #expect(json["updatedAt"] is String)
        #expect(!FileManager.default.fileExists(atPath: writer.baseURL.appending(path: HealthRecordDetail.profileType).path()))
        let manifest = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: writer.baseURL.appending(path: "manifest.json"))) as? [String: Any])
        #expect((manifest["types"] as? [String])?.contains(HealthRecordDetail.profileType) != true)
    }

    @Test func profileDeletionRemovesTheSnapshotFile() throws {
        let writer = try makeWriter()
        let profileURL = writer.baseURL.appending(path: FolderExportWriter.profileFileName)
        let profile = try #require(HealthRecordDetail.profileRecord(.init(bloodType: HKBloodType.aPositive.rawValue), now: Date()))
        try writer.write(SyncBatch(typeIdentifier: HealthRecordDetail.profileType, records: [profile], deletedUUIDs: []))
        #expect(FileManager.default.fileExists(atPath: profileURL.path()))

        let deletion = SyncBatch(typeIdentifier: HealthRecordDetail.profileType, records: [], deletedUUIDs: [HealthRecordDetail.profileUUID])
        try writer.write(deletion)
        #expect(!FileManager.default.fileExists(atPath: profileURL.path()))
        // Deleting again, with no file, is fine.
        try writer.write(deletion)
    }

    @Test func typeNamesDropHealthKitPrefixes() {
        #expect(FolderExportWriter.typeName(for: HKQuantityTypeIdentifier.heartRate.rawValue) == "HeartRate")
        #expect(FolderExportWriter.typeName(for: HKCategoryTypeIdentifier.sleepAnalysis.rawValue) == "SleepAnalysis")
        #expect(FolderExportWriter.typeName(for: "HKWorkoutTypeIdentifier") == "Workout")
        #expect(FolderExportWriter.typeName(for: HKCorrelationTypeIdentifier.bloodPressure.rawValue) == "BloodPressure")
        #expect(FolderExportWriter.typeName(for: HKObjectType.electrocardiogramType().identifier) == "Electrocardiogram")
        #expect(FolderExportWriter.typeName(for: HKObjectType.audiogramSampleType().identifier) == "Audiogram")
        #expect(FolderExportWriter.typeName(for: HKObjectType.stateOfMindType().identifier) == "StateOfMind")
        #expect(FolderExportWriter.typeName(for: HKSeriesType.workoutRoute().identifier) == "WorkoutRoute")
        #expect(FolderExportWriter.typeName(for: HKObjectType.medicationDoseEventType().identifier) == "MedicationDose")
        #expect(FolderExportWriter.typeName(for: "Odd/Name:Here") == "Odd_Name_Here")
    }
}

@MainActor
struct FolderDestinationTests {

    @Test func prepareFailsWithoutAFolder() {
        let destination = FolderDestination(folder: { throw FolderDestinationError.noFolder })
        #expect(throws: FolderDestinationError.noFolder) { try destination.prepare() }
    }

    @Test func deliverWritesIntoTheChosenFolder() async throws {
        let root = try makeTempDirectory()
        let destination = FolderDestination(folder: { root })

        try await destination.deliver(SyncBatch(typeIdentifier: heartRateID,
                                                records: [record(uuid: "a", start: date("2026-12-05T08:00:00Z"))],
                                                deletedUUIDs: []))

        let lines = try readLines(root.appending(path: "Fuente/HeartRate/2026-12.jsonl"))
        #expect(lines.map { $0["uuid"] as? String } == ["a"])
    }

    @Test func selectedDestinationFollowsTheSavedKind() async throws {
        let settings = DestinationSettings(defaults: isolatedDefaults())
        let server = RecordingDestination()
        let folder = RecordingDestination()
        let selected = SelectedDestination(settings: settings, server: server, folder: folder)
        let batch = SyncBatch(typeIdentifier: heartRateID, records: [], deletedUUIDs: ["x"])

        try await selected.deliver(batch)
        settings.save(kind: .folder, folderBookmark: nil)
        try await selected.deliver(batch)

        #expect(server.batches.count == 1)
        #expect(folder.batches.count == 1)
    }
}

@MainActor
struct DestinationSettingsTests {

    @Test func defaultsToServerAndPersistsTheChoice() throws {
        let defaults = isolatedDefaults()
        let settings = DestinationSettings(defaults: defaults)
        #expect(settings.kind == .server)
        #expect(throws: FolderDestinationError.noFolder) { try settings.resolveFolder() }

        let folder = try makeTempDirectory()
        settings.save(kind: .folder, folderBookmark: try DestinationSettings.bookmark(for: folder))

        let reloaded = DestinationSettings(defaults: defaults)
        #expect(reloaded.kind == .folder)
        #expect(reloaded.folderName == folder.lastPathComponent)
        #expect(try reloaded.resolveFolder().standardizedFileURL.path == folder.standardizedFileURL.path)
    }

    @Test func sameFolderComparesWhereBookmarksPoint() throws {
        let a = try makeTempDirectory()
        let b = try makeTempDirectory()
        let bookmarkA = try DestinationSettings.bookmark(for: a)

        #expect(DestinationSettings.sameFolder(bookmarkA, try DestinationSettings.bookmark(for: a)))
        #expect(!DestinationSettings.sameFolder(bookmarkA, try DestinationSettings.bookmark(for: b)))
        #expect(!DestinationSettings.sameFolder(bookmarkA, nil))
    }
}

@MainActor
struct DestinationSwitchTests {

    private func makeViewModel(anchors: InMemoryAnchorStore, serverURL: String = "http://10.0.0.2:8080") throws -> ExportViewModel {
        let settings = ServerSettings(defaults: isolatedDefaults(), tokens: InMemoryTokenStore())
        try settings.save(serverURL: serverURL, token: "token")
        return ExportViewModel(healthKit: ScriptedHealthKit(), anchors: anchors, destination: RecordingDestination(),
                               settings: settings, destinationSettings: DestinationSettings(defaults: isolatedDefaults()))
    }

    private func anchorsWithProgress() throws -> InMemoryAnchorStore {
        let anchors = InMemoryAnchorStore()
        try anchors.save(HKQueryAnchor(fromValue: 1), for: heartRateID)
        return anchors
    }

    @Test func switchingToAFolderResetsAnchors() throws {
        let anchors = try anchorsWithProgress()
        let viewModel = try makeViewModel(anchors: anchors)
        let bookmark = try DestinationSettings.bookmark(for: try makeTempDirectory())

        let changed = try viewModel.saveSettings(kind: .folder, folderBookmark: bookmark,
                                                 serverURL: "http://10.0.0.2:8080", token: nil)

        #expect(changed)
        #expect(anchors.anchors.isEmpty)
        #expect(viewModel.destinationSettings.kind == .folder)
        #expect(viewModel.statusMessage == "Destination changed. Next sync will send your full history.")
    }

    // The anchors now track the server, so returning to the saved folder
    // must reset them even though the folder itself didn't change.
    @Test func switchingBackToTheSavedFolderResetsAnchors() throws {
        let viewModel = try makeViewModel(anchors: InMemoryAnchorStore())
        try viewModel.saveSettings(kind: .folder, folderBookmark: try DestinationSettings.bookmark(for: try makeTempDirectory()),
                                   serverURL: "http://10.0.0.2:8080", token: nil)
        try viewModel.saveServerSettings(serverURL: "http://10.0.0.2:8080", token: nil)
        try viewModel.anchors.save(HKQueryAnchor(fromValue: 1), for: heartRateID)

        let changed = try viewModel.saveSettings(kind: .folder, folderBookmark: nil,
                                                 serverURL: "http://10.0.0.2:8080", token: nil)

        #expect(changed)
        #expect(viewModel.anchors.anchor(for: heartRateID) == nil)
    }

    @Test func folderWithoutAChosenFolderIsRejected() throws {
        let anchors = try anchorsWithProgress()
        let viewModel = try makeViewModel(anchors: anchors)

        #expect(throws: FolderDestinationError.noFolder) {
            try viewModel.saveSettings(kind: .folder, folderBookmark: nil, serverURL: "http://10.0.0.2:8080", token: nil)
        }
        #expect(anchors.anchors.count == 1)
        #expect(viewModel.destinationSettings.kind == .server)
    }

    @Test func repickingTheSameFolderKeepsAnchors() throws {
        let folder = try makeTempDirectory()
        let viewModel = try makeViewModel(anchors: InMemoryAnchorStore())
        try viewModel.saveSettings(kind: .folder, folderBookmark: try DestinationSettings.bookmark(for: folder),
                                   serverURL: "http://10.0.0.2:8080", token: nil)
        try viewModel.anchors.save(HKQueryAnchor(fromValue: 1), for: heartRateID)

        let changed = try viewModel.saveSettings(kind: .folder, folderBookmark: try DestinationSettings.bookmark(for: folder),
                                                 serverURL: "http://10.0.0.2:8080", token: nil)

        #expect(!changed)
        #expect(viewModel.anchors.anchor(for: heartRateID) != nil)
    }

    @Test func editingTheServerWhileExportingToAFolderKeepsAnchors() throws {
        let viewModel = try makeViewModel(anchors: InMemoryAnchorStore())
        try viewModel.saveSettings(kind: .folder, folderBookmark: try DestinationSettings.bookmark(for: try makeTempDirectory()),
                                   serverURL: "http://10.0.0.2:8080", token: nil)
        try viewModel.anchors.save(HKQueryAnchor(fromValue: 1), for: heartRateID)

        let changed = try viewModel.saveSettings(kind: .folder, folderBookmark: nil,
                                                 serverURL: "https://other.example", token: nil)

        #expect(!changed)
        #expect(viewModel.anchors.anchor(for: heartRateID) != nil)
        #expect(viewModel.settings.serverURLString == "https://other.example")
    }

    @Test func setupLinkSwitchesBackToTheServer() throws {
        let viewModel = try makeViewModel(anchors: InMemoryAnchorStore())
        try viewModel.saveSettings(kind: .folder, folderBookmark: try DestinationSettings.bookmark(for: try makeTempDirectory()),
                                   serverURL: "http://10.0.0.2:8080", token: nil)
        try viewModel.anchors.save(HKQueryAnchor(fromValue: 1), for: heartRateID)
        let link = try SetupLink.parse(URL(string: "fuente://setup?server=http%3A%2F%2F10.0.0.2%3A8080&token=t")!)

        // Same address, but the folder holds the progress, so nothing is
        // "replaced" and the switch still resets.
        #expect(viewModel.serverReplaced(by: link) == nil)
        try viewModel.applySetupLink(link)

        #expect(viewModel.destinationSettings.kind == .server)
        #expect(viewModel.anchors.anchor(for: heartRateID) == nil)
    }
}
