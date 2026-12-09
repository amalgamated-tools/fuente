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
        // Servers from before record detail existed store the record but
        // drop its detail. Don't advance past it until the server can keep
        // it; an upgraded server fills the detail in when the batch is
        // resent.
        if batch.records.contains(where: \.hasDetail), !Self.acknowledgesDetail(reply) {
            throw ServerDestinationError.detailNotAcknowledged
        }
    }

    static func acknowledgesDetail(_ reply: String) -> Bool {
        struct Reply: Decodable {
            let detailVersion: Int
            enum CodingKeys: String, CodingKey { case detailVersion = "detail_version" }
        }
        guard let reply = try? JSONDecoder().decode(Reply.self, from: Data(reply.utf8)) else { return false }
        return reply.detailVersion >= 1
    }

    static func acknowledgesDeletions(_ reply: String) -> Bool {
        struct Reply: Decodable { let deleted: Int }
        return (try? JSONDecoder().decode(Reply.self, from: Data(reply.utf8))) != nil
    }
}
