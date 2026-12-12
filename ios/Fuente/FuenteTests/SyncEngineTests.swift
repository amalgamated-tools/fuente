//
//  SyncEngineTests.swift
//  FuenteTests
//
//  Drives SyncEngine against a scripted HealthKit fake that hands out real
//  HKQueryAnchor values, so batching, resuming, retries and deletions are
//  exercised without a live HealthKit store.
//

import Foundation
import HealthKit
import SwiftProtobuf
import Testing
@testable import Fuente

// MARK: - Fakes

// A per-type change log. Anchors are offsets into the log, so a query from
// an anchor returns only what was appended after it — like HealthKit.
final class ScriptedHealthKit: HealthKitServiceProtocol {
    // Runs inside each query, on the calling task.
    var duringFetch: () -> Void = {}
    enum Change {
        case add(HKSample)
        case delete(UUID)
    }

    var typesToRead: Set<HKSampleType> = []
    var profile: Health_HealthRecord?
    var profileError: Error?
    private(set) var limitsRequested: [Int] = []
    private(set) var log: [String: [Change]] = [:]
    var failingTypes: Set<String> = []
    // The underlying error a failing type's query throws.
    var failure: Error = CocoaError(.featureUnsupported)
    private(set) var queryCount = 0
    // Keeps issued anchors alive and maps each back to its offset.
    private var offsets: [ObjectIdentifier: (anchor: HKQueryAnchor, offset: Int)] = [:]

    func append(_ changes: [Change], to type: HKSampleType) {
        typesToRead.insert(type)
        log[type.identifier, default: []].append(contentsOf: changes)
    }

    var authorizationError: Error?
    var needsRequest = true
    private(set) var authorizationRequests = 0
    private(set) var medicationRequests = 0

    func requestAuthorization() async throws {
        authorizationRequests += 1
        if let authorizationError { throw authorizationError }
    }

    // Runs inside the medication request, so a test can hold the picker
    // open and check what the app shows meanwhile.
    var medicationGate: (@MainActor () async -> Void)?

    func requestMedicationAuthorization() async {
        medicationRequests += 1
        await medicationGate?()
    }

    func needsAuthorizationRequest() async -> Bool { needsRequest }

    func fetchProfile() async throws -> Health_HealthRecord? {
        if let profileError { throw profileError }
        return profile
    }

    func fetchChanges(for sampleType: HKSampleType, anchor: HKQueryAnchor?, limit: Int) async throws -> SampleChanges {
        queryCount += 1
        limitsRequested.append(limit)
        duringFetch()
        if failingTypes.contains(sampleType.identifier) {
            throw HealthKitServiceError.queryFailed(type: sampleType.identifier, underlying: failure)
        }

        let start = anchor.flatMap { offsets[ObjectIdentifier($0)]?.offset } ?? 0
        let all = log[sampleType.identifier] ?? []
        let page = all[start..<min(start + limit, all.count)]

        let newAnchor = HKQueryAnchor(fromValue: start + page.count)
        offsets[ObjectIdentifier(newAnchor)] = (newAnchor, start + page.count)

        var added: [HKSample] = []
        var deleted: [UUID] = []
        for change in page {
            switch change {
            case .add(let sample): added.append(sample)
            case .delete(let uuid): deleted.append(uuid)
            }
        }
        return SampleChanges(added: added, deletedUUIDs: deleted, newAnchor: newAnchor)
    }
}

final class InMemoryAnchorStore: AnchorStore {
    var anchors: [String: HKQueryAnchor] = [:]

    func anchor(for typeIdentifier: String) -> HKQueryAnchor? { anchors[typeIdentifier] }
    var snapshots: [String: Data] = [:]

    func save(_ anchor: HKQueryAnchor, for typeIdentifier: String) throws { anchors[typeIdentifier] = anchor }
    func snapshot(for key: String) -> Data? { snapshots[key] }
    func saveSnapshot(_ data: Data, for key: String) throws { snapshots[key] = data }
    func reset() throws { anchors = [:]; snapshots = [:] }
}

final class RecordingDestination: SyncDestination {
    private(set) var batches: [SyncBatch] = []
    // Batches for HealthKit types, without the profile snapshot.
    var sampleBatches: [SyncBatch] {
        batches.filter { $0.typeIdentifier != HealthRecordDetail.profileType }
    }
    // Thrown from prepare(), before any HealthKit work.
    var prepareError: Error?
    func prepare() throws {
        if let prepareError { throw prepareError }
    }
    // Batches for these types throw instead of being accepted.
    var rejectingTypes: Set<String> = []
    // Runs after a batch is accepted.
    var afterAccept: () -> Void = {}
    // Whether delivery saw a cancellation, recorded after afterAccept runs.
    var deliveriesSawCancellation: [Bool] = []

    // The error thrown for rejected types.
    var rejection: Error = URLError(.cannotConnectToHost)

    // Retries announced for these types before the batch is accepted.
    var retriesBeforeAccept: [String: [RetryNotice]] = [:]
    // Run just before and just after each retry is announced.
    var beforeRetry: () -> Void = {}
    var afterRetry: () -> Void = {}

    func deliver(_ batch: SyncBatch, onRetry: @escaping (RetryNotice) -> Void) async throws {
        for notice in retriesBeforeAccept[batch.typeIdentifier] ?? [] {
            beforeRetry()
            onRetry(notice)
            afterRetry()
        }
        try await deliver(batch)
    }

    func deliver(_ batch: SyncBatch) async throws {
        if rejectingTypes.contains(batch.typeIdentifier) {
            throw rejection
        }
        batches.append(batch)
        afterAccept()
        deliveriesSawCancellation.append(Task.isCancelled)
    }

