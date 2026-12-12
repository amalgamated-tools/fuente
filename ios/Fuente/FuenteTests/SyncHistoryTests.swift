//
//  SyncHistoryTests.swift
//  FuenteTests
//
//  Covers the on-device sync history, what the view model records in it,
//  and the diagnostics report built from it.
//

import Foundation
import HealthKit
import Testing
@testable import Fuente

@MainActor
struct SyncHistoryTests {

    private func entry(_ outcome: SyncHistoryEntry.Outcome = .completed, sent: Int = 0) -> SyncHistoryEntry {
        SyncHistoryEntry(
            startedAt: Date(timeIntervalSince1970: 1_000),
            finishedAt: Date(timeIntervalSince1970: 1_090),
            destination: "server",
            outcome: outcome,
            recordsSent: sent,
            message: "✅ Synced \(sent) new."
        )
    }

    private func tempFile() -> URL {
        FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
            .appending(path: "sync-history.json")
    }

    @Test func keepsNewestFirstAndDropsTheOldest() {
        let history = SyncHistory(fileURL: nil)

        for sent in 1...(SyncHistory.limit + 5) {
            history.record(entry(sent: sent))
        }

        #expect(history.entries.count == SyncHistory.limit)
        #expect(history.entries.first?.recordsSent == SyncHistory.limit + 5)
        #expect(history.entries.last?.recordsSent == 6)
    }

    @Test func survivesARelaunch() {
        let file = tempFile()
        let first = SyncHistory(fileURL: file)
        first.record(entry(sent: 3))
        first.record(entry(.pausedForLock, sent: 7))

        let reopened = SyncHistory(fileURL: file)

        #expect(reopened.entries == first.entries)
        #expect(reopened.entries.map(\.outcome) == [.pausedForLock, .completed])
    }

    @Test func durationSurvivesARelaunchUnrounded() {
        let file = tempFile()
        var timed = entry()
        timed.startedAt = Date(timeIntervalSince1970: 1_000.9)
        timed.finishedAt = Date(timeIntervalSince1970: 1_001.1)
        SyncHistory(fileURL: file).record(timed)

        let reopened = SyncHistory(fileURL: file).entries.first

        #expect(abs((reopened?.duration ?? 0) - 0.2) < 0.001)
    }

    @Test func clearEmptiesTheSavedFile() {
        let file = tempFile()
        let history = SyncHistory(fileURL: file)
        history.record(entry())

        history.clear()

        #expect(SyncHistory(fileURL: file).entries.isEmpty)
    }

    @Test func unreadableFileStartsEmpty() throws {
        let file = tempFile()
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: file)

