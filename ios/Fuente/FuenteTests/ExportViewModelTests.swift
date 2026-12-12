//
//  ExportViewModelTests.swift
//  FuenteTests
//
//  Covers the UI-facing state of ExportViewModel. Uses the HealthKit and
//  destination fakes from SyncEngineTests, so no live HealthKit store or
//  backend is needed.
//

import Foundation
import HealthKit
import Testing
@testable import Fuente

@MainActor
struct ExportViewModelTests {

    private func makeViewModel(
        healthKit: ScriptedHealthKit = ScriptedHealthKit(),
        anchors: InMemoryAnchorStore = InMemoryAnchorStore(),
        destination: RecordingDestination = RecordingDestination()
    ) -> ExportViewModel {
        ExportViewModel(healthKit: healthKit, anchors: anchors, destination: destination, batchSize: 10)
    }

    @Test func initialPublishedStateIsIdle() {
        let viewModel = makeViewModel()

        #expect(viewModel.isAuthorized == false)
        #expect(viewModel.isExporting == false)
        #expect(viewModel.exportProgress == 0.0)
        #expect(viewModel.statusMessage == "Ready")
    }

    @Test func grantingAccessAuthorizesThenAsksForMedications() async {
        let hk = ScriptedHealthKit()
        let viewModel = makeViewModel(healthKit: hk)

        await viewModel.requestAuthorization()

        #expect(viewModel.isAuthorized)
        #expect(hk.medicationRequests == 1)
    }

    // The bug: the button waited on a medication picker iOS had dropped.
    @Test func authorizedBeforeMedicationPickerCloses() async {
        let hk = ScriptedHealthKit()
        let viewModel = makeViewModel(healthKit: hk)
        let (pickerOpened, opened) = AsyncStream<Void>.makeStream()
        let (pickerClosed, close) = AsyncStream<Void>.makeStream()
        hk.medicationGate = {
            opened.yield()
            for await _ in pickerClosed { break }
        }

        let flow = Task { await viewModel.requestAuthorization() }
        for await _ in pickerOpened { break }

        #expect(viewModel.isAuthorized)

        close.finish()
        await flow.value
        #expect(hk.medicationRequests == 1)
    }

    @Test func failedAuthorizationSkipsMedications() async {
        let hk = ScriptedHealthKit()
        hk.authorizationError = HealthKitServiceError.healthDataUnavailable
        let viewModel = makeViewModel(healthKit: hk)

        await viewModel.requestAuthorization()

        #expect(viewModel.isAuthorized == false)
        #expect(hk.medicationRequests == 0)
        #expect(viewModel.statusMessage == "HealthKit is not available on this device.")
    }

    @Test func launchRestoresAuthorizationWhenAlreadyAnswered() async {
        let hk = ScriptedHealthKit()
        hk.needsRequest = false
        let viewModel = makeViewModel(healthKit: hk)

        await viewModel.restoreAuthorization()

        #expect(viewModel.isAuthorized)
        #expect(hk.authorizationRequests == 0)
        #expect(hk.medicationRequests == 1)
    }

    @Test func launchKeepsButtonWhenNotYetAsked() async {
        let hk = ScriptedHealthKit()
        let viewModel = makeViewModel(healthKit: hk)

        await viewModel.restoreAuthorization()

        #expect(viewModel.isAuthorized == false)
        #expect(hk.medicationRequests == 0)
    }

    @Test func cancelExportResetsState() {
        let viewModel = makeViewModel()

        viewModel.cancelExport()

        #expect(viewModel.isExporting == false)
        #expect(viewModel.exportProgress == 0.0)
        #expect(viewModel.statusMessage == "Export cancelled.")
    }