    var allRecordUUIDs: [String] { batches.flatMap { $0.records.map(\.uuid) } }
    var allDeletedUUIDs: [String] { batches.flatMap(\.deletedUUIDs) }
}

let heartRateType = HKQuantityType(.heartRate)
let stepCountType = HKQuantityType(.stepCount)

func heartRateSample(_ bpm: Double = 70) -> HKQuantitySample {
    let now = Date()
    return HKQuantitySample(
        type: heartRateType,
        quantity: HKQuantity(unit: .count().unitDivided(by: .minute()), doubleValue: bpm),
        start: now, end: now)
}

func stepSample(_ steps: Double = 100) -> HKQuantitySample {
    let now = Date()
    return HKQuantitySample(
        type: stepCountType,
        quantity: HKQuantity(unit: .count(), doubleValue: steps),
        start: now.addingTimeInterval(-60), end: now)
}

// MARK: - Tests

@MainActor
struct SyncEngineTests {

    @Test func initialSyncSendsFullHistoryInBatches() async {
        let hk = ScriptedHealthKit()
        let samples = (0..<5).map { heartRateSample(Double(60 + $0)) }
        hk.append(samples.map { .add($0) }, to: heartRateType)
        let destination = RecordingDestination()
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination, batchSize: 2)

        let summary = await engine.sync(types: [heartRateType])

