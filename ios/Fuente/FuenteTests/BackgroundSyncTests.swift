//
//  BackgroundSyncTests.swift
//  FuenteTests
//
//  Covers ExportViewModel.syncInBackground, which the Sync Fuente
//  Shortcuts action runs. Uses the fakes from SyncEngineTests.
//

import Combine
import Foundation
import HealthKit
import Testing
@testable import Fuente

@MainActor
struct BackgroundSyncTests {
    final class Lock { var locked = false }

    private func makeViewModel(
        healthKit: ScriptedHealthKit,
        anchors: InMemoryAnchorStore? = nil,
        destination: RecordingDestination? = nil,
        lock: Lock? = nil
    ) -> ExportViewModel {
        let lock = lock ?? Lock()
        return ExportViewModel(
            healthKit: healthKit, anchors: anchors ?? InMemoryAnchorStore(),
            destination: destination ?? RecordingDestination(),
            batchSize: 10, isDeviceLocked: { lock.locked }
        )
    }

    private func grantedHealthKit() -> ScriptedHealthKit {
        let hk = ScriptedHealthKit()
        hk.needsRequest = false
        hk.append([.add(heartRateSample())], to: heartRateType)
        return hk
    }

    @Test func sendsOnlyNewDataAfterAFullSync() async {
        let hk = grantedHealthKit()
        let destination = RecordingDestination()
        let viewModel = makeViewModel(healthKit: hk, destination: destination)

        let first = await viewModel.startExport().value
        #expect(first?.recordsSent == 1)
        #expect(viewModel.hasCompletedFullSync)

        hk.append([.add(heartRateSample(80))], to: heartRateType)
        let result = await viewModel.syncInBackground()

        guard case let .synced(summary, message) = result else {
            Issue.record("Expected a sync, got \(result)")
            return
        }
        #expect(summary.recordsSent == 1)
        #expect(message == "✅ Synced 1 new.")
        #expect(destination.sampleBatches.flatMap(\.records).count == 2)
        #expect(viewModel.history.entries.count == 2)
    }

    @Test func refusesTheFirstFullSync() async {
        let destination = RecordingDestination()
        let viewModel = makeViewModel(healthKit: grantedHealthKit(), destination: destination)

        #expect(await viewModel.syncInBackground() == .needsFirstSync)
        #expect(destination.batches.isEmpty)
        #expect(viewModel.history.entries.isEmpty)
    }

    @Test func asksForPermissionsInTheAppFirst() async {
        let hk = ScriptedHealthKit()
        let viewModel = makeViewModel(healthKit: hk)

        #expect(await viewModel.syncInBackground() == .needsPermission)
        #expect(hk.authorizationRequests == 0)
    }

    // A locked phone is expected in the background, so it's not an error:
    // nothing is recorded and the status line doesn't change.
    @Test func skipsQuietlyWhileLocked() async {
        let hk = grantedHealthKit()
        let lock = Lock()
        let destination = RecordingDestination()
        let viewModel = makeViewModel(healthKit: hk, destination: destination, lock: lock)
        _ = await viewModel.startExport().value
        let sent = destination.batches.count

        lock.locked = true
        hk.append([.add(heartRateSample(80))], to: heartRateType)

        #expect(await viewModel.syncInBackground() == .locked)
        #expect(destination.batches.count == sent)
        #expect(viewModel.history.entries.count == 1)
        #expect(viewModel.statusMessage == "✅ Synced 1 new.")
    }

    // Health data becomes unreadable a few seconds after the phone locks,
    // so a sync can pass the check at its start and then pause. With
    // nothing sent, that's the same as starting locked.
    @Test func skipsQuietlyWhenItLocksBeforeSendingAnything() async {
        let hk = grantedHealthKit()
        let destination = RecordingDestination()
        let viewModel = makeViewModel(healthKit: hk, destination: destination)
        _ = await viewModel.startExport().value
        let sent = destination.batches.count

        hk.append([.add(heartRateSample(80))], to: heartRateType)
        hk.failingTypes = [heartRateType.identifier]
        hk.failure = HKError(.errorDatabaseInaccessible)

        #expect(await viewModel.syncInBackground() == .locked)
        #expect(destination.batches.count == sent)
        #expect(viewModel.history.entries.count == 1)
        #expect(viewModel.statusMessage == "✅ Synced 1 new.")
        #expect(!viewModel.isExporting)
    }

    // Leaving the app syncs every time, since iOS reports every type
    // when it opens, so those runs leave out syncs that sent nothing.
    @Test func leavesAnEmptySyncOutOfHistoryWhenAsked() async {
        let viewModel = makeViewModel(healthKit: grantedHealthKit())
        _ = await viewModel.startExport().value
        viewModel.statusMessage = "before"
        var completed = 0
        let sub = viewModel.syncCompleted.sink { completed += 1 }
        defer { sub.cancel() }

        let result = await viewModel.syncInBackground(recordIfEmpty: false)

        guard case let .synced(summary, _) = result else {
            Issue.record("Expected a sync, got \(result)")
            return
        }
        #expect(summary.recordsSent == 0)
        #expect(result.sentEverything)
        #expect(completed == 1)
        #expect(viewModel.history.entries.count == 1)
        #expect(viewModel.statusMessage == "before")
    }

