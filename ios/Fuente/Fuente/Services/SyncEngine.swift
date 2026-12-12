//
//  SyncEngine.swift
//  Fuente
//
//  Incremental export. For each sample type, asks HealthKit for everything
//  added or deleted since the saved anchor, in batches, hands each batch to a
//  destination, and saves the new anchor only after the destination accepts
//  it. The first sync of a type is the full history; later syncs send only
//  changes. Delivery is at-least-once: if the app dies between delivery and
//  saving the anchor, that batch is sent again, so receivers dedupe on UUID.
//

import Foundation
import HealthKit
import OSLog
import SwiftProtobuf

struct SyncProgress: Equatable {
    var completedTypes: Int
    var totalTypes: Int
    var currentType: String
    var recordsSent: Int
    var deletionsSent: Int
    // Set while a batch waits to be resent; cleared once it's delivered.
    var retry: RetryNotice? = nil
}

struct SyncSummary: Equatable {
    var recordsSent = 0
    var deletionsSent = 0
    var failedTypes: [String] = []
    // Distinct error messages behind failedTypes, so the UI can say why.
    var failureReasons: [String] = []
    var cancelled = false
    // The device locked mid-sync. Health data can't be read while locked,
    // so the sync stopped instead of failing every remaining type.
    var pausedForLock = false
    // The destination stayed unreachable after retries, so the sync stopped
    // instead of failing every remaining type. The reason is in
    // failureReasons.
    var pausedForUnavailable = false
    // Batches that failed with a transient error and then went through on
    // a resend. Each is one time the server dropped out and came back.
    var recoveredOutages = 0
}

// Tunes the batch size during a sync, the way network protocols tune their
// speed: grow a little after each quick delivery, halve after a slow one or
// one that needed a resend. A fast server ends up with fewer, larger
// uploads; a struggling one gets smaller ones. Starts fresh every sync.
// Plain value type, so nonisolated despite the app's MainActor default.
nonisolated struct BatchSizer: Equatable {
    // A delivery under this grows the next batch...
    static let fast: Duration = .seconds(2)
    // ...and one at or over this halves it.
    static let slow: Duration = .seconds(5)
    static let step = 1_000
    // A 10,000-record heart rate batch is about 3.3 MB.
    static let maximum = 10_000
    static let minimum = 500

    private(set) var size: Int
    private let floor: Int
    private let ceiling: Int

    // A start outside the bounds widens them, so a small test batch size
    // isn't raised to the minimum.
    init(start: Int) {
        size = start
        floor = min(start, Self.minimum)
        ceiling = max(start, Self.maximum)
    }

    // full: the batch had as many changes as were asked for. A short batch
    // ends its type, and its speed says little about a full one, so it
    // doesn't grow the size; it still shrinks it if it was slow.
    mutating func record(elapsed: Duration, retried: Bool, full: Bool) {
        if retried || elapsed >= Self.slow {
            size = max(floor, size / 2)
        } else if full, elapsed < Self.fast {
            size = min(ceiling, size + Self.step)
        }
    }
}

final class SyncEngine {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.fuente", category: "Sync")

    // Changes requested from HealthKit per query. Bounds memory use and the
    // size of each upload during the initial full-history sync.
    static let defaultBatchSize = 2_000

    // An ECG carries ~15,000 voltages, so cap its batches to keep each
    // upload or file write to a few megabytes.
    static let electrocardiogramBatchSize = 25

    // A route has a point per second or so, ~300 KB for an hour's run.
    static let workoutRouteBatchSize = 25

    static func batchSize(for type: HKSampleType, default size: Int) -> Int {
        if type is HKElectrocardiogramType { return min(size, electrocardiogramBatchSize) }
        if type.identifier == HKSeriesType.workoutRoute().identifier { return min(size, workoutRouteBatchSize) }
        return size
    }

    let healthKit: any HealthKitServiceProtocol
    let anchors: any AnchorStore
    let destination: any SyncDestination
    let batchSize: Int
    // Whether the device is locked, so protected files and Health data are
    // unreadable. Checked after a failure to tell a lock from a real error.
    let isDeviceLocked: () -> Bool
    // Times deliveries for BatchSizer. Injectable so tests control it.
    let now: () -> ContinuousClock.Instant

    init(
        healthKit: any HealthKitServiceProtocol,
        anchors: any AnchorStore,
        destination: any SyncDestination,
        batchSize: Int = SyncEngine.defaultBatchSize,
        isDeviceLocked: @escaping () -> Bool = { false },
        now: @escaping () -> ContinuousClock.Instant = { .now }
    ) {
        precondition(batchSize > 0, "batchSize must be positive")
        self.healthKit = healthKit
        self.anchors = anchors
        self.destination = destination
        self.batchSize = batchSize
        self.isDeviceLocked = isDeviceLocked
        self.now = now
    }