        #expect(destination.sampleBatches.map(\.records.count) == [2, 2, 1])
        #expect(destination.allRecordUUIDs == samples.map(\.uuid.uuidString))
        #expect(summary == SyncSummary(recordsSent: 5))
    }

    @Test func secondSyncWithNoChangesSendsNothing() async {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample()), .add(heartRateSample())], to: heartRateType)
        let anchors = InMemoryAnchorStore()
        let destination = RecordingDestination()
        let engine = SyncEngine(healthKit: hk, anchors: anchors, destination: destination, batchSize: 10)

        _ = await engine.sync(types: [heartRateType])
        let batchesAfterFirst = destination.batches.count
        let summary = await engine.sync(types: [heartRateType])

        #expect(destination.batches.count == batchesAfterFirst)
        #expect(summary == SyncSummary())
    }

    @Test func laterSyncSendsOnlyNewSamplesAndDeletions() async throws {
        let hk = ScriptedHealthKit()
        let old = heartRateSample(60)
        hk.append([.add(old), .add(heartRateSample(61))], to: heartRateType)
        let destination = RecordingDestination()
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination, batchSize: 10)
        _ = await engine.sync(types: [heartRateType])

        let fresh = heartRateSample(90)
        hk.append([.add(fresh), .delete(old.uuid)], to: heartRateType)
        let summary = await engine.sync(types: [heartRateType])

        let last = try #require(destination.batches.last)
        #expect(last.records.map(\.uuid) == [fresh.uuid.uuidString])
        #expect(last.deletedUUIDs == [old.uuid.uuidString])
        #expect(summary == SyncSummary(recordsSent: 1, deletionsSent: 1))
    }

    // When the history is an exact multiple of the batch size, the engine
    // needs one extra (empty) query to learn it's done, and must not deliver
    // an empty batch.
    @Test func exactMultipleOfBatchSizeStopsWithoutEmptyBatch() async {
        let hk = ScriptedHealthKit()
        hk.append((0..<4).map { _ in .add(heartRateSample()) }, to: heartRateType)
        let destination = RecordingDestination()
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination, batchSize: 2)

        let summary = await engine.sync(types: [heartRateType])

        #expect(destination.sampleBatches.map(\.records.count) == [2, 2])
        #expect(hk.queryCount == 3)
        #expect(summary.recordsSent == 4)
    }

    // A rejected delivery must not advance the anchor, so the same changes
    // are retried next time — while other types still sync.
    @Test func failedDeliveryIsRetriedOnNextSync() async {
        let hk = ScriptedHealthKit()
        let hr = heartRateSample()
        let steps = stepSample()
        hk.append([.add(hr)], to: heartRateType)
        hk.append([.add(steps)], to: stepCountType)
        let destination = RecordingDestination()
        destination.rejectingTypes = [heartRateType.identifier]
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination, batchSize: 10)

        let first = await engine.sync(types: [heartRateType, stepCountType])

        #expect(first.failedTypes == [heartRateType.identifier])
        #expect(destination.allRecordUUIDs == [steps.uuid.uuidString])

        destination.rejectingTypes = []
        let second = await engine.sync(types: [heartRateType, stepCountType])

        #expect(second == SyncSummary(recordsSent: 1))
        #expect(destination.allRecordUUIDs == [steps.uuid.uuidString, hr.uuid.uuidString])
    }

    @Test func healthKitQueryFailureIsReportedPerType() async {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample())], to: heartRateType)
        hk.append([.add(stepSample())], to: stepCountType)
        hk.failingTypes = [stepCountType.identifier]
        let destination = RecordingDestination()
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination, batchSize: 10)

        let summary = await engine.sync(types: [heartRateType, stepCountType])

        #expect(summary.recordsSent == 1)
        #expect(summary.failedTypes == [stepCountType.identifier])
    }

    // Health data is unreadable while the device is locked. The sync must
    // stop rather than fail every remaining type, and resume next time.
    @Test func lockErrorPausesSyncAndNextSyncResumes() async {
        let hk = ScriptedHealthKit()
        let hr = heartRateSample()
        let steps = stepSample()
        hk.append([.add(hr)], to: heartRateType)
        hk.append([.add(steps)], to: stepCountType)
        hk.failingTypes = [heartRateType.identifier]
        hk.failure = HKError(.errorDatabaseInaccessible)
        let destination = RecordingDestination()
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination, batchSize: 10)

        let first = await engine.sync(types: [heartRateType, stepCountType])

        #expect(first == SyncSummary(pausedForLock: true))
        #expect(destination.batches.isEmpty)

        hk.failingTypes = []
        let second = await engine.sync(types: [heartRateType, stepCountType])

        #expect(second == SyncSummary(recordsSent: 2))
        #expect(destination.allRecordUUIDs == [hr.uuid.uuidString, steps.uuid.uuidString])
    }

    // A destination can fail for lock-related reasons too (for example,
    // protected files). The engine then asks whether the device is locked.
    @Test func failureWhileDeviceLockedPausesSync() async {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample())], to: heartRateType)
        hk.append([.add(stepSample())], to: stepCountType)
        let destination = RecordingDestination()
        destination.rejectingTypes = [heartRateType.identifier]
        let engine = SyncEngine(
            healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination,
            batchSize: 10, isDeviceLocked: { true }
        )

        let summary = await engine.sync(types: [heartRateType, stepCountType])

        #expect(summary == SyncSummary(pausedForLock: true))
        #expect(destination.batches.isEmpty)
    }

    // When the server stays down after retries, the sync stops instead of
    // failing every remaining type, and the next sync resumes there.
    @Test func unavailableDestinationPausesSyncAndNextSyncResumes() async {
        let hk = ScriptedHealthKit()
        let hr = heartRateSample()
        let steps = stepSample()
        hk.append([.add(hr)], to: heartRateType)
        hk.append([.add(steps)], to: stepCountType)
        let destination = RecordingDestination()
        destination.rejectingTypes = [heartRateType.identifier]
        let down = DestinationUnavailableError(underlying: ExportClientError.serverRejected(statusCode: 503))
        destination.rejection = down
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination, batchSize: 10)

        let first = await engine.sync(types: [heartRateType, stepCountType])

        #expect(first == SyncSummary(failureReasons: [down.localizedDescription], pausedForUnavailable: true))
        #expect(destination.batches.isEmpty)

        destination.rejectingTypes = []
        let second = await engine.sync(types: [heartRateType, stepCountType])

        #expect(second == SyncSummary(recordsSent: 2))
        #expect(destination.allRecordUUIDs == [hr.uuid.uuidString, steps.uuid.uuidString])
    }

    // Progress shows the retry while it waits, and clears it once the batch
    // goes through. Each batch that needed a resend counts as one outage.
    @Test func retriesShowInProgressAndCountAsRecoveredOutages() async {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample()), .add(heartRateSample(70))], to: heartRateType)
        hk.append([.add(stepSample())], to: stepCountType)
        let destination = RecordingDestination()
        let notice = RetryNotice(attempt: 1, maxAttempts: 5, delay: .seconds(2))
        destination.retriesBeforeAccept = [
            heartRateType.identifier: [notice, RetryNotice(attempt: 2, maxAttempts: 5, delay: .seconds(4))],
            stepCountType.identifier: [notice],
        ]
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination, batchSize: 1)
        var updates: [SyncProgress] = []

        let summary = await engine.sync(types: [heartRateType, stepCountType]) { updates.append($0) }

        // Two heart rate batches and one step batch each needed a resend.
        #expect(summary.recoveredOutages == 3)
        #expect(summary.recordsSent == 3)
        #expect(updates.contains { $0.retry == notice })
        #expect(updates.last?.retry == nil)
        // Each delivered batch clears the retry it waited on.
        for (index, update) in updates.enumerated() where update.retry != nil {
            #expect(updates[(index + 1)...].contains { $0.retry == nil })
        }
    }

    // A profile retry names the profile and is cleared once it goes through.
    @Test func profileRetryNamesProfileAndClearsAfterward() async {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample())], to: heartRateType)
        hk.profile = profileRecord(bloodType: 1)
        let destination = RecordingDestination()
        let notice = RetryNotice(attempt: 1, maxAttempts: 5, delay: .seconds(2))
        destination.retriesBeforeAccept = [HealthRecordDetail.profileType: [notice]]
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination)
        var updates: [SyncProgress] = []

        let summary = await engine.sync(types: [heartRateType]) { updates.append($0) }

        #expect(summary.recoveredOutages == 1)
        let retrying = updates.first { $0.retry != nil }
        #expect(retrying?.currentType == HealthRecordDetail.profileType)
        #expect(updates.last?.retry == nil)
    }

    @Test func syncWithoutRetriesHasNoRecoveredOutages() async {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample())], to: heartRateType)
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: RecordingDestination())

        let summary = await engine.sync(types: [heartRateType])

        #expect(summary.recoveredOutages == 0)
    }

    // The same cause across many types is reported once, without type names.
    @Test func sharedFailureReasonIsReportedOnce() async {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample())], to: heartRateType)
        hk.append([.add(stepSample())], to: stepCountType)
        hk.failingTypes = [heartRateType.identifier, stepCountType.identifier]
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: RecordingDestination(), batchSize: 10)

        let summary = await engine.sync(types: [heartRateType, stepCountType])

        #expect(summary.failedTypes == [heartRateType.identifier, stepCountType.identifier])
        #expect(summary.failureReasons == [CocoaError(.featureUnsupported).localizedDescription])
    }

    @Test func cancelledSyncStopsAndReportsCancellation() async {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample())], to: heartRateType)
        let destination = RecordingDestination()
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination, batchSize: 10)

        let task = Task { @MainActor in
            await engine.sync(types: [heartRateType])
        }
        task.cancel()
        let summary = await task.value

        #expect(summary.cancelled)
        #expect(destination.batches.isEmpty)
    }

    // Cancel can land while an upload is in flight and the upload can still
    // succeed. The cancelled sync must not save its anchor, or it would undo
    // a "Re-export Everything" reset made after cancelling.
    @Test func cancellationDuringDeliveryDoesNotSaveAnchor() async {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample())], to: heartRateType)
        let anchors = InMemoryAnchorStore()
        let destination = RecordingDestination()
        let engine = SyncEngine(healthKit: hk, anchors: anchors, destination: destination, batchSize: 10)
        var syncTask: Task<SyncSummary, Never>?
        destination.afterAccept = { syncTask?.cancel() }

        syncTask = Task { @MainActor in
            await engine.sync(types: [heartRateType])
        }
        let summary = await syncTask!.value

        #expect(summary.cancelled)
        #expect(destination.batches.count == 1)
        // The in-flight upload itself was not cancelled.
        #expect(destination.deliveriesSawCancellation == [false])
        #expect(anchors.anchors[heartRateType.identifier] == nil)
    }

    // Cancel during a type's first, empty query must still be reported,
    // even though that path returns without saving an anchor.
    @Test func cancellationDuringEmptyFirstQueryIsReported() async {
        let hk = ScriptedHealthKit()
        hk.duringFetch = { withUnsafeCurrentTask { $0?.cancel() } }
        let anchors = InMemoryAnchorStore()
        let engine = SyncEngine(
            healthKit: hk, anchors: anchors,
            destination: RecordingDestination(), batchSize: 10
        )
        let summary = await Task { @MainActor in
            await engine.sync(types: [heartRateType])
        }.value

        #expect(hk.queryCount == 1)
        #expect(summary.cancelled)
        #expect(anchors.anchors.isEmpty)
    }

    // HealthKit answers read-denied types with empty results, so a first
    // empty query must not start tracking the type.
    @Test func emptyFirstQueryDoesNotSaveAnchor() async {
        let hk = ScriptedHealthKit()
        hk.typesToRead = [heartRateType]
        let anchors = InMemoryAnchorStore()
        let destination = RecordingDestination()
        let engine = SyncEngine(healthKit: hk, anchors: anchors, destination: destination, batchSize: 10)

        _ = await engine.sync(types: [heartRateType])
        #expect(anchors.anchors[heartRateType.identifier] == nil)

        let sample = heartRateSample()
        hk.append([.add(sample)], to: heartRateType)
        _ = await engine.sync(types: [heartRateType])

        #expect(destination.allRecordUUIDs == [sample.uuid.uuidString])
        #expect(anchors.anchors[heartRateType.identifier] != nil)
    }

    @Test func progressReportsEveryTypeCompleting() async {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample())], to: heartRateType)
        hk.append([.add(stepSample())], to: stepCountType)
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: RecordingDestination(), batchSize: 10)
        var updates: [SyncProgress] = []

        _ = await engine.sync(types: [heartRateType, stepCountType]) { updates.append($0) }

        #expect(updates.last?.completedTypes == 2)
        #expect(updates.last?.totalTypes == 2)
        #expect(updates.last?.recordsSent == 2)
    }
}