    @Test func successfulSyncReportsCounts() async {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample()), .add(heartRateSample())], to: heartRateType)
        let viewModel = makeViewModel(healthKit: hk)

        let summary = await viewModel.sync(generation: 0)

        #expect(summary?.recordsSent == 2)
        #expect(viewModel.statusMessage == "✅ Synced 2 new.")
        #expect(viewModel.isExporting == false)
        #expect(viewModel.exportProgress == 1.0)
    }

    @Test func secondSyncReportsUpToDate() async {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample())], to: heartRateType)
        let viewModel = makeViewModel(healthKit: hk)

        _ = await viewModel.sync(generation: 0)
        _ = await viewModel.sync(generation: 0)

        #expect(viewModel.statusMessage == "✅ Up to date — no new changes.")
    }

    @Test func resetSyncStateReExportsEverything() async {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample())], to: heartRateType)
        let destination = RecordingDestination()
        let viewModel = makeViewModel(healthKit: hk, destination: destination)

        _ = await viewModel.sync(generation: 0)
        viewModel.resetSyncState()
        let summary = await viewModel.sync(generation: 0)

        #expect(summary?.recordsSent == 1)
        #expect(destination.sampleBatches.count == 2)
    }

    @Test func staleGenerationDoesNotMutateState() async {
        let viewModel = makeViewModel()

        // Simulate a newer generation already in flight — bumps internal counter to 1
        viewModel.startExport()

        // Call sync with a stale generation (0, while current is 1)
        let result = await viewModel.sync(generation: 0)

        #expect(result == nil)
    }

    @Test func messageSummarisesFailuresAndDeletions() {
        let summary = SyncSummary(
            recordsSent: 3,
            deletionsSent: 1,
            failedTypes: [HKQuantityTypeIdentifier.stepCount.rawValue]
        )

        #expect(ExportViewModel.message(for: summary)
            == "⚠️ Synced 3 new, 1 deleted. Failed: StepCount. They'll retry next sync.")
    }

    @Test func messageIncludesFailureReasons() {
        let summary = SyncSummary(
            failedTypes: [HKQuantityTypeIdentifier.stepCount.rawValue],
            failureReasons: [ServerDestinationError.deletionsNotAcknowledged.localizedDescription]
        )

        #expect(ExportViewModel.message(for: summary)
            == "❌ Nothing synced. Failed: StepCount. Server didn't confirm deletions. "
            + "Update the Fuente server and sync again. They'll retry next sync.")
    }

    // Cancel, then Sync: the new sync must not upload while the cancelled
    // sync's upload is still in flight, or batches could arrive out of order.
    @Test func syncAfterCancelWaitsForInFlightUpload() async throws {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample())], to: heartRateType)
        let destination = SlowDestination()
        let viewModel = ExportViewModel(
            healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination, batchSize: 10
        )

        viewModel.startExport()
        try await waitUntil { destination.started == 1 }
        viewModel.cancelExport()
        viewModel.startExport()
        try await waitUntil { destination.finished == 2 && !viewModel.isExporting }

        // The cancelled sync saved no anchor, so the batch is sent twice,
        // one upload after the other.
        #expect(destination.maxConcurrent == 1)
        #expect(viewModel.statusMessage == "✅ Synced 1 new.")
    }

    // A cancelled sync's upload keeps retrying in the background; its
    // retry notices must not replace "Export cancelled."
    @Test func retryAfterCancelKeepsCancelledMessage() async throws {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample())], to: heartRateType)
        let destination = RecordingDestination()
        destination.retriesBeforeAccept = [
            heartRateType.identifier: [RetryNotice(attempt: 1, maxAttempts: 5, delay: .seconds(2))],
        ]
        let viewModel = ExportViewModel(
            healthKit: hk, anchors: InMemoryAnchorStore(), destination: destination, batchSize: 10
        )
        var messageDuringRetry: String?
        destination.beforeRetry = { viewModel.cancelExport() }
        destination.afterRetry = { messageDuringRetry = viewModel.statusMessage }

        viewModel.startExport()
        try await waitUntil { destination.batches.count == 1 }

        // Checked while the retry is pending; the sync finishing would set
        // "Export cancelled." again and hide an overwrite.
        #expect(messageDuringRetry == "Export cancelled.")
        #expect(viewModel.statusMessage == "Export cancelled.")
        #expect(viewModel.isExporting == false)
    }

    @Test func messageWhenEveryTypeFailedSaysNothingSynced() {
        let summary = SyncSummary(failedTypes: [HKQuantityTypeIdentifier.stepCount.rawValue])

        #expect(ExportViewModel.message(for: summary)
            == "❌ Nothing synced. Failed: StepCount. They'll retry next sync.")
    }

    @Test func messageForLockPauseSaysHowToContinue() {
        let summary = SyncSummary(recordsSent: 12, pausedForLock: true)

        #expect(ExportViewModel.message(for: summary)
            == "⏸️ Sync paused because your iPhone locked. Synced 12 new so far. "
            + "Tap Sync to continue where it left off.")
    }

    @Test func messageForUnavailablePauseGivesReasonAndHowToContinue() {
        let summary = SyncSummary(
            recordsSent: 12,
            failureReasons: ["Server rejected payload with status: 503"],
            pausedForUnavailable: true
        )

        #expect(ExportViewModel.message(for: summary)
            == "⏸️ Sync paused because the server isn't responding (Server rejected payload with status: 503). "
            + "Synced 12 new so far. Tap Sync to continue where it left off.")
    }

    @Test func friendlyNameStripsEveryHealthKitPrefix() {
        #expect(ExportViewModel.friendlyName(HKQuantityTypeIdentifier.stepCount.rawValue) == "StepCount")
        #expect(ExportViewModel.friendlyName(HKCategoryTypeIdentifier.appleStandHour.rawValue) == "AppleStandHour")
        #expect(ExportViewModel.friendlyName(HKObjectType.electrocardiogramType().identifier) == "Electrocardiogram")
        #expect(ExportViewModel.friendlyName(HKCorrelationTypeIdentifier.bloodPressure.rawValue) == "BloodPressure")
        #expect(ExportViewModel.friendlyName("HKWorkoutTypeIdentifier") == "Workout")
        #expect(ExportViewModel.friendlyName(HealthRecordDetail.profileType) == "Profile")
    }

    @Test func progressMessageSaysWhenWaitingToRetry() {
        var progress = SyncProgress(
            completedTypes: 0, totalTypes: 2,
            currentType: HKQuantityTypeIdentifier.stepCount.rawValue,
            recordsSent: 4000, deletionsSent: 0
        )
        let sent = ExportViewModel.count(4000)
        #expect(ExportViewModel.progressMessage(for: progress) == "Syncing StepCount… \(sent) sent")

        progress.retry = RetryNotice(attempt: 3, maxAttempts: 5, delay: .seconds(8))
        #expect(ExportViewModel.progressMessage(for: progress)
            == "Syncing StepCount… \(sent) sent\nServer not responding. Trying again in 8 s (attempt 3 of 5)…")
    }

    @Test func countsUseThePhonesNumberFormat() {
        #expect(ExportViewModel.count(5_987_269, locale: Locale(identifier: "en_US")) == "5,987,269")
        #expect(ExportViewModel.count(5_987_269, locale: Locale(identifier: "de_DE")) == "5.987.269")
        #expect(ExportViewModel.count(12, locale: Locale(identifier: "en_US")) == "12")
        #expect(ExportViewModel.message(for: SyncSummary(recordsSent: 5_987_269, deletionsSent: 1_500))
            == "✅ Synced \(ExportViewModel.count(5_987_269)) new, \(ExportViewModel.count(1_500)) deleted.")
    }

    @Test func messageMentionsRecoveredOutages() {
        var summary = SyncSummary(recordsSent: 12, recoveredOutages: 1)
        #expect(ExportViewModel.message(for: summary)
            == "✅ Synced 12 new.\nThe server dropped out once; Fuente retried and nothing was lost.")

        summary.recoveredOutages = 2
        #expect(ExportViewModel.message(for: summary)
            == "✅ Synced 12 new.\nThe server dropped out 2 times; Fuente retried and nothing was lost.")
    }

    // With many failures, the list is cut short so the reasons stay visible.
    @Test func messageListsFirstFailuresAndCountsTheRest() {
        let ids: [HKQuantityTypeIdentifier] = [
            .heartRate, .height, .inhalerUsage, .insulinDelivery, .leanBodyMass, .nikeFuel, .stepCount
        ]
        let summary = SyncSummary(failedTypes: ids.map(\.rawValue), failureReasons: ["Boom."])

        #expect(ExportViewModel.message(for: summary)
            == "❌ Nothing synced. Failed: HeartRate, Height, InhalerUsage, InsulinDelivery, "
            + "LeanBodyMass and 2 more. Boom. They'll retry next sync.")
    }

    private func makeSettings(serverURL: String) throws -> ServerSettings {
        let suite = "ExportViewModelTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let settings = ServerSettings(defaults: defaults, tokens: InMemoryTokenStore())
        try settings.save(serverURL: serverURL, token: nil)
        return settings
    }

    private func makeAnchor() -> HKQueryAnchor {
        HKQueryAnchor(fromValue: 1)
    }

    @Test func changingServerResetsAnchors() async throws {
        let anchors = InMemoryAnchorStore()
        try anchors.save(makeAnchor(), for: heartRateType.identifier)
        let viewModel = ExportViewModel(
            healthKit: ScriptedHealthKit(), anchors: anchors, destination: RecordingDestination(),
            settings: try makeSettings(serverURL: "http://10.0.0.2:8080"),
            destinationSettings: DestinationSettings(defaults: isolatedDefaults())
        )

        try viewModel.saveServerSettings(serverURL: "https://other.example", token: nil)

        #expect(anchors.anchors.isEmpty)
        #expect(viewModel.settings.serverURLString == "https://other.example")
        await viewModel.waitForConnectionCheck()
        #expect(viewModel.statusMessage == "✅ Connected to your server. Server changed. Next sync will send your full history.")
    }

    @Test func sameServerOrTokenOnlyChangeKeepsAnchors() async throws {
        let anchors = InMemoryAnchorStore()
        try anchors.save(makeAnchor(), for: heartRateType.identifier)
        let viewModel = ExportViewModel(
            healthKit: ScriptedHealthKit(), anchors: anchors, destination: RecordingDestination(),
            settings: try makeSettings(serverURL: "http://10.0.0.2:8080"),
            destinationSettings: DestinationSettings(defaults: isolatedDefaults())
        )

        // Same server written differently, plus a new token.
        try viewModel.saveServerSettings(serverURL: "http://10.0.0.2:8080/", token: "new-token")

        #expect(anchors.anchors.count == 1)
        #expect(try viewModel.settings.config().apiToken == "new-token")
    }

    @Test func invalidServerAddressKeepsAnchors() async throws {
        let anchors = InMemoryAnchorStore()
        try anchors.save(makeAnchor(), for: heartRateType.identifier)
        let viewModel = ExportViewModel(
            healthKit: ScriptedHealthKit(), anchors: anchors, destination: RecordingDestination(),
            settings: try makeSettings(serverURL: "http://10.0.0.2:8080"),
            destinationSettings: DestinationSettings(defaults: isolatedDefaults())
        )

        #expect(throws: ServerSettingsError.invalidURL) {
            try viewModel.saveServerSettings(serverURL: "ftp://bad.example", token: nil)
        }
        #expect(anchors.anchors.count == 1)
    }

    @Test func syncStopsBeforeHealthKitWhenServerIsNotConfigured() async {
        let healthKit = ScriptedHealthKit()
        let destination = RecordingDestination()
        destination.prepareError = ServerSettingsError.notConfigured
        let viewModel = makeViewModel(healthKit: healthKit, destination: destination)

        let summary = await viewModel.sync(generation: 0)

        #expect(summary == nil)
        #expect(viewModel.isExporting == false)
        #expect(viewModel.statusMessage == "❌ Set your server address in Settings.")
        #expect(destination.batches.isEmpty)
    }
}

// Holds each upload open briefly and records how many overlap.
@MainActor
final class SlowDestination: SyncDestination {
    private(set) var started = 0
    private(set) var finished = 0
    private(set) var maxConcurrent = 0
    private var active = 0

    func deliver(_ batch: SyncBatch) async throws {
        // Only sample uploads are timed; the profile batch isn't under test.
        guard batch.typeIdentifier != HealthRecordDetail.profileType else { return }
        started += 1
        active += 1
        maxConcurrent = max(maxConcurrent, active)
        try await Task.sleep(for: .milliseconds(100))
        active -= 1
        finished += 1
    }
}

// Returns as soon as the condition holds; the timeout only matters when a
// test is failing. It's generous because the main-actor tests share one
// thread, and on a slow CI runner they have taken ~20 s together.
@MainActor
func waitUntil(timeout: Duration = .seconds(60), _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
        guard ContinuousClock.now < deadline else {
            Issue.record("Timed out waiting for condition")
            return
        }
        try await Task.sleep(for: .milliseconds(10))
    }
}