        #expect(SyncHistory(fileURL: file).entries.isEmpty)
    }

    // MARK: - What a sync records

    private func makeViewModel(
        healthKit: ScriptedHealthKit = ScriptedHealthKit(),
        destination: RecordingDestination = RecordingDestination()
    ) -> ExportViewModel {
        ExportViewModel(
            healthKit: healthKit,
            anchors: InMemoryAnchorStore(),
            destination: destination,
            history: SyncHistory(fileURL: nil),
            batchSize: 10
        )
    }

    @Test func finishedSyncIsRecorded() async {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample()), .add(heartRateSample())], to: heartRateType)
        let viewModel = makeViewModel(healthKit: hk)

        _ = await viewModel.sync(generation: 0)

        let recorded = try? #require(viewModel.history.entries.first)
        #expect(viewModel.history.entries.count == 1)
        #expect(recorded?.outcome == .completed)
        #expect(recorded?.recordsSent == 2)
        #expect(recorded?.destination == viewModel.destinationSettings.kind.rawValue)
        #expect(recorded?.message == "✅ Synced 2 new.")
    }

    @Test func syncThatCouldNotStartIsRecordedWithItsReason() async {
        let destination = RecordingDestination()
        destination.prepareError = ServerSettingsError.notConfigured
        let viewModel = makeViewModel(destination: destination)

        _ = await viewModel.sync(generation: 0)

        #expect(viewModel.history.entries.map(\.outcome) == [.didNotStart])
        #expect(viewModel.history.entries.first?.failureReasons == ["Set your server address in Settings."])
    }

    @Test func supersededSyncIsNotRecorded() async {
        let viewModel = makeViewModel()

        _ = await viewModel.sync(generation: 1)

        #expect(viewModel.history.entries.isEmpty)
    }

    @Test func cancelledSyncIsRecordedOnce() async {
        let hk = ScriptedHealthKit()
        hk.append([.add(heartRateSample())], to: heartRateType)
        let viewModel = makeViewModel(healthKit: hk)

        let task = Task { await viewModel.sync(generation: 0) }
        task.cancel()
        let summary = await task.value

        #expect(summary == nil)
        #expect(viewModel.isExporting == false)
        #expect(viewModel.statusMessage == "Export cancelled.")
        #expect(viewModel.history.entries.map(\.outcome) == [.cancelled])
    }

    @Test func authorizationCancelledIsRecordedAsCancelled() async {
        let hk = ScriptedHealthKit()
        hk.authorizationError = CancellationError()
        let viewModel = makeViewModel(healthKit: hk)

        _ = await viewModel.sync(generation: 0)

        #expect(viewModel.statusMessage == "Export cancelled.")
        #expect(viewModel.history.entries.map(\.outcome) == [.cancelled])
    }

    @Test func outcomeFollowsTheSummary() {
        func outcome(_ summary: SyncSummary) -> SyncHistoryEntry.Outcome {
            ExportViewModel.historyEntry(for: summary, startedAt: Date(), destination: "server", message: "").outcome
        }

        #expect(outcome(SyncSummary(recordsSent: 5)) == .completed)
        #expect(outcome(SyncSummary(failedTypes: [heartRateType.identifier])) == .completedWithFailures)
        #expect(outcome(SyncSummary(pausedForLock: true)) == .pausedForLock)
        #expect(outcome(SyncSummary(failedTypes: ["x"], pausedForUnavailable: true)) == .pausedForUnavailable)
        #expect(outcome(SyncSummary(cancelled: true)) == .cancelled)
    }

    @Test func historyUsesShortTypeNames() {
        let recorded = ExportViewModel.historyEntry(
            for: SyncSummary(failedTypes: [heartRateType.identifier]),
            startedAt: Date(), destination: "server", message: ""
        )

        #expect(recorded.failedTypes == ["HeartRate"])
    }

    // MARK: - Diagnostics report

    @Test func reportListsAppHistoryAndLog() {
        var failed = entry(.completedWithFailures, sent: 40)
        failed.failedTypes = ["HeartRate"]
        failed.failureReasons = ["Server rejected payload with status: 500"]
        failed.recoveredOutages = 2
        failed.message = "⚠️ Synced 40 new.\nThe server dropped out 2 times"

        let text = DiagnosticsReport.text(
            app: .init(version: "1.0", build: "9", system: "iOS 26.1", model: "iPhone15,2", destination: "server"),
            history: [failed],
            logs: [.init(date: Date(timeIntervalSince1970: 2_000), level: "error", category: "Sync", message: "Sync failed for HeartRate")]
        )

        #expect(text.contains("App: 1.0 (9)"))
        #expect(text.contains("System: iOS 26.1 on iPhone15,2"))
        #expect(text.contains("completedWithFailures after 90 s, to server"))
        #expect(text.contains("Sent 40 records, 0 deletions; server dropouts recovered: 2"))
        #expect(text.contains("Failed types: HeartRate"))
        #expect(text.contains("Reason: Server rejected payload with status: 500"))
        // Multi-line status messages stay on one line in the report.
        #expect(text.contains("Status: ⚠️ Synced 40 new. The server dropped out 2 times"))
        #expect(text.contains("[error] Sync: Sync failed for HeartRate"))
    }

    @Test func reportSaysWhenThereIsNothingToShow() {
        let text = DiagnosticsReport.text(
            app: .init(version: "1.0", build: "9", system: "iOS", model: "x", destination: "folder"),
            history: [],
            logs: []
        )

        #expect(text.contains("No syncs recorded."))
        #expect(text.contains("No log lines."))
    }

    @Test func reportKeepsOnlyTheNewestLogLines() {
        let logs = (0..<(DiagnosticsReport.logLimit + 10)).map {
            DiagnosticsReport.LogLine(date: Date(), level: "info", category: "Sync", message: "line \($0)")
        }

        let text = DiagnosticsReport.text(
            app: .init(version: "1", build: "1", system: "iOS", model: "x", destination: "server"),
            history: [],
            logs: logs
        )

        #expect(!text.contains("line 9\n"))
        #expect(text.contains("line 10\n"))
        #expect(text.contains("line \(DiagnosticsReport.logLimit + 9)\n"))
    }

    @Test func rowDetailPutsEachFactOnItsOwnLine() {
        var row = entry(sent: 5_987_269)
        row.deletionsSent = 1_500
        row.recoveredOutages = 3
        row.failedTypes = ["HeartRate"]

        #expect(SyncHistoryRow.detailLines(for: row) == [
            "\(ExportViewModel.count(5_987_269)) sent · \(ExportViewModel.count(1_500)) deleted · to server · "
                + SyncHistoryRow.duration(90),
            "Server dropped out 3 times, recovered.",
            "Failed: HeartRate",
        ])
    }
}