@MainActor
struct FileAnchorStoreTests {

    private func temporaryFileURL() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: "FuenteTests-\(UUID().uuidString)", directoryHint: .isDirectory)
            .appending(path: "anchors.json")
    }

    @Test func savedAnchorSurvivesReload() throws {
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        try FileAnchorStore(fileURL: url).save(HKQueryAnchor(fromValue: 42), for: "type.a")
        let reloaded = FileAnchorStore(fileURL: url)

        #expect(reloaded.anchor(for: "type.a") != nil)
        #expect(reloaded.anchor(for: "type.b") == nil)
    }

    @Test func resetForgetsEveryAnchor() throws {
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = FileAnchorStore(fileURL: url)
        try store.save(HKQueryAnchor(fromValue: 1), for: "type.a")

        try store.reset()

        #expect(store.anchor(for: "type.a") == nil)
        #expect(FileAnchorStore(fileURL: url).anchor(for: "type.a") == nil)
    }

    @Test func missingOrCorruptFileStartsEmpty() throws {
        let url = temporaryFileURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(FileAnchorStore(fileURL: url).anchor(for: "type.a") == nil)

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)

        #expect(FileAnchorStore(fileURL: url).anchor(for: "type.a") == nil)
    }
}

@MainActor
struct ServerDestinationTests {

    final class CapturingClient: ExportClientProtocol {
        var payloads: [Data] = []
        var reply = #"{"inserted":1,"skipped":0,"deleted":0}"#
        func upload(_ payload: Data) async throws -> String {
            payloads.append(payload)
            return reply
        }
    }

