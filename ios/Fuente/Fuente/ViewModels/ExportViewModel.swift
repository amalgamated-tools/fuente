//
//  ExportViewModel.swift
//  Fuente
//
//  UI-facing orchestrator: owns published state for the export screen and
//  drives SyncEngine, which does the incremental HealthKit export. Contains
//  no HealthKit queries or networking of its own.
//

import Combine
import Foundation
import HealthKit
import OSLog
import UIKit

@MainActor
final class ExportViewModel: ObservableObject {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.fuente", category: "Export")

    @Published var isAuthorized = false
    @Published var isExporting = false
    @Published var statusMessage = "Ready"
    @Published var exportProgress: Double = 0.0 // Tracks between 0.0 and 1.0
    // Mirrors hasCompletedFullSync, so background delivery can turn on
    // after the first full sync and off after a reset.
    @Published private(set) var fullSyncDone = false
    // Fires when a sync sends everything with no failures.
    let syncCompleted = PassthroughSubject<Void, Never>()

    let healthKit: any HealthKitServiceProtocol
    let anchors: any AnchorStore
    let engine: SyncEngine
    let settings: ServerSettings
    let destinationSettings: DestinationSettings
    let history: SyncHistory

    // The one the app uses, shared by the screen and the Shortcuts action
    // so they never sync at the same time.
    static let shared = ExportViewModel()

    // Holds the in-flight sync so it can be cancelled from the UI.
    private var exportTask: Task<SyncSummary?, Never>?
    private var exportGeneration: UInt64 = 0

    // Checks the saved server address and token. Injected for tests.
    let pingServer: () async throws -> Void
    private var connectionCheck: Task<Void, Never>?

    // A parameterless initializer (rather than default argument values, which
    // are evaluated in a nonisolated context) so the MainActor-isolated
    // dependencies can be constructed in the MainActor-isolated body.
    convenience init() {
        let settings = ServerSettings()
        let destinationSettings = DestinationSettings()
        self.init(
            healthKit: HealthKitService(),
            anchors: FileAnchorStore(),
            destination: SelectedDestination(
                settings: destinationSettings,
                server: ServerDestination(client: ExportClient(config: { try settings.config() })),
                folder: FolderDestination(folder: { try destinationSettings.resolveFolder() })
            ),
            settings: settings,
            destinationSettings: destinationSettings,
            history: SyncHistory(),
            isDeviceLocked: { !UIApplication.shared.isProtectedDataAvailable },
            pingServer: { try await ExportClient(config: { try settings.config() }).ping() },
            upgradeDefaults: .standard
        )
    }

    init(
        healthKit: any HealthKitServiceProtocol,
        anchors: any AnchorStore,
        destination: any SyncDestination,
        settings: ServerSettings? = nil,
        destinationSettings: DestinationSettings? = nil,
        history: SyncHistory? = nil,
        batchSize: Int = SyncEngine.defaultBatchSize,
        isDeviceLocked: @escaping () -> Bool = { false },
        pingServer: @escaping () async throws -> Void = {},
        upgradeDefaults: UserDefaults? = nil
    ) {
        self.pingServer = pingServer
        self.healthKit = healthKit
        self.anchors = anchors
        self.settings = settings ?? ServerSettings()
        self.destinationSettings = destinationSettings ?? DestinationSettings()
        // In memory unless given one, so tests don't touch the real file.
        self.history = history ?? SyncHistory(fileURL: nil)
        self.engine = SyncEngine(
            healthKit: healthKit,
            anchors: anchors,
            destination: destination,
            batchSize: batchSize,
            isDeviceLocked: isDeviceLocked
        )
        if let upgradeDefaults { markUpgradedSyncAsDone(defaults: upgradeDefaults) }
        self.fullSyncDone = hasCompletedFullSync
    }

    private static let upgradeCheckedKey = "fullSyncUpgradeChecked"