    @Test func recordsASyncThatSentSomethingEvenWhenEmptyOnesAreLeftOut() async {
        let hk = grantedHealthKit()
        let viewModel = makeViewModel(healthKit: hk)
        _ = await viewModel.startExport().value

        hk.append([.add(heartRateSample(80))], to: heartRateType)
        _ = await viewModel.syncInBackground(recordIfEmpty: false)

        #expect(viewModel.history.entries.count == 2)
        #expect(viewModel.history.entries.first?.recordsSent == 1)
    }

    // A Shortcuts run that finds nothing new is still recorded, so an
    // automation can be seen to have run.
    @Test func recordsAnEmptySyncFromShortcuts() async {
        let viewModel = makeViewModel(healthKit: grantedHealthKit())
        _ = await viewModel.startExport().value

        _ = await viewModel.syncInBackground()

        #expect(viewModel.history.entries.count == 2)
        #expect(viewModel.history.entries.first?.message == "✅ Up to date — no new changes.")
    }

    // What was sent before the lock is recorded, without telling anyone to
    // tap a button in an app they didn't open.
    @Test func recordsWhatItSentBeforeLocking() async {
        let hk = grantedHealthKit()
        hk.append([.add(stepSample())], to: stepCountType)
        let viewModel = makeViewModel(healthKit: hk)
        _ = await viewModel.startExport().value

        // Heart rate syncs before steps.
        hk.append([.add(heartRateSample(80))], to: heartRateType)
        hk.append([.add(stepSample(200))], to: stepCountType)
        hk.failingTypes = [stepCountType.identifier]
        hk.failure = HKError(.errorDatabaseInaccessible)
        let result = await viewModel.syncInBackground()

        let expected = "⏸️ Synced 1 new before your iPhone locked. Fuente will send the rest next time."
        guard case let .synced(summary, message) = result else {
            Issue.record("Expected a sync, got \(result)")
            return
        }
        #expect(summary.recordsSent == 1)
        #expect(summary.pausedForLock)
        #expect(message == expected)
        #expect(viewModel.history.entries.count == 2)
        #expect(viewModel.history.entries.first?.outcome == .pausedForLock)
        #expect(viewModel.history.entries.first?.message == expected)
    }

    // In the app, a pause still says how to carry on.
    @Test func syncInTheAppStillSaysTapSyncWhenItLocks() async {
        let hk = grantedHealthKit()
        let viewModel = makeViewModel(healthKit: hk)
        _ = await viewModel.startExport().value

        hk.append([.add(heartRateSample(80))], to: heartRateType)
        hk.failingTypes = [heartRateType.identifier]
        hk.failure = HKError(.errorDatabaseInaccessible)
        _ = await viewModel.startExport().value

        #expect(viewModel.history.entries.count == 2)
        #expect(viewModel.statusMessage.hasSuffix("Tap Sync to continue where it left off."))
    }

    @Test func doesNotInterruptARunningSync() async {
        let hk = grantedHealthKit()
        let anchors = InMemoryAnchorStore()
        try? anchors.saveSnapshot(Data([1]), for: "fullSyncCompleted")
        let viewModel = makeViewModel(healthKit: hk, anchors: anchors)

        let running = viewModel.startExport()
        #expect(await viewModel.syncInBackground() == .alreadySyncing)
        #expect(await running.value?.recordsSent == 1)
    }

    @Test func reportsWhyItCouldNotStart() async {
        let destination = RecordingDestination()
        let viewModel = makeViewModel(healthKit: grantedHealthKit(), destination: destination)
        _ = await viewModel.startExport().value

        destination.prepareError = ServerSettingsError.notConfigured
        let result = await viewModel.syncInBackground()

        #expect(result == .didNotStart(ServerSettingsError.notConfigured.localizedDescription))
    }

    // A sync that paused partway hasn't sent the full history yet.
    @Test func pausedSyncIsNotAFullSync() async {
        let lock = Lock()
        lock.locked = true
        let hk = grantedHealthKit()
        hk.failingTypes = [heartRateType.identifier]
        let viewModel = makeViewModel(healthKit: hk, lock: lock)

        let summary = await viewModel.startExport().value

        #expect(summary?.pausedForLock == true)
        #expect(!viewModel.hasCompletedFullSync)
    }

