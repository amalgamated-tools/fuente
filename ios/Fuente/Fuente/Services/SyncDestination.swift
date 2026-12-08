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
    func deliver(_ batch: SyncBatch) async throws
}

// Sends each batch to the Fuente backend as a HealthExportPayload.
struct ServerDestination: SyncDestination {
    let client: any ExportClientProtocol
    var userID: String = Bundle.main.bundleIdentifier ?? "unknown"

    func deliver(_ batch: SyncBatch) async throws {
        var payload = Health_HealthExportPayload()
        payload.userID = userID
        payload.records = batch.records
        payload.deletedUuids = batch.deletedUUIDs
        _ = try await client.upload(try payload.serializedData())
    }
}