    // 1.0 didn't save the full sync marker, so without this an upgrade
    // would keep background sync off until the next sync in the app.
    // Saved anchors mean 1.0 already sent the history, so they count as a
    // full sync. Runs once: later, anchors without the marker mean a first
    // sync that hasn't finished, which must not run in the background.
    private func markUpgradedSyncAsDone(defaults: UserDefaults) {
        guard !defaults.bool(forKey: Self.upgradeCheckedKey) else { return }
        guard !hasCompletedFullSync,
              healthKit.typesToSync.contains(where: { anchors.anchor(for: $0.identifier) != nil })
        else {
            defaults.set(true, forKey: Self.upgradeCheckedKey)
            return
        }
        do {
            try anchors.saveSnapshot(Data([1]), for: Self.fullSyncKey)
            defaults.set(true, forKey: Self.upgradeCheckedKey)
            Self.logger.notice("Counted the sync history from an earlier version as a full sync")
        } catch {
            // Not marked as checked, so the next launch tries again.
            Self.logger.error("Couldn't save full sync marker on upgrade: \(error.localizedDescription, privacy: .public)")
        }
    }

    func requestAuthorization() async {
        do {
            try await healthKit.requestAuthorization()
            self.isAuthorized = true
            self.statusMessage = "Authorized successfully."
        } catch let error as HealthKitServiceError {
            self.statusMessage = error.localizedDescription
        } catch {
            self.statusMessage = "Authorization failed: \(error.localizedDescription)"
        }
        // The picker is asked for only after the button has gone: on a
        // fresh install iOS can drop it while the Health sheet is still
        // closing, and waiting on it left the button stuck.
        if isAuthorized {
            // Gives the Health sheet time to finish closing first.
            try? await Task.sleep(for: .seconds(1))
            await healthKit.requestMedicationAuthorization()
        }
    }

    // On launch, skips the permissions button when the Health sheet was
    // already answered. Also offers the medication picker in case iOS
    // dropped it the first time; it returns at once if already shown.
    func restoreAuthorization() async {
        guard !isAuthorized, await !healthKit.needsAuthorizationRequest() else { return }
        isAuthorized = true
        await healthKit.requestMedicationAuthorization()
    }

    #if DEBUG
    func seedSampleData() async {
        guard let service = healthKit as? HealthKitService else { return }
        do {
            let count = try await service.seedSampleData()
            self.statusMessage = "✅ Seeded \(count) sample records."
        } catch let error as HealthKitServiceError {
            self.statusMessage = error.localizedDescription
        } catch {
            self.statusMessage = "Seeding failed: \(error.localizedDescription)"
        }
    }
    #endif

    // Kicks off a sync, retaining the Task so it can be cancelled. A
    // cancelled sync may still be finishing an upload; the new sync waits for
    // it so the server applies batches in order. The task's value is nil if
    // the sync didn't run to the end. `inBackground` is for a sync nobody
    // is watching, started by Shortcuts or new Health data.
    @discardableResult
    func startExport(inBackground: Bool = false, recordIfEmpty: Bool = true) -> Task<SyncSummary?, Never> {
        let previous = exportTask
        previous?.cancel()
        exportGeneration &+= 1
        let generation = exportGeneration
        let task = Task { [weak self] () -> SyncSummary? in
            _ = await previous?.value
            let summary = await self?.sync(
                generation: generation, inBackground: inBackground, recordIfEmpty: recordIfEmpty
            )
            if self?.exportGeneration == generation {
                self?.exportTask = nil
            }
            return summary
        }
        exportTask = task
        return task
    }

    // Whether a sync has reached the end since the destination was last
    // set or reset. Kept with the anchors, so anything that resets them
    // clears this too.
    var hasCompletedFullSync: Bool {
        anchors.snapshot(for: Self.fullSyncKey) != nil
    }

    private static let fullSyncKey = "fullSyncCompleted"

    // A sync started without the app on screen, by the Shortcuts action.
    // It only sends what changed since the last sync, so it never starts
    // the first full export: that can take minutes, more than iOS gives an
    // app in the background. It never interrupts a sync already running.
    // `recordIfEmpty` false leaves a sync that sent nothing out of Sync
    // History: iOS reports every type each time the app opens, so leaving
    // the app often finds nothing new.
    func syncInBackground(recordIfEmpty: Bool = true) async -> BackgroundSyncResult {
        guard exportTask == nil, !isExporting else { return .alreadySyncing }
        // Health data can't be read while locked. Not an error: the next
        // run catches up.
        if engine.isDeviceLocked() { return .locked }
        // The permissions sheet can only be shown with the app open.
        if await healthKit.needsAuthorizationRequest() { return .needsPermission }
        guard hasCompletedFullSync else { return .needsFirstSync }
        guard exportTask == nil, !isExporting else { return .alreadySyncing }
        do {
            try engine.destination.prepare()
        } catch {
            return .didNotStart(error.localizedDescription)
        }
        // Cancelling the caller, for example when background time runs
        // out, stops only this sync, never one the app started.
        guard !Task.isCancelled else { return .stopped("Stopped before it started.") }
        let task = startExport(inBackground: true, recordIfEmpty: recordIfEmpty)
        let summary = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard let summary else { return .stopped(statusMessage) }
        // Locked before anything was sent: the same as locked at the start.
        if Self.lockedBeforeSending(summary) { return .locked }
        return .synced(summary, message: statusMessage)
    }