    // Older servers reply with plain text and ignore deleted_uuids.
    @Test func rejectsDeletionsWhenServerDoesNotAcknowledgeThem() async throws {
        let client = CapturingClient()
        client.reply = "Payload ingested successfully"
        let destination = ServerDestination(client: client, userID: "tester")

        await #expect(throws: ServerDestinationError.deletionsNotAcknowledged) {
            try await destination.deliver(SyncBatch(
                typeIdentifier: heartRateType.identifier, records: [], deletedUUIDs: ["gone-1"]
            ))
        }
        // Batches without deletions don't need the acknowledgement.
        try await destination.deliver(SyncBatch(
            typeIdentifier: heartRateType.identifier, records: [Health_HealthRecord()], deletedUUIDs: []
        ))
        #expect(client.payloads.count == 2)
    }

    // Servers from before record detail existed drop it silently.
    @Test func rejectsDetailWhenServerDoesNotAcknowledgeIt() async throws {
        let client = CapturingClient()
        let destination = ServerDestination(client: client, userID: "tester")
        let batch = SyncBatch(typeIdentifier: HealthRecordDetail.profileType, records: [profileRecord(bloodType: 1)], deletedUUIDs: [])

        await #expect(throws: ServerDestinationError.detailNotAcknowledged) {
            try await destination.deliver(batch)
        }
        client.reply = #"{"inserted":1,"skipped":0,"deleted":0,"detail_version":1}"#
        try await destination.deliver(batch)
        // Records without detail don't need the acknowledgement.
        client.reply = #"{"inserted":1,"skipped":0,"deleted":0}"#
        try await destination.deliver(SyncBatch(
            typeIdentifier: heartRateType.identifier, records: [Health_HealthRecord()], deletedUUIDs: []
        ))
        #expect(client.payloads.count == 3)
    }

    // A server from #127 knows detail version 1 but not routes or doses, so
    // it would store them with their detail dropped.
    @Test func routesAndDosesNeedDetailVersionTwo() async throws {
        let client = CapturingClient()
        let destination = ServerDestination(client: client, userID: "tester")
        var route = Health_HealthRecord()
        route.detail.workoutRoute.workoutUuid = "w1"
        var dose = Health_HealthRecord()
        dose.detail.medicationDose.logStatus = "taken"

        for record in [route, dose] {
            let batch = SyncBatch(typeIdentifier: "t", records: [record], deletedUUIDs: [])
            client.reply = #"{"inserted":1,"skipped":0,"deleted":0,"detail_version":1}"#
            await #expect(throws: ServerDestinationError.detailNotAcknowledged) {
                try await destination.deliver(batch)
            }
            client.reply = #"{"inserted":1,"skipped":0,"deleted":0,"detail_version":2}"#
            try await destination.deliver(batch)
        }
    }

    // A batch of long routes can pass the server's body limit, which would
    // fail with 413 on every sync. It goes up in parts that each fit.
    @Test func splitsAnOversizedBatchIntoUploadsThatFit() async throws {
        let client = CapturingClient()
        var destination = ServerDestination(client: client, userID: "tester")
        destination.maxUploadBytes = 3_000
        let records = (0..<10).map { i -> Health_HealthRecord in
            var record = Health_HealthRecord()
            record.uuid = "route-\(i)"
            record.detail.workoutRoute.points = (0..<20).map { _ in
                var point = Health_RoutePoint()
                point.latitude = 51.5
                point.longitude = -0.12
                point.altitudeM = 12
                return point
            }
            return record
        }
        client.reply = #"{"inserted":1,"skipped":0,"deleted":0,"detail_version":2}"#

        try await destination.deliver(SyncBatch(typeIdentifier: "t", records: records, deletedUUIDs: ["gone-1"]))

        let payloads = try client.payloads.map { try Health_HealthExportPayload(serializedBytes: $0) }
        #expect(payloads.count > 1)
        #expect(client.payloads.allSatisfy { $0.count <= 3_000 })
        #expect(payloads.flatMap(\.records).map(\.uuid) == records.map(\.uuid))
        // Deletions go up once, with the last part. The server inserts before
        // it deletes, so a later part carrying a deleted record would undo it.
        #expect(payloads.flatMap(\.deletedUuids) == ["gone-1"])
        #expect(payloads.last?.deletedUuids == ["gone-1"])
    }

    // Fails the first `failures` uploads with `error`, then accepts.
    final class FlakyClient: ExportClientProtocol {
        var failures: Int
        let error: Error
        var attempts = 0
        init(failures: Int, error: Error) {
            self.failures = failures
            self.error = error
        }
        func upload(_ payload: Data) async throws -> String {
            attempts += 1
            if attempts <= failures { throw error }
            return #"{"inserted":1,"skipped":0,"deleted":0}"#
        }
    }

    final class SleepRecorder: @unchecked Sendable {
        var delays: [Duration] = []
    }

    private func flakyDestination(_ client: FlakyClient, sleeps: SleepRecorder) -> ServerDestination {
        var destination = ServerDestination(client: client, userID: "tester")
        destination.retryDelays = [.seconds(1), .seconds(2), .seconds(3)]
        destination.sleep = { sleeps.delays.append($0) }
        return destination
    }

    private var oneRecordBatch: SyncBatch {
        var record = Health_HealthRecord()
        record.uuid = "r-1"
        return SyncBatch(typeIdentifier: heartRateType.identifier, records: [record], deletedUUIDs: [])
    }

    @Test(arguments: [
        ExportClientError.serverRejected(statusCode: 500) as Error,
        ExportClientError.serverRejected(statusCode: 502),
        ExportClientError.serverRejected(statusCode: 503),
        ExportClientError.serverRejected(statusCode: 504),
        URLError(.timedOut),
        URLError(.networkConnectionLost),
        URLError(.cannotConnectToHost),
    ])
    func retriesTransientFailuresThenSucceeds(error: Error) async throws {
        let client = FlakyClient(failures: 2, error: error)
        let sleeps = SleepRecorder()

        try await flakyDestination(client, sleeps: sleeps).deliver(oneRecordBatch)

        #expect(client.attempts == 3)
        #expect(sleeps.delays == [.seconds(1), .seconds(2)])
    }

    @Test func announcesEachRetryBeforeWaiting() async throws {
        let client = FlakyClient(failures: 2, error: ExportClientError.serverRejected(statusCode: 503))
        let sleeps = SleepRecorder()
        var notices: [RetryNotice] = []

        try await flakyDestination(client, sleeps: sleeps).deliver(oneRecordBatch) { notices.append($0) }

        #expect(notices == [
            RetryNotice(attempt: 1, maxAttempts: 3, delay: .seconds(1)),
            RetryNotice(attempt: 2, maxAttempts: 3, delay: .seconds(2)),
        ])
    }

    @Test func givesUpAfterRetriesAsUnavailable() async {
        let client = FlakyClient(failures: .max, error: ExportClientError.serverRejected(statusCode: 503))
        let sleeps = SleepRecorder()

        await #expect(throws: DestinationUnavailableError.self) {
            try await flakyDestination(client, sleeps: sleeps).deliver(oneRecordBatch)
        }
        #expect(client.attempts == 4)
        #expect(sleeps.delays == [.seconds(1), .seconds(2), .seconds(3)])
    }

    @Test(arguments: [
        ExportClientError.unauthorized as Error,
        ExportClientError.serverRejected(statusCode: 400),
        ExportClientError.serverRejected(statusCode: 413),
        ExportClientError.redirected(to: "https://example.com"),
        URLError(.badURL),
    ])
    func doesNotRetryPermanentFailures(error: Error) async {
        let client = FlakyClient(failures: .max, error: error)
        let sleeps = SleepRecorder()

        await #expect(throws: (any Error).self) {
            try await flakyDestination(client, sleeps: sleeps).deliver(oneRecordBatch)
        }
        #expect(client.attempts == 1)
        #expect(sleeps.delays.isEmpty)
    }

    @Test func deliversRecordsAndDeletionsAsOnePayload() async throws {
        let client = CapturingClient()
        let destination = ServerDestination(client: client, userID: "tester")
        var record = Health_HealthRecord()
        record.uuid = "added-1"

        try await destination.deliver(SyncBatch(
            typeIdentifier: heartRateType.identifier,
            records: [record],
            deletedUUIDs: ["gone-1", "gone-2"]
        ))

        let data = try #require(client.payloads.first)
        let payload = try Health_HealthExportPayload(serializedBytes: data)
        #expect(payload.userID == "tester")
        #expect(payload.records.map(\.uuid) == ["added-1"])
        #expect(payload.deletedUuids == ["gone-1", "gone-2"])
    }
}

