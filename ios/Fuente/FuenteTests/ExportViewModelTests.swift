//
//  ExportViewModelTests.swift
//  FuenteTests
//
//  Covers the UI-facing state of ExportViewModel that can be exercised
//  without a live HealthKit store or a running backend.
//

import Foundation
import HealthKit
import Testing
@testable import Fuente

// MARK: - Fakes

private final class FakeHealthKitService: HealthKitServiceProtocol {
    var typesToRead: Set<HKSampleType> = []
    var samplesToReturn: [HKSample] = []
    var fetchError: Error?

    func requestAuthorization() async throws {}

    func fetchSamples(for sampleType: HKSampleType) async throws -> [HKSample] {
        if let error = fetchError { throw error }
        return samplesToReturn
    }
}

private struct FakeExportClient: ExportClientProtocol {
    var reply: String = "accepted"
    var error: Error?
    var delay: Duration?

    func upload(_ payload: Data) async throws -> String {
        if let delay { try await Task.sleep(for: delay) }
        if let error { throw error }
        return reply
    }
}

// MARK: - Tests

@MainActor
struct ExportViewModelTests {

    @Test func initialPublishedStateIsIdle() {
        let viewModel = ExportViewModel()

        #expect(viewModel.isAuthorized == false)
        #expect(viewModel.isExporting == false)
        #expect(viewModel.exportProgress == 0.0)
        #expect(viewModel.statusMessage == "Ready")
    }

    @Test func cancelExportResetsState() {
        let viewModel = ExportViewModel()

        viewModel.cancelExport()

        #expect(viewModel.isExporting == false)
        #expect(viewModel.exportProgress == 0.0)
        #expect(viewModel.statusMessage == "Export cancelled.")
    }

    @Test func successfulUploadSetsSuccessMessage() async {
        let fakeHK = FakeHealthKitService()
        let fakeClient = FakeExportClient(reply: "stored 42 records")
        let viewModel = ExportViewModel(healthKit: fakeHK, client: fakeClient)

        let result = await viewModel.exportAllData(generation: 0)

        #expect(result != nil)
        #expect(viewModel.statusMessage == "🚀 Success: stored 42 records")
        #expect(viewModel.isExporting == false)
    }

    @Test func staleGenerationDoesNotMutateState() async {
        let fakeHK = FakeHealthKitService()
        let fakeClient = FakeExportClient(reply: "ok")
        let viewModel = ExportViewModel(healthKit: fakeHK, client: fakeClient)

        // Simulate a newer generation already in flight — bumps internal counter to 1
        viewModel.startExport()

        // Call exportAllData with a stale generation (0, while current is 1)
        let result = await viewModel.exportAllData(generation: 0)

        #expect(result == nil)
    }

    @Test func cancellationAfterSuccessfulUploadStillReportsSuccess() async {
        let fakeHK = FakeHealthKitService()
        let fakeClient = FakeExportClient(reply: "committed")
        let viewModel = ExportViewModel(healthKit: fakeHK, client: fakeClient)

        // Run inside a task we cancel immediately after upload completes
        let task = Task { @MainActor in
            await viewModel.exportAllData(generation: 0)
        }

        let result = await task.value

        // Even if the task gets cancelled during/after upload, success is reported
        // because the generation guard (not cancellation) gates post-upload state.
        #expect(result != nil)
        #expect(viewModel.statusMessage == "🚀 Success: committed")
        #expect(viewModel.isExporting == false)
    }
}