    // Returns once no sync is running, or when the caller is cancelled.
    func waitUntilIdle() async {
        while exportTask != nil || isExporting {
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return
            }
        }
    }

    // Cancels an in-flight sync and resets UI state immediately. Batches
    // already delivered stay synced; the next sync resumes from there.
    func cancelExport() {
        exportTask?.cancel()
        self.isExporting = false
        self.exportProgress = 0.0
        self.statusMessage = "Export cancelled."
    }

    // Saves where syncs go. Anchors record what the current destination has
    // received, so switching destinations, servers, or folders resets them
    // and the next sync sends the full history to the new place. Re-sending
    // to the same server under a new address is harmless: it skips UUIDs it
    // already has.
    //
    // `folderBookmark` is a newly picked folder, or nil to keep the saved
    // one. Returns whether the destination changed.
    @discardableResult
    func saveSettings(
        kind: DestinationKind,
        folderBookmark: Data?,
        serverURL: String,
        token: String?
    ) throws -> Bool {
        guard !isExporting else { return false }
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let newURL = trimmed.isEmpty ? nil : try ServerSettings.validatedURL(trimmed)
        let newBookmark = folderBookmark ?? destinationSettings.folderBookmark
        if kind == .folder, newBookmark == nil {
            throw FolderDestinationError.noFolder
        }

        let oldKind = destinationSettings.kind
        let changed: Bool
        switch kind {
        case .server:
            changed = oldKind != .server || newURL != (try? settings.config().serverURL)
        case .folder:
            changed = oldKind != .folder
                || !DestinationSettings.sameFolder(newBookmark, destinationSettings.folderBookmark)
        }

        var changeNote: String?
        if changed {
            try anchors.reset()
            fullSyncDone = false
            let note = kind == oldKind && kind == .server
                ? "Server changed. Next sync will send your full history."
                : "Destination changed. Next sync will send your full history."
            changeNote = note
            self.statusMessage = note
        }
        try settings.save(serverURL: trimmed, token: token)
        destinationSettings.save(kind: kind, folderBookmark: folderBookmark)
        if kind == .server, newURL != nil {
            checkConnection(note: changeNote)
        }
        return changed
    }

    // Pings the saved server and reports the result in the status line. The
    // settings stay saved either way, so setup works while the server is
    // briefly down. A newer check or a sync replaces an older result.
    // `note` is kept after the result, such as the reminder that a new
    // server gets the full history.
    func checkConnection(note: String? = nil) {
        connectionCheck?.cancel()
        let suffix = note.map { " " + $0 } ?? ""
        statusMessage = "Checking connection…" + suffix
        let ping = pingServer
        connectionCheck = Task { [weak self] in
            let result: ConnectionCheck
            do {
                try await ping()
                result = .connected
            } catch {
                result = ConnectionCheck(error: error)
            }
            guard let self, !Task.isCancelled, !self.isExporting else { return }
            self.statusMessage = result.message + suffix
        }
    }

    // Waits for the latest connection check. For tests.
    func waitForConnectionCheck() async {
        await connectionCheck?.value
    }

    // Saves server settings and makes the server the destination.
    @discardableResult
    func saveServerSettings(serverURL: String, token: String?) throws -> Bool {
        try saveSettings(kind: .server, folderBookmark: nil, serverURL: serverURL, token: token)
    }

    // The address a setup link would replace, or nil when the link points at
    // the server that's already configured (or none is).
    func serverReplaced(by link: SetupLink) -> String? {
        guard destinationSettings.kind == .server,
              let current = try? settings.config().serverURL,
              current != link.serverURL else { return nil }
        return settings.serverURLString
    }

    // Applies a setup link the user has confirmed. Goes through the same path
    // as the Settings screen, so a new server resets sync progress.
    func applySetupLink(_ link: SetupLink) throws {
        // saveServerSettings quietly does nothing mid-sync; say so instead.
        guard !isExporting else { throw SetupLinkError.syncInProgress }
        try saveServerSettings(serverURL: link.serverURLString, token: link.token)
    }

    // Forgets sync progress so the next sync re-exports the full history.
    func resetSyncState() {
        guard !isExporting else { return }
        do {
            try anchors.reset()
            fullSyncDone = false
            self.statusMessage = "Next sync will re-export everything."
        } catch {
            Self.logger.error("Failed to reset anchors: \(error.localizedDescription, privacy: .public)")
            self.statusMessage = "❌ Couldn't reset sync state: \(error.localizedDescription)"
        }
    }

    // Returns nil if a newer sync superseded this one before it finished.
    func sync(generation: UInt64, inBackground: Bool = false, recordIfEmpty: Bool = true) async -> SyncSummary? {
        guard exportGeneration == generation else { return nil }
        let startedAt = Date()
        let statusBefore = statusMessage
        let destination = destinationSettings.kind.rawValue

        // Catch a missing server address once, rather than as the same
        // failure repeated for every type.
        do {
            try engine.destination.prepare()
        } catch {
            self.statusMessage = "❌ \(error.localizedDescription)"
            recordDidNotStart(startedAt: startedAt, destination: destination, reason: error.localizedDescription)
            return nil
        }

        self.isExporting = true
        self.exportProgress = 0.0

        // Re-request authorization before every sync. HealthKit only
        // presents UI for types whose status is still "not determined" (e.g.
        // types added to typesToRead after the user first granted access) and
        // returns immediately otherwise — without this, queries for those
        // types fail with "Authorization not determined".
        do {
            try await healthKit.requestAuthorization()
        } catch {
            guard exportGeneration == generation else { return nil }
            if error is CancellationError || Task.isCancelled {
                return cancelIfOwned(generation: generation, startedAt: startedAt, destination: destination)
            }
            self.isExporting = false
            self.statusMessage = "Export aborted — authorization failed: \(error.localizedDescription)"
            Self.logger.error("Authorization failed before export: \(error.localizedDescription, privacy: .public)")
            recordDidNotStart(startedAt: startedAt, destination: destination, reason: error.localizedDescription)
            return nil
        }
        guard exportGeneration == generation, !Task.isCancelled else {
            return cancelIfOwned(generation: generation, startedAt: startedAt, destination: destination)
        }

        let types = healthKit.typesToSync
        Self.logger.notice("Sync started: \(types.count) types to \(destination, privacy: .public)")
        let summary = await engine.sync(types: types) { [weak self] progress in
            // A cancelled sync keeps retrying its in-flight upload; don't let
            // that overwrite "Export cancelled."
            guard let self, self.exportGeneration == generation, self.isExporting else { return }
            self.exportProgress = progress.totalTypes == 0
                ? 1.0
                : Double(progress.completedTypes) / Double(progress.totalTypes)
            self.statusMessage = Self.progressMessage(for: progress)
        }

        guard exportGeneration == generation else {
            Self.logger.notice("Sync superseded by a newer sync: \(summary.recordsSent) sent")
            return nil
        }
        if summary.cancelled {
            return cancelIfOwned(
                generation: generation, startedAt: startedAt, destination: destination, summary: summary
            )
        }

        // Health data becomes unreadable a few seconds after the phone
        // locks, so a background sync can pass the check at its start and
        // then pause. With nothing sent, that's no more worth recording
        // than a run that started locked: an automation at bedtime would
        // fill Sync History with them.
        if inBackground, Self.lockedBeforeSending(summary) {
            self.isExporting = false
            self.exportProgress = 0.0
            self.statusMessage = statusBefore
            Self.logger.notice("Background sync paused for lock before sending anything; not recorded")
            return summary
        }

        self.isExporting = false
        self.exportProgress = 1.0
        self.statusMessage = Self.message(for: summary, inBackground: inBackground)
        Self.logger.notice(
            "Sync ended: \(summary.recordsSent) sent, \(summary.deletionsSent) deleted, \(summary.failedTypes.count) types failed, \(summary.recoveredOutages) outages recovered, paused for lock: \(summary.pausedForLock), paused for server: \(summary.pausedForUnavailable)"
        )
        let entry = Self.historyEntry(
            for: summary, startedAt: startedAt, destination: destination, message: statusMessage
        )
        if !recordIfEmpty, Self.sentNothing(entry) {
            self.statusMessage = statusBefore
            Self.logger.notice("Sync sent nothing; not recorded")
        } else {
            history.record(entry)
        }
        // Only a sync with no failures marks the full history as sent: a
        // type that failed may have no anchor yet, and a background sync
        // would then try to read its whole history. Once set, a later
        // failure leaves the marker alone.
        if entry.outcome == .completed {
            syncCompleted.send()
            do {
                try anchors.saveSnapshot(Data([1]), for: Self.fullSyncKey)
                fullSyncDone = true
            } catch {
                Self.logger.error("Couldn't save full sync marker: \(error.localizedDescription, privacy: .public)")
            }
        }
        return summary
    }

    static func historyEntry(
        for summary: SyncSummary,
        startedAt: Date,
        finishedAt: Date = Date(),
        destination: String,
        message: String
    ) -> SyncHistoryEntry {
        let outcome: SyncHistoryEntry.Outcome =
            if summary.cancelled { .cancelled }
            else if summary.pausedForLock { .pausedForLock }
            else if summary.pausedForUnavailable { .pausedForUnavailable }
            else if !summary.failedTypes.isEmpty { .completedWithFailures }
            else { .completed }
        return SyncHistoryEntry(
            startedAt: startedAt,
            finishedAt: finishedAt,
            destination: destination,
            outcome: outcome,
            recordsSent: summary.recordsSent,
            deletionsSent: summary.deletionsSent,
            recoveredOutages: summary.recoveredOutages,
            failedTypes: summary.failedTypes.map(friendlyName),
            failureReasons: summary.failureReasons,
            message: message
        )
    }

    private func recordDidNotStart(startedAt: Date, destination: String, reason: String) {
        history.record(SyncHistoryEntry(
            startedAt: startedAt,
            finishedAt: Date(),
            destination: destination,
            outcome: .didNotStart,
            failureReasons: [reason],
            message: statusMessage
        ))
    }

    // A count in the phone's number format, so 5987269 reads 5,987,269.
    static func count(_ value: Int, locale: Locale = .current) -> String {
        value.formatted(.number.locale(locale))
    }

    static func progressMessage(for progress: SyncProgress) -> String {
        let syncing = "Syncing \(friendlyName(progress.currentType))… \(count(progress.recordsSent)) sent"
        guard let retry = progress.retry else { return syncing }
        return syncing + "\nServer not responding. Trying again in \(retry.delay.components.seconds) s "
            + "(attempt \(retry.attempt) of \(retry.maxAttempts))…"
    }

    // Finished cleanly with nothing to send or recover.
    static func sentNothing(_ entry: SyncHistoryEntry) -> Bool {
        entry.outcome == .completed && entry.recordsSent == 0
            && entry.deletionsSent == 0 && entry.recoveredOutages == 0
    }

    static func lockedBeforeSending(_ summary: SyncSummary) -> Bool {
        summary.pausedForLock && summary.recordsSent == 0 && summary.deletionsSent == 0
    }

    // `inBackground` drops "Tap Sync", which only makes sense in the app.
    static func message(for summary: SyncSummary, inBackground: Bool = false) -> String {
        let message = baseMessage(for: summary, inBackground: inBackground)
        switch summary.recoveredOutages {
        case 0:
            return message
        case 1:
            return message + "\nThe server dropped out once; Fuente retried and nothing was lost."
        default:
            return message + "\nThe server dropped out \(summary.recoveredOutages) times; "
                + "Fuente retried and nothing was lost."
        }
    }

    private static func baseMessage(for summary: SyncSummary, inBackground: Bool) -> String {
        var counts: String
        if summary.recordsSent == 0 && summary.deletionsSent == 0 {
            counts = "no new changes"
        } else {
            counts = "\(count(summary.recordsSent)) new"
            if summary.deletionsSent > 0 {
                counts += ", \(count(summary.deletionsSent)) deleted"
            }
        }

        if summary.pausedForLock, inBackground {
            return "⏸️ Synced \(counts) before your iPhone locked. Fuente will send the rest next time."
        }
        if summary.pausedForLock {
            return "⏸️ Sync paused because your iPhone locked. Synced \(counts) so far. "
                + "Tap Sync to continue where it left off."
        }

        if summary.pausedForUnavailable {
            let reason = summary.failureReasons.first.map { " (\($0))" } ?? ""
            return "⏸️ Sync paused because the server isn't responding\(reason). "
                + "Synced \(counts) so far. Tap Sync to continue where it left off."
        }

        if summary.failedTypes.isEmpty {
            return summary.recordsSent == 0 && summary.deletionsSent == 0
                ? "✅ Up to date — \(counts)."
                : "✅ Synced \(counts)."
        }
        let failed = failedList(summary.failedTypes)
        let reasons = summary.failureReasons.isEmpty
            ? ""
            : " " + summary.failureReasons.joined(separator: " ")
        if summary.recordsSent == 0 && summary.deletionsSent == 0 {
            return "❌ Nothing synced. Failed: \(failed).\(reasons) They'll retry next sync."
        }
        return "⚠️ Synced \(counts). Failed: \(failed).\(reasons) They'll retry next sync."
    }

    // Names the first few failed types and counts the rest, so the reasons
    // after the list still fit on screen when many types fail.
    static let maxListedFailures = 5

    static func failedList(_ identifiers: [String]) -> String {
        let names = identifiers.prefix(maxListedFailures).map(friendlyName)
        let rest = identifiers.count - names.count
        return names.joined(separator: ", ") + (rest > 0 ? " and \(rest) more" : "")
    }

    // Shares the folder export's names, so every HealthKit prefix is
    // stripped, including HKDataTypeIdentifier (ECGs) and correlations.
    static func friendlyName(_ identifier: String) -> String {
        if identifier == HealthRecordDetail.profileType { return "Profile" }
        return FolderExportWriter.typeName(for: identifier)
    }

    private func cancelIfOwned(
        generation: UInt64,
        startedAt: Date,
        destination: String,
        summary: SyncSummary = SyncSummary(cancelled: true)
    ) -> SyncSummary? {
        guard exportGeneration == generation else { return nil }
        self.isExporting = false
        self.exportProgress = 0.0
        self.statusMessage = "Export cancelled."
        Self.logger.notice("Sync cancelled: \(summary.recordsSent) sent, \(summary.deletionsSent) deleted")
        history.record(Self.historyEntry(
            for: summary, startedAt: startedAt, destination: destination, message: statusMessage
        ))
        return nil
    }

    // The text behind Settings → Share Diagnostics.
    func diagnosticsText() async -> String {
        let app = DiagnosticsReport.AppInfo.current(destination: destinationSettings.kind)
        let entries = history.entries
        let logs = await Task.detached { DiagnosticsReport.currentProcessLogs() }.value
        return DiagnosticsReport.text(app: app, history: entries, logs: logs)
    }
}

