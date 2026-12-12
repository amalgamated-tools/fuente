//
//  SyncHistoryView.swift
//  Fuente
//
//  The last few syncs, newest first, from Settings.
//

import SwiftUI

struct SyncHistoryView: View {
    @ObservedObject var history: SyncHistory

    var body: some View {
        List {
            if history.entries.isEmpty {
                Text("No syncs yet.")
                    .foregroundStyle(.secondary)
            }
            ForEach(history.entries) { entry in
                SyncHistoryRow(entry: entry)
            }
        }
        .navigationTitle("Sync History")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SyncHistoryRow: View {
    let entry: SyncHistoryEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(Self.title(for: entry.outcome))
                    .font(.headline)
                Spacer()
                Text(entry.startedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Text(Self.detail(for: entry))
                .font(.footnote)
                .foregroundStyle(.secondary)
            ForEach(entry.failureReasons, id: \.self) { reason in
                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 2)
    }

    static func title(for outcome: SyncHistoryEntry.Outcome) -> String {
        switch outcome {
        case .completed: "✅ Synced"
        case .completedWithFailures: "⚠️ Synced with errors"
        case .pausedForLock: "⏸️ Paused: phone locked"
        case .pausedForUnavailable: "⏸️ Paused: server unreachable"
        case .cancelled: "Cancelled"
        case .didNotStart: "❌ Didn't start"
        }
    }

    static func detail(for entry: SyncHistoryEntry) -> String {
        let destination = entry.destination == DestinationKind.folder.rawValue ? "folder" : "server"
        var parts = ["\(entry.recordsSent) sent"]
        if entry.deletionsSent > 0 { parts.append("\(entry.deletionsSent) deleted") }
        parts.append("to \(destination)")
        parts.append(Duration.seconds(entry.duration.rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow)))
        var detail = parts.joined(separator: " · ")
        if entry.recoveredOutages > 0 {
            detail += "\nServer dropped out \(entry.recoveredOutages) time\(entry.recoveredOutages == 1 ? "" : "s"), recovered."
        }
        if !entry.failedTypes.isEmpty {
            detail += "\nFailed: \(entry.failedTypes.joined(separator: ", "))"
        }
        return detail
    }
}