    // A type that failed may have no anchor, so a background sync would
    // read its whole history. A clean sync is needed first.
    @Test func syncWithFailuresIsNotAFullSync() async {
        let hk = grantedHealthKit()
        hk.failingTypes = [heartRateType.identifier]
        let viewModel = makeViewModel(healthKit: hk)

        let summary = await viewModel.startExport().value

        #expect(summary?.failedTypes == [heartRateType.identifier])
        #expect(!viewModel.hasCompletedFullSync)
        #expect(await viewModel.syncInBackground() == .needsFirstSync)
    }

    @Test func laterFailuresKeepTheFullSync() async {
        let hk = grantedHealthKit()
        let viewModel = makeViewModel(healthKit: hk)
        _ = await viewModel.startExport().value

        hk.failingTypes = [heartRateType.identifier]
        _ = await viewModel.startExport().value

        #expect(viewModel.hasCompletedFullSync)
    }

    // Cancelling a background sync, as running out of time does, stops
    // the export it started and records it as cancelled.
    @Test func cancellingStopsItsOwnSync() async throws {
        let hk = grantedHealthKit()
        let destination = SlowDestination()
        let viewModel = ExportViewModel(
            healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination,
            batchSize: 1, isDeviceLocked: { false }
        )
        _ = await viewModel.startExport().value
        hk.append((0..<5).map { .add(heartRateSample(60 + Double($0))) }, to: heartRateType)
        let started = destination.started

        let background = Task { await viewModel.syncInBackground() }
        try await waitUntil { destination.started > started }
        background.cancel()

        #expect(await background.value == .stopped("Export cancelled."))
        #expect(destination.started < started + 5)
        #expect(viewModel.history.entries.first?.outcome == .cancelled)
        #expect(!viewModel.isExporting)
    }

    // Waits out a running sync, then returns.
    @Test func waitsUntilNoSyncIsRunning() async {
        let viewModel = makeViewModel(healthKit: grantedHealthKit())
        let running = viewModel.startExport()

        await viewModel.waitUntilIdle()

        #expect(!viewModel.isExporting)
        #expect(await running.value?.recordsSent == 1)
    }

    @Test func resettingStartsOverWithAFullSync() async {
        let viewModel = makeViewModel(healthKit: grantedHealthKit())
        _ = await viewModel.startExport().value
        #expect(viewModel.hasCompletedFullSync)

        viewModel.resetSyncState()

        #expect(!viewModel.hasCompletedFullSync)
        #expect(await viewModel.syncInBackground() == .needsFirstSync)
    }

    // MARK: Upgrading from 1.0, which didn't save the full sync marker

    private func freshDefaults() -> UserDefaults {
        let name = "BackgroundSyncTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    // Anchors a 1.0 sync would have left, without the marker.
    private func anchorsFromAnEarlierVersion() -> InMemoryAnchorStore {
        let anchors = InMemoryAnchorStore()
        anchors.anchors[heartRateType.identifier] = HKQueryAnchor(fromValue: 1)
        return anchors
    }

    private func upgradedViewModel(
        _ hk: ScriptedHealthKit, _ anchors: InMemoryAnchorStore, _ defaults: UserDefaults
    ) -> ExportViewModel {
        ExportViewModel(
            healthKit: hk, anchors: anchors, destination: RecordingDestination(),
            upgradeDefaults: defaults
        )
    }

    @Test func countsAnEarlierVersionsSyncAsAFullSync() {
        let viewModel = upgradedViewModel(grantedHealthKit(), anchorsFromAnEarlierVersion(), freshDefaults())
        #expect(viewModel.hasCompletedFullSync)
        #expect(viewModel.fullSyncDone)
    }

    @Test func aNewInstallStillNeedsTheFirstSync() {
        let viewModel = upgradedViewModel(grantedHealthKit(), InMemoryAnchorStore(), freshDefaults())
        #expect(!viewModel.hasCompletedFullSync)
    }

    // After the first launch, anchors without the marker are an unfinished
    // first sync, which must finish in the app.
    @Test func checksForAnEarlierVersionOnlyOnce() {
        let hk = grantedHealthKit()
        let defaults = freshDefaults()
        let anchors = InMemoryAnchorStore()
        _ = upgradedViewModel(hk, anchors, defaults)

        anchors.anchors[heartRateType.identifier] = HKQueryAnchor(fromValue: 1)
        #expect(!upgradedViewModel(hk, anchors, defaults).hasCompletedFullSync)
    }

    @Test func aResetAfterTheUpgradeIsNotUndone() {
        let hk = grantedHealthKit()
        let defaults = freshDefaults()
        let anchors = anchorsFromAnEarlierVersion()
        upgradedViewModel(hk, anchors, defaults).resetSyncState()

        anchors.anchors[heartRateType.identifier] = HKQueryAnchor(fromValue: 1)
        #expect(!upgradedViewModel(hk, anchors, defaults).hasCompletedFullSync)
    }
}
