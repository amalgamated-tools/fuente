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

protocol SyncDestination {
    // Throws if the destination can't be used at all (e.g. it isn't
    // configured), before any HealthKit work starts.
    func prepare() throws
    func deliver(_ batch: SyncBatch) async throws
}

extension SyncDestination {
    func prepare() throws {}
}

enum ServerDestinationError: LocalizedError, Equatable {
    case deletionsNotAcknowledged

    var errorDescription: String? {
        "Server didn't confirm deletions. Update the Fuente server and sync again."
    }
}

// Sends each batch to the Fuente backend as a HealthExportPayload.
struct ServerDestination: SyncDestination {
    let client: any ExportClientProtocol
    var userID: String = Bundle.main.bundleIdentifier ?? "unknown"

    func prepare() throws {
        try client.validateConfig()
    }

    func deliver(_ batch: SyncBatch) async throws {
        var payload = Health_HealthExportPayload()
        payload.userID = userID
        payload.records = batch.records
        payload.deletedUuids = batch.deletedUUIDs
        let reply = try await client.upload(try payload.serializedData())

        // Servers from before deleted_uuids existed reply 200 and silently
        // ignore deletions. Accepting that would advance the anchor past
        // deletions that never happened, so require the server to report a
        // deleted count. Zero is valid: a resent batch deletes nothing.
        if !batch.deletedUUIDs.isEmpty, !Self.acknowledgesDeletions(reply) {
            throw ServerDestinationError.deletionsNotAcknowledged
        }
    }

    static func acknowledgesDeletions(_ reply: String) -> Bool {
        struct Reply: Decodable { let deleted: Int }
        return (try? JSONDecoder().decode(Reply.self, from: Data(reply.utf8))) != nil
    }
}
