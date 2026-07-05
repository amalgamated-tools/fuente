//
//  ExportViewModelTests.swift
//  FuenteTests
//
//  Covers the UI-facing state of ExportViewModel that can be exercised
//  without a live HealthKit store or a running backend.
//

import Foundation
import Testing
@testable import Fuente

@MainActor
struct ExportViewModelTests {

    // A freshly created view model should advertise the "Ready" idle state.
    @Test func initialPublishedStateIsIdle() {
        let viewModel = ExportViewModel()

        #expect(viewModel.isAuthorized == false)
        #expect(viewModel.isExporting == false)
        #expect(viewModel.exportProgress == 0.0)
        #expect(viewModel.statusMessage == "Ready")
    }

    // Cancelling resets all transient export state.
    @Test func cancelExportResetsState() {
        let viewModel = ExportViewModel()

        viewModel.cancelExport()

        #expect(viewModel.isExporting == false)
        #expect(viewModel.exportProgress == 0.0)
        #expect(viewModel.statusMessage == "Export cancelled.")
    }
}