// MARK: - Profile and detail kinds

func profileRecord(bloodType: Int) -> Health_HealthRecord {
    HealthRecordDetail.profileRecord(.init(bloodType: bloodType), now: Date())!
}

@MainActor
struct SyncEngineProfileTests {

    @Test func profileIsSentOnceThenOnlyWhenItChanges() async {
        let hk = ScriptedHealthKit()
        hk.profile = profileRecord(bloodType: 1)
        let anchors = InMemoryAnchorStore()
        let destination = RecordingDestination()
        let engine = SyncEngine(healthKit: hk, anchors: anchors, destination: destination)

        let first = await engine.sync(types: [])
        let second = await engine.sync(types: [])
        hk.profile = profileRecord(bloodType: 8)
        let third = await engine.sync(types: [])

        #expect(first.recordsSent == 1)
        #expect(second.recordsSent == 0)
        #expect(third.recordsSent == 1)
        #expect(destination.batches.map(\.typeIdentifier) == [HealthRecordDetail.profileType, HealthRecordDetail.profileType])
        #expect(destination.batches.last?.records.first?.detail.profile.bloodType == "oNegative")
    }

    @Test func resetResendsTheProfile() async throws {
        let hk = ScriptedHealthKit()
        hk.profile = profileRecord(bloodType: 1)
        let anchors = InMemoryAnchorStore()
        let destination = RecordingDestination()
        let engine = SyncEngine(healthKit: hk, anchors: anchors, destination: destination)

        _ = await engine.sync(types: [])
        try anchors.reset()
        _ = await engine.sync(types: [])

        #expect(destination.batches.count == 2)
    }

    @Test func failedProfileDeliveryIsRetriedNextSync() async {
        let hk = ScriptedHealthKit()
        hk.profile = profileRecord(bloodType: 1)
        let destination = RecordingDestination()
        destination.rejectingTypes = [HealthRecordDetail.profileType]
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination)

        let failed = await engine.sync(types: [])
        destination.rejectingTypes = []
        let retried = await engine.sync(types: [])

