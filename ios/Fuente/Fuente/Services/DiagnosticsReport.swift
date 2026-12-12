//
//  DiagnosticsReport.swift
//  Fuente
//
//  A plain-text report the user can share when asking for help: app and iOS
//  versions, the sync history, and Fuente's own log lines from this launch.
//  Never includes health data or the API token. The server address and
//  folder name aren't added, though an error message can mention a URL
//  (such as a redirect). Nothing is sent anywhere unless the user shares it.
//

import CoreTransferable
import Foundation
import OSLog
import UIKit
import UniformTypeIdentifiers

// nonisolated so the log can be read off the main actor; the app target
// defaults everything else to MainActor.
nonisolated struct DiagnosticsReport {
    struct AppInfo {
        var version: String
        var build: String
        var system: String
        var model: String
        var destination: String

        @MainActor
        static func current(destination: DestinationKind) -> AppInfo {
            let info = Bundle.main.infoDictionary ?? [:]
            return AppInfo(
                version: info["CFBundleShortVersionString"] as? String ?? "?",
                build: info["CFBundleVersion"] as? String ?? "?",
                system: "\(UIDevice.current.systemName) \(UIDevice.current.systemVersion)",
                model: Self.hardwareModel(),
                destination: destination.rawValue
            )
        }

        // e.g. "iPhone15,2" rather than UIDevice's generic "iPhone".
        private static func hardwareModel() -> String {
            var system = utsname()
            uname(&system)
            return withUnsafeBytes(of: &system.machine) { buffer in
                String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
            }
        }
    }

    struct LogLine {
        var date: Date
        var level: String
        var category: String
        var message: String
    }

    // Log lines kept in a report, newest last. Enough for a sync or two
    // without making the report unwieldy.
    static let logLimit = 500

    static func text(
        app: AppInfo,
        history: [SyncHistoryEntry],
        logs: [LogLine],
        generatedAt: Date = Date()
    ) -> String {
        var lines = [
            "Fuente diagnostics",
            "Generated: \(timestamp(generatedAt))",
            "App: \(app.version) (\(app.build))",
            "System: \(app.system) on \(app.model)",
            "Syncs to: \(app.destination)",
            "",
            "== Sync history (newest first) ==",
        ]
        if history.isEmpty {
            lines.append("No syncs recorded.")
        }
        for entry in history {
            lines.append("")
            lines.append(contentsOf: describe(entry))
        }

        lines.append("")
        lines.append("== Log since the app was opened ==")
        if logs.isEmpty {
            lines.append("No log lines.")
        }
        for line in logs.suffix(logLimit) {
            lines.append("\(timestamp(line.date)) [\(line.level)] \(line.category): \(line.message)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func describe(_ entry: SyncHistoryEntry) -> [String] {
        var lines = [
            "\(timestamp(entry.startedAt)) — \(entry.outcome.rawValue) "
                + "after \(Int(entry.duration.rounded())) s, to \(entry.destination)",
            "  Sent \(entry.recordsSent) records, \(entry.deletionsSent) deletions; "
                + "server dropouts recovered: \(entry.recoveredOutages)",
        ]
        if !entry.failedTypes.isEmpty {
            lines.append("  Failed types: \(entry.failedTypes.joined(separator: ", "))")
        }
        for reason in entry.failureReasons {
            lines.append("  Reason: \(reason)")
        }
        lines.append("  Status: \(entry.message.replacingOccurrences(of: "\n", with: " "))")
        return lines
    }

    // Fuente's log lines from this launch. iOS only lets an app read its own
    // process's log, so lines from before the app was last opened are gone.
    // Reads newest first and stops at `limit`, so a long launch's log isn't
    // all loaded just to keep the end of it.
    static func currentProcessLogs(limit: Int = logLimit) -> [LogLine] {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else { return [] }
        let subsystem = Bundle.main.bundleIdentifier ?? "com.fuente"
        let predicate = NSPredicate(format: "subsystem == %@", subsystem)
        guard let entries = try? store.getEntries(with: .reverse, matching: predicate) else { return [] }
        var newestFirst: [LogLine] = []
        for case let entry as OSLogEntryLog in entries {
            newestFirst.append(LogLine(
                date: entry.date,
                level: levelName(entry.level),
                category: entry.category,
                message: entry.composedMessage
            ))
            if newestFirst.count >= limit { break }
        }
        return newestFirst.reversed()
    }

    private static func levelName(_ level: OSLogEntryLog.Level) -> String {
        switch level {
        case .debug: "debug"
        case .info: "info"
        case .notice: "notice"
        case .error: "error"
        case .fault: "fault"
        default: "log"
        }
    }

    private static func timestamp(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeZone(separator: .omitted))
    }
}

// Shared from Settings. Built only when the user picks somewhere to send it,
// so opening Settings doesn't read the log.
struct DiagnosticsFile: Transferable {
    let build: @Sendable () async -> String

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { file in
            Data(await file.build().utf8)
        }
        .suggestedFileName("Fuente diagnostics.txt")
    }
}