// How a sync started from Shortcuts went.
enum BackgroundSyncResult: Equatable {
    // Ran to the end. `message` is what the status line says.
    case synced(SyncSummary, message: String)
    // The iPhone is locked, so Health data can't be read. Nothing was sent,
    // and nothing recorded in Sync History.
    case locked
    // Another sync is running. It may have read a type before it changed.
    case alreadySyncing
    // Health permissions haven't been granted yet.
    case needsPermission
    // The first full export hasn't finished yet.
    case needsFirstSync
    // Couldn't start, such as no server address. Carries the reason.
    case didNotStart(String)
    // Started, but was cancelled or replaced before the end.
    case stopped(String)
}

extension BackgroundSyncResult {
    // Whether the run read and sent every type, with nothing left over.
    var sentEverything: Bool {
        guard case let .synced(summary, _) = self else { return false }
        return !summary.cancelled && !summary.pausedForLock
            && !summary.pausedForUnavailable && summary.failedTypes.isEmpty
    }

    // For the system log: the outcome and counts, without messages or
    // error text that could name a server or folder.
    var logDescription: String {
        switch self {
        case let .synced(summary, _):
            "synced: \(summary.recordsSent) sent, \(summary.deletionsSent) deleted, \(summary.failedTypes.count) types failed"
        case .locked: "skipped, locked"
        case .alreadySyncing: "skipped, already syncing"
        case .needsPermission: "skipped, needs permission"
        case .needsFirstSync: "skipped, needs the first sync"
        case .didNotStart: "did not start"
        case .stopped: "stopped"
        }
    }
}