    // Syncs every type in order. A failure in one type is recorded and the
    // rest still sync, since each type has its own anchor. Cancellation stops
    // at the next batch boundary; work already delivered stays saved.
    func sync(
        types: [HKSampleType],
        // Escaping because retries are reported from inside the delivery
        // task. Called on the engine's actor.
        onProgress: @escaping (SyncProgress) -> Void = { _ in }
    ) async -> SyncSummary {
        var summary = SyncSummary()
        var progress = SyncProgress(
            completedTypes: 0,
            totalTypes: types.count,
            currentType: "",
            recordsSent: 0,
            deletionsSent: 0
        )
        var sizer = BatchSizer(start: batchSize)

        for type in types {
            progress.currentType = type.identifier
            onProgress(progress)

            do {
                try await syncType(type, summary: &summary, sizer: &sizer, onRetry: { notice in
                    progress.retry = notice
                    onProgress(progress)
                }) { records, deletions in
                    progress.retry = nil
                    progress.recordsSent += records
                    progress.deletionsSent += deletions
                    onProgress(progress)
                }
            } catch {
                progress.retry = nil
                if error is CancellationError || Task.isCancelled {
                    summary.cancelled = true
                    return summary
                }
                // Every later type would fail the same way, so stop. Each
                // type keeps its saved anchor, so the next sync resumes here.
                if Self.isLockError(error) || isDeviceLocked() {
                    Self.logger.notice("Device locked during sync of \(type.identifier, privacy: .public); pausing")
                    summary.pausedForLock = true
                    return summary
                }
                if error is DestinationUnavailableError {
                    Self.logger.error("Destination unavailable during sync of \(type.identifier, privacy: .public); pausing: \(error.localizedDescription, privacy: .public)")
                    summary.pausedForUnavailable = true
                    summary.failureReasons = [Self.reason(for: error)]
                    return summary
                }
                Self.logger.error("Sync failed for \(type.identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
                summary.failedTypes.append(type.identifier)
                let reason = Self.reason(for: error)
                if !summary.failureReasons.contains(reason) {
                    summary.failureReasons.append(reason)
                }
            }

            progress.completedTypes += 1
            onProgress(progress)
        }

        do {
            try await syncProfile(summary: &summary) { notice in
                progress.currentType = HealthRecordDetail.profileType
                progress.retry = notice
                onProgress(progress)
            }
            // Clear a retry the profile upload recovered from.
            if progress.retry != nil {
                progress.retry = nil
                onProgress(progress)
            }
        } catch {
            if progress.retry != nil {
                progress.retry = nil
                onProgress(progress)
            }
            if error is CancellationError || Task.isCancelled {
                summary.cancelled = true
            } else if Self.isLockError(error) || isDeviceLocked() {
                summary.pausedForLock = true
            } else if error is DestinationUnavailableError {
                summary.pausedForUnavailable = true
                summary.failureReasons = [Self.reason(for: error)]
            } else {
                Self.logger.error("Profile sync failed: \(error.localizedDescription, privacy: .public)")
                summary.failedTypes.append(HealthRecordDetail.profileType)
                let reason = Self.reason(for: error)
                if !summary.failureReasons.contains(reason) {
                    summary.failureReasons.append(reason)
                }
            }
        }

        return summary
    }

    // Sends the profile snapshot when it differs from the last one sent.
    // There's no history to export: a removed value just drops out of the
    // next snapshot. When there's no profile and the last thing sent wasn't
    // a deletion (including after a reset or destination switch, when
    // nothing is saved), a deletion is sent so no stale profile remains.
    // Deleting a missing profile is harmless. An empty snapshot is saved
    // afterwards, so the deletion is sent once.
    private func syncProfile(
        summary: inout SyncSummary,
        onRetry: @escaping (RetryNotice) -> Void
    ) async throws {
        try Task.checkCancellation()
        let record = try await healthKit.fetchProfile()
        let key = HealthRecordDetail.profileType
        let previous = anchors.snapshot(for: key)
        let batch: SyncBatch
        let snapshot: Data
        if let record {
            snapshot = try record.detail.profile.serializedBytes()
            batch = SyncBatch(typeIdentifier: key, records: [record], deletedUUIDs: [])
        } else {
            snapshot = Data()
            batch = SyncBatch(typeIdentifier: key, records: [], deletedUUIDs: [HealthRecordDetail.profileUUID])
        }
        guard previous != snapshot else { return }

        try Task.checkCancellation()
        try await deliver(batch, summary: &summary, onRetry: onRetry)
        try Task.checkCancellation()
        try anchors.saveSnapshot(snapshot, for: key)
        summary.recordsSent += batch.records.count
        // A just-in-case deletion (nothing saved) isn't counted: there may
        // have been nothing to delete, and "1 deleted" would mislead.
        if previous != nil {
            summary.deletionsSent += batch.deletedUUIDs.count
        }
    }

    // Delivers in an unstructured task (see syncType for why), and counts
    // a batch that only went through after a resend as a recovered outage.
    // Returns whether it needed a resend.
    @discardableResult
    private func deliver(
        _ batch: SyncBatch,
        summary: inout SyncSummary,
        onRetry: @escaping (RetryNotice) -> Void
    ) async throws -> Bool {
        final class Flag { var isSet = false }
        let retried = Flag()
        let destination = self.destination
        try await Task {
            try await destination.deliver(batch) { notice in
                retried.isSet = true
                onRetry(notice)
            }
        }.value
        if retried.isSet { summary.recoveredOutages += 1 }
        return retried.isSet
    }

    // HealthKit's error for a query made while the device is locked.
    static func isLockError(_ error: Error) -> Bool {
        var error = error
        if case HealthKitServiceError.queryFailed(_, let underlying) = error {
            error = underlying
        }
        let nsError = error as NSError
        return nsError.domain == HKErrorDomain
            && nsError.code == HKError.Code.errorDatabaseInaccessible.rawValue
    }

    // The failure reason without the type name, which failedTypes already
    // lists, so the same cause across many types is reported once.
    static func reason(for error: Error) -> String {
        if case HealthKitServiceError.queryFailed(_, let underlying) = error {
            return underlying.localizedDescription
        }
        return error.localizedDescription
    }

    private func syncType(
        _ type: HKSampleType,
        summary: inout SyncSummary,
        sizer: inout BatchSizer,
        onRetry: @escaping (RetryNotice) -> Void,
        onBatchDelivered: (_ records: Int, _ deletions: Int) -> Void
    ) async throws {
        let identifier = type.identifier
        // ECGs and routes keep their small fixed size, and their timings
        // don't feed the sizer: a few large records say nothing about how
        // many small ones an upload can carry.
        let fixedSize = Self.batchSize(for: type, default: .max)
        let adapts = destination.adaptsBatchSize && fixedSize == .max

        while true {
            try Task.checkCancellation()

            let limit = adapts ? sizer.size : min(fixedSize, batchSize)

            let previousAnchor = anchors.anchor(for: identifier)
            let changes = try await healthKit.fetchChanges(
                for: type,
                anchor: previousAnchor,
                limit: limit
            )
            let fetched = changes.added.count + changes.deletedUUIDs.count

            if fetched > 0 {
                // Map off the main actor so a large batch doesn't stall the UI.
                let added = changes.added
                let voltages = changes.voltages
                let details = changes.details
                let records = await Task.detached(priority: .userInitiated) {
                    added.compactMap {
                        HealthRecordMapper.record(from: $0, voltages: voltages[$0.uuid] ?? [], detail: details[$0.uuid])
                    }
                }.value
                let deleted = changes.deletedUUIDs.map(\.uuidString)

                try Task.checkCancellation()
                // Deliver in an unstructured task so a cancel doesn't abort an
                // upload already in flight. The sync stops at the next check
                // instead, and ExportViewModel waits for this task to finish
                // before starting another sync. Otherwise a cancelled insert
                // could reach the server after a newer sync deleted the same
                // sample, bringing it back.
                let batch = SyncBatch(
                    typeIdentifier: identifier,
                    records: records,
                    deletedUUIDs: deleted
                )
                let started = now()
                let retried = try await deliver(batch, summary: &summary, onRetry: onRetry)
                if adapts {
                    let before = sizer.size
                    sizer.record(elapsed: now() - started, retried: retried, full: fetched >= limit)
                    let after = sizer.size
                    if after != before {
                        Self.logger.debug("Batch size \(before) -> \(after)")
                    }
                }

                summary.recordsSent += records.count
                summary.deletionsSent += deleted.count
                onBatchDelivered(records.count, deleted.count)
            }

            // Checked before the guard below, which can return early, so a
            // cancel during the query is always reported as cancelled.
            try Task.checkCancellation()

            // HealthKit returns empty results, not an error, for types the
            // user hasn't granted read access to. Saving an anchor from that
            // first empty query could skip the type's history if access is
            // granted later, so start tracking a type only once it has data.
            guard previousAnchor != nil || fetched > 0 else { return }

            // A cancelled sync must not save: the user may have reset anchors
            // after cancelling, and this save would undo the reset. Nothing
            // suspends between the check above and the save, so a reset on
            // the main actor can't slip in between. If the batch was already
            // delivered, it is resent next sync and deduped by UUID.
            try anchors.save(changes.newAnchor, for: identifier)

            // A short batch means HealthKit has nothing more after this anchor.
            if fetched < limit { return }
        }
    }
}
