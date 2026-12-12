//
//  SyncDestination.swift
//  Fuente
//
//  Where synced changes go. The sync engine hands each batch to a
//  destination and only advances its anchor once delivery succeeds, so a
//  destination must throw if it did not durably accept the batch.
//

import Foundation
import SwiftProtobuf

// One batch of changes for a single HealthKit sample type.
struct SyncBatch: Sendable {
    let typeIdentifier: String
    let records: [Health_HealthRecord]
    let deletedUUIDs: [String]
}

// A delivery failed with a transient error and is about to be resent.
struct RetryNotice: Equatable {
    // 1 for the first resend.
    let attempt: Int
    let maxAttempts: Int
    let delay: Duration
}

protocol SyncDestination {
    // Throws if the destination can't be used at all (e.g. it isn't
    // configured), before any HealthKit work starts.
    func prepare() throws
    func deliver(_ batch: SyncBatch) async throws
    // Same as deliver(_:), and calls onRetry before each resend, so the UI
    // can say why progress has stopped.
    func deliver(_ batch: SyncBatch, onRetry: @escaping (RetryNotice) -> Void) async throws
    // Whether the engine should tune the batch size to how fast deliveries
    // go. Worth it for a server, where each upload has a fixed round-trip
    // cost; a folder write has none, so folders keep the default size.
    var adaptsBatchSize: Bool { get }
}

extension SyncDestination {
    func prepare() throws {}

    var adaptsBatchSize: Bool { false }

    // Destinations that never retry ignore onRetry.
    func deliver(_ batch: SyncBatch, onRetry: @escaping (RetryNotice) -> Void) async throws {
        try await deliver(batch)
    }
}

enum ServerDestinationError: LocalizedError, Equatable {
    case deletionsNotAcknowledged
    case detailNotAcknowledged

    var errorDescription: String? {
        switch self {
        case .deletionsNotAcknowledged:
            return "Server didn't confirm deletions. Update the Fuente server and sync again."
        case .detailNotAcknowledged:
            return "Server can't store this data yet. Update the Fuente server and sync again."
        }
    }
}

// The destination stayed unreachable after every retry. The engine stops the
// sync instead of failing each remaining type the same way.
struct DestinationUnavailableError: LocalizedError {
    let underlying: Error

    var errorDescription: String? {
        underlying.localizedDescription
    }
}

// Sends each batch to the Fuente backend as a HealthExportPayload.
struct ServerDestination: SyncDestination {
    let client: any ExportClientProtocol
    var userID: String = Bundle.main.bundleIdentifier ?? "unknown"
    // Well under the server's 64 MiB body limit. One batch of long workout
    // routes can pass it, at about 90 bytes for each GPS point.
    var maxUploadBytes = 16 << 20
    // Waits before each resend of a batch that failed with a transient
    // error, about a minute in all. A small database restarting under the
    // first full sync was back within about ten seconds.
    var retryDelays: [Duration] = [.seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30)]
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    var adaptsBatchSize: Bool { true }

    func prepare() throws {
        try client.validateConfig()
    }

    func deliver(_ batch: SyncBatch) async throws {
        try await deliver(batch, onRetry: { _ in })
    }

    func deliver(_ batch: SyncBatch, onRetry: @escaping (RetryNotice) -> Void) async throws {
        var payload = Health_HealthExportPayload()
        payload.userID = userID
        payload.records = batch.records
        payload.deletedUuids = batch.deletedUUIDs
        let data = try payload.serializedData()

        // Split an oversized batch in half until each part fits. The engine
        // saves the anchor only after deliver returns, so a failed part
        // means the whole batch is sent again; the server skips the parts
        // it already stored. A single record over the limit is sent as is.
        // Deletions go with the last part: the server inserts before it
        // deletes, so a deletion sent earlier would be undone by a later
        // part that still carries the deleted record.
        if data.count > maxUploadBytes, batch.records.count > 1 {
            let half = batch.records.count / 2
            try await deliver(SyncBatch(
                typeIdentifier: batch.typeIdentifier,
                records: Array(batch.records[..<half]),
                deletedUUIDs: []
            ), onRetry: onRetry)
            try await deliver(SyncBatch(
                typeIdentifier: batch.typeIdentifier,
                records: Array(batch.records[half...]),
                deletedUUIDs: batch.deletedUUIDs
            ), onRetry: onRetry)
            return
        }

        let reply = try await uploadWithRetries(data, onRetry: onRetry)

        // Servers from before deleted_uuids existed reply 200 and silently
        // ignore deletions. Accepting that would advance the anchor past
        // deletions that never happened, so require the server to report a
        // deleted count. Zero is valid: a resent batch deletes nothing.
        if !batch.deletedUUIDs.isEmpty, !Self.acknowledgesDeletions(reply) {
            throw ServerDestinationError.deletionsNotAcknowledged
        }
        // Servers from before record detail existed store the record but
        // drop its detail. Don't advance past it until the server can keep
        // it; an upgraded server fills the detail in when the batch is
        // resent.
        let required = batch.records.map(Self.requiredDetailVersion).max() ?? 0
        if required > 0, Self.detailVersion(in: reply) < required {
            throw ServerDestinationError.detailNotAcknowledged
        }
    }

    // Resends the same payload after a transient failure. Once the retries
    // run out, throws DestinationUnavailableError so the sync stops.
    private func uploadWithRetries(_ data: Data, onRetry: (RetryNotice) -> Void) async throws -> String {
        var attempt = 0
        while true {
            do {
                return try await client.upload(data)
            } catch {
                guard isTransientUploadError(error) else { throw error }
                guard attempt < retryDelays.count else {
                    throw DestinationUnavailableError(underlying: error)
                }
                onRetry(RetryNotice(attempt: attempt + 1, maxAttempts: retryDelays.count, delay: retryDelays[attempt]))
                try await sleep(retryDelays[attempt])
                attempt += 1
            }
        }
    }

    // The server detail_version that first stored each kind. A server
    // without a kind in its generated code drops it while still replying
    // with its older version, so each kind needs its own minimum.
    static func requiredDetailVersion(_ record: Health_HealthRecord) -> Int {
        switch record.detail.kind {
        case nil: 0
        case .bloodPressure, .electrocardiogram, .audiogram, .stateOfMind, .profile: 1
        case .workoutRoute, .medicationDose: 2
        }
    }

    // 0 when the reply has no detail_version, from a server before detail.
    static func detailVersion(in reply: String) -> Int {
        struct Reply: Decodable {
            let detailVersion: Int
            enum CodingKeys: String, CodingKey { case detailVersion = "detail_version" }
        }
        return (try? JSONDecoder().decode(Reply.self, from: Data(reply.utf8)))?.detailVersion ?? 0
    }

    static func acknowledgesDeletions(_ reply: String) -> Bool {
        struct Reply: Decodable { let deleted: Int }
        return (try? JSONDecoder().decode(Reply.self, from: Data(reply.utf8))) != nil
    }
}
