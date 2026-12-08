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
        #expect(destination.batches.count == 2)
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

    @Test func messageWhenEveryTypeFailedSaysNothingSynced() {
        let summary = SyncSummary(failedTypes: [HKQuantityTypeIdentifier.stepCount.rawValue])

        #expect(ExportViewModel.message(for: summary)
            == "❌ Nothing synced. Failed: StepCount. They'll retry next sync.")
    }
}
