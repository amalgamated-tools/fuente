//
//  SyncHistory.swift
//  Fuente
//
//  Keeps the last few sync results on the device, so "why didn't last
//  night's sync work?" has an answer after the status line has moved on.
//  Holds counts, type names and error messages only, never health data.
//

import Combine
import Foundation
import OSLog

nonisolated struct SyncHistoryEntry: Codable, Equatable, Identifiable {
    enum Outcome: String, Codable {
        case completed
        // Finished, but some types failed. They're retried next sync.
        case completedWithFailures
        case pausedForLock
        case pausedForUnavailable
        case cancelled
        // Stopped before sending anything, such as no server address or
        // Health access failing.
        case didNotStart
    }

    var id = UUID()
    var startedAt: Date
    var finishedAt: Date
    var destination: String
    var outcome: Outcome
    var recordsSent = 0
    var deletionsSent = 0
    var recoveredOutages = 0
    var failedTypes: [String] = []
    var failureReasons: [String] = []
    // What the status line said when the sync ended.
    var message: String

    var duration: TimeInterval { finishedAt.timeIntervalSince(startedAt) }
}

@MainActor
final class SyncHistory: ObservableObject {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.fuente", category: "History")

    static let limit = 20

    nonisolated static var defaultFileURL: URL {
        URL.applicationSupportDirectory
            .appending(path: "Fuente", directoryHint: .isDirectory)
            .appending(path: "sync-history.json")
    }

    // Newest first.
    @Published private(set) var entries: [SyncHistoryEntry]

    // nil keeps the history in memory only, for tests and previews.
    private let fileURL: URL?

    init(fileURL: URL? = SyncHistory.defaultFileURL) {
        self.fileURL = fileURL
        if let fileURL,
           let data = try? Data(contentsOf: fileURL),
           let decoded = try? Self.decoder.decode([SyncHistoryEntry].self, from: data) {
            self.entries = decoded
        } else {
            self.entries = []
        }
    }

    func record(_ entry: SyncHistoryEntry) {
        entries.insert(entry, at: 0)
        if entries.count > Self.limit {
            entries.removeLast(entries.count - Self.limit)
        }
        persist()
    }

    func clear() {
        entries = []
        persist()
    }

    // Losing the history isn't worth failing a sync over, so write errors
    // are only logged.
    private func persist() {
        guard let fileURL else { return }
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Self.encoder.encode(entries).write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            Self.logger.error("Failed to save sync history: \(error.localizedDescription, privacy: .public)")
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        // Milliseconds, so durations survive a relaunch unrounded.
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }()
}