        #expect(failed.failedTypes == [HealthRecordDetail.profileType])
        #expect(retried.recordsSent == 1)
    }

    // With nothing saved, a missing profile sends one idempotent deletion,
    // in case the destination holds a profile from before a reset.
    @Test func noProfileSendsOneDeletion() async {
        let destination = RecordingDestination()
        let engine = SyncEngine(healthKit: ScriptedHealthKit(), anchors: InMemoryAnchorStore(), destination: destination)

        let first = await engine.sync(types: [])
        let second = await engine.sync(types: [])

        // Not counted: there may have been nothing to delete.
        #expect(first == SyncSummary())
        #expect(second == SyncSummary())
        #expect(destination.batches.count == 1)
        #expect(destination.batches.first?.deletedUUIDs == [HealthRecordDetail.profileUUID])
    }

    // A reset clears the saved snapshot. If the profile was emptied in the
    // meantime, the copy at the destination is still deleted.
    @Test func emptiedProfileIsDeletedAfterReset() async throws {
        let hk = ScriptedHealthKit()
        hk.profile = profileRecord(bloodType: 1)
        let anchors = InMemoryAnchorStore()
        let destination = RecordingDestination()
        let engine = SyncEngine(healthKit: hk, anchors: anchors, destination: destination)
        _ = await engine.sync(types: [])

        try anchors.reset()
        hk.profile = nil
        _ = await engine.sync(types: [])

        #expect(destination.batches.last?.deletedUUIDs == [HealthRecordDetail.profileUUID])
    }

    // HealthKit's lock error pauses the sync even when the lock check
    // hasn't caught up yet.
    @Test func profileLockErrorPausesWithoutLockSignal() async {
        let hk = ScriptedHealthKit()
        hk.profileError = NSError(domain: HKErrorDomain, code: HKError.Code.errorDatabaseInaccessible.rawValue)
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: RecordingDestination(), isDeviceLocked: { false })

        let summary = await engine.sync(types: [])

        #expect(summary.pausedForLock)
        #expect(summary.failedTypes.isEmpty)
    }

    // Removing every value deletes the exported profile, once.
    @Test func emptiedProfileIsDeletedOnce() async {
        let hk = ScriptedHealthKit()
        hk.profile = profileRecord(bloodType: 1)
        let destination = RecordingDestination()
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination)

        _ = await engine.sync(types: [])
        hk.profile = nil
        let emptied = await engine.sync(types: [])
        let after = await engine.sync(types: [])
        hk.profile = profileRecord(bloodType: 8)
        let refilled = await engine.sync(types: [])

        #expect(emptied.deletionsSent == 1)
        #expect(after == SyncSummary())
        #expect(refilled.recordsSent == 1)
        #expect(destination.batches.count == 3)
        #expect(destination.batches[1].records.isEmpty)
        #expect(destination.batches[1].deletedUUIDs == [HealthRecordDetail.profileUUID])
    }

    // A lock while reading the profile pauses the sync and keeps the
    // saved snapshot, so a partial profile never replaces it.
    @Test func profileReadErrorKeepsTheSavedSnapshot() async {
        let hk = ScriptedHealthKit()
        hk.profile = profileRecord(bloodType: 1)
        let anchors = InMemoryAnchorStore()
        let destination = RecordingDestination()
        let engine = SyncEngine(healthKit: hk, anchors: anchors, destination: destination)
        _ = await engine.sync(types: [])
        let saved = anchors.snapshot(for: HealthRecordDetail.profileType)

        hk.profileError = NSError(domain: HKErrorDomain, code: HKError.Code.errorDatabaseInaccessible.rawValue)
        let locked = SyncEngine(healthKit: hk, anchors: anchors, destination: destination, isDeviceLocked: { true })
        let summary = await locked.sync(types: [])

        #expect(summary.pausedForLock)
        #expect(summary.failedTypes.isEmpty)
        #expect(destination.batches.count == 1)
        #expect(anchors.snapshot(for: HealthRecordDetail.profileType) == saved)
    }

    @Test func missingCharacteristicsAreSkippedButOtherErrorsThrow() throws {
        func hkError(_ code: HKError.Code) -> NSError { NSError(domain: HKErrorDomain, code: code.rawValue) }
        #expect(try HealthKitService.characteristic { () -> Int in throw hkError(.errorAuthorizationDenied) } == nil)
        #expect(try HealthKitService.characteristic { () -> Int in throw hkError(.errorAuthorizationNotDetermined) } == nil)
        #expect(try HealthKitService.characteristic { () -> Int in throw hkError(.errorNoData) } == nil)
        #expect(try HealthKitService.characteristic { () -> Int in throw NSError(domain: "Foundation._GenericObjCError", code: 0) } == nil)
        #expect(try HealthKitService.characteristic { 7 } == 7)
        #expect(throws: NSError.self) {
            try HealthKitService.characteristic { () -> Int in throw hkError(.errorDatabaseInaccessible) }
        }
    }

    @Test func electrocardiogramsUseSmallBatches() async {
        let hk = ScriptedHealthKit()
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: RecordingDestination())

        _ = await engine.sync(types: [HKObjectType.electrocardiogramType(), heartRateType])

        #expect(hk.limitsRequested == [SyncEngine.electrocardiogramBatchSize, SyncEngine.defaultBatchSize])
    }

    @Test func workoutRoutesUseSmallBatches() async {
        let hk = ScriptedHealthKit()
        let engine = SyncEngine(healthKit: hk, anchors: InMemoryAnchorStore(), destination: RecordingDestination())

        _ = await engine.sync(types: [HKSeriesType.workoutRoute(), heartRateType])

        #expect(hk.limitsRequested == [SyncEngine.workoutRouteBatchSize, SyncEngine.defaultBatchSize])
    }
}

// MARK: - Adaptive batch size

struct BatchSizerTests {
    @Test func growsAfterFastFullBatchesUpToTheMaximum() {
        var sizer = BatchSizer(start: 2_000)
        sizer.record(elapsed: .milliseconds(500), retried: false, full: true)
        #expect(sizer.size == 3_000)
        for _ in 0..<20 { sizer.record(elapsed: .milliseconds(500), retried: false, full: true) }
        #expect(sizer.size == BatchSizer.maximum)
    }

    @Test func halvesAfterSlowOrRetriedBatchesDownToTheMinimum() {
        var sizer = BatchSizer(start: 8_000)
        sizer.record(elapsed: .seconds(5), retried: false, full: true)
        #expect(sizer.size == 4_000)
        sizer.record(elapsed: .milliseconds(100), retried: true, full: true)
        #expect(sizer.size == 2_000)
        for _ in 0..<10 { sizer.record(elapsed: .seconds(9), retried: false, full: true) }
        #expect(sizer.size == BatchSizer.minimum)
    }

