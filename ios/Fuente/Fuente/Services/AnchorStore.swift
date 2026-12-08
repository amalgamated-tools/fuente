//
//  AnchorStore.swift
//  Fuente
//
//  Persists one HealthKit query anchor per sample type, so each sync only
//  asks HealthKit for what changed since the last confirmed delivery.
//

import Foundation
import HealthKit
import OSLog

protocol AnchorStore {
    func anchor(for typeIdentifier: String) -> HKQueryAnchor?
    func save(_ anchor: HKQueryAnchor, for typeIdentifier: String) throws
    // Forgets every anchor, so the next sync re-exports the full history.
    func reset() throws
}

// Stores anchors as a single JSON file of archived HKQueryAnchor data keyed
// by sample type identifier.
final class FileAnchorStore: AnchorStore {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.fuente", category: "Anchors")

    let fileURL: URL
    private var anchors: [String: Data]

    static var defaultFileURL: URL {
        URL.applicationSupportDirectory
            .appending(path: "Fuente", directoryHint: .isDirectory)
            .appending(path: "anchors.json")
    }

    init(fileURL: URL = FileAnchorStore.defaultFileURL) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: Data].self, from: data) {
            self.anchors = decoded
        } else {
            self.anchors = [:]
        }
    }

    func anchor(for typeIdentifier: String) -> HKQueryAnchor? {
        guard let data = anchors[typeIdentifier] else { return nil }
        do {
            return try NSKeyedUnarchiver.unarchivedObject(ofClass: HKQueryAnchor.self, from: data)
        } catch {
            // An unreadable anchor means a full re-sync of this type, which is
            // safe because receivers dedupe on sample UUID.
            Self.logger.error("Discarding unreadable anchor for \(typeIdentifier, privacy: .public): \(error.localizedDescription)")
            return nil
        }
    }

    func save(_ anchor: HKQueryAnchor, for typeIdentifier: String) throws {
        anchors[typeIdentifier] = try NSKeyedArchiver.archivedData(withRootObject: anchor, requiringSecureCoding: true)
        try persist()
    }

    func reset() throws {
        anchors = [:]
        try persist()
    }

    private func persist() throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let data = try JSONEncoder().encode(anchors)
        // Readable after first unlock, so background syncs can use it while
        // the device is locked.
        try data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