    @Test func keepsSizeForMiddlingOrShortBatches() {
        var sizer = BatchSizer(start: 2_000)
        sizer.record(elapsed: .seconds(3), retried: false, full: true)
        #expect(sizer.size == 2_000)
        // A short, fast batch ends its type; it doesn't grow the size.
        sizer.record(elapsed: .milliseconds(100), retried: false, full: false)
        #expect(sizer.size == 2_000)
        // A short batch that was slow still shrinks it.
        sizer.record(elapsed: .seconds(6), retried: false, full: false)
        #expect(sizer.size == 1_000)
    }

    @Test func aStartOutsideTheBoundsWidensThem() {
        var small = BatchSizer(start: 2)
        small.record(elapsed: .seconds(9), retried: false, full: true)
        #expect(small.size == 2)
        var large = BatchSizer(start: 20_000)
        large.record(elapsed: .milliseconds(1), retried: false, full: true)
        #expect(large.size == 20_000)
    }
}

@MainActor
struct AdaptiveBatchSizeTests {
    // A manual clock: each delivery takes whatever `durations` says next.
    final class TimedDestination: SyncDestination {
        var adaptsBatchSize = true
        var durations: [Duration] = []
        var retriedBatches: Set<Int> = []
        private(set) var batches: [SyncBatch] = []
        var time = ContinuousClock.now

        func deliver(_ batch: SyncBatch) async throws {
            try await deliver(batch, onRetry: { _ in })
        }

        func deliver(_ batch: SyncBatch, onRetry: @escaping (RetryNotice) -> Void) async throws {
            let index = batches.count
            if retriedBatches.contains(index) {
                onRetry(RetryNotice(attempt: 1, maxAttempts: 5, delay: .seconds(2)))
            }
            time = time.advanced(by: index < durations.count ? durations[index] : .milliseconds(100))
            batches.append(batch)
        }
    }

    func engine(_ hk: ScriptedHealthKit, _ destination: TimedDestination) -> SyncEngine {
        SyncEngine(
            healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination,
            batchSize: 2_000, now: { destination.time }
        )
    }

    @Test func fastDeliveriesGrowTheNextBatches() async {
        let hk = ScriptedHealthKit()
        hk.append((0..<9_000).map { _ in .add(heartRateSample()) }, to: heartRateType)
        let destination = TimedDestination()

        let summary = await engine(hk, destination).sync(types: [heartRateType])

        #expect(hk.limitsRequested == [2_000, 3_000, 4_000, 5_000])
        #expect(destination.batches.filter { $0.typeIdentifier == heartRateType.identifier }.map(\.records.count) == [2_000, 3_000, 4_000])
        #expect(summary.recordsSent == 9_000)
    }

    @Test func slowAndRetriedDeliveriesShrinkTheNextBatches() async {
        let hk = ScriptedHealthKit()
        hk.append((0..<4_000).map { _ in .add(heartRateSample()) }, to: heartRateType)
        let destination = TimedDestination()
        destination.durations = [.seconds(6)]
        destination.retriedBatches = [1]

        _ = await engine(hk, destination).sync(types: [heartRateType])

        #expect(Array(hk.limitsRequested.prefix(3)) == [2_000, 1_000, 500])
    }

    @Test func theSizeCarriesOverToTheNextType() async {
        let hk = ScriptedHealthKit()
        hk.append((0..<2_000).map { _ in .add(heartRateSample()) }, to: heartRateType)
        hk.append([.add(stepSample())], to: stepCountType)
        let destination = TimedDestination()

        _ = await engine(hk, destination).sync(types: [heartRateType, stepCountType])

        // 2,000 then the empty end-of-type query at 3,000, then steps at 3,000.
        #expect(hk.limitsRequested == [2_000, 3_000, 3_000])
    }

    @Test func destinationsThatDontAdaptKeepTheDefaultSize() async {
        let hk = ScriptedHealthKit()
        hk.append((0..<5_000).map { _ in .add(heartRateSample()) }, to: heartRateType)
        let destination = TimedDestination()
        destination.adaptsBatchSize = false

        _ = await engine(hk, destination).sync(types: [heartRateType])

        #expect(hk.limitsRequested == [2_000, 2_000, 2_000])
    }

    // A full batch of slow ECG or route deliveries would halve the size if it
    // fed the sizer. Deletions stand in for samples, which tests can't build
    // for these types; they're delivered the same way.
    @Test(arguments: [
        HKObjectType.electrocardiogramType() as HKSampleType,
        HKSeriesType.workoutRoute() as HKSampleType,
    ])
    func fixedSizeTypesDontMoveTheSizer(fixedType: HKSampleType) async {
        let hk = ScriptedHealthKit()
        hk.typesToRead.insert(fixedType)
        let fixedSize = SyncEngine.batchSize(for: fixedType, default: .max)
        hk.append((0..<fixedSize).map { _ in .delete(UUID()) }, to: fixedType)
        hk.append((0..<2_000).map { _ in .add(heartRateSample()) }, to: heartRateType)
        let destination = TimedDestination()
        destination.durations = [.seconds(6)]

        _ = await engine(hk, destination).sync(types: [fixedType, heartRateType])

        #expect(destination.batches.first?.deletedUUIDs.count == fixedSize)
        #expect(hk.limitsRequested == [fixedSize, fixedSize, 2_000, 3_000])
    }

    @Test func onlyTheServerAdaptsByDefault() {
        #expect(ServerDestination(client: ServerDestinationTests.CapturingClient()).adaptsBatchSize)
        #expect(!RecordingDestination().adaptsBatchSize)
    }
}
