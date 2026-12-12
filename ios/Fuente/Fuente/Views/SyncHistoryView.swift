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
            // One Text per line: a single Text with embedded line breaks
            // was wrapping its later lines at about half the row's width.
            ForEach(Self.detailLines(for: entry), id: \.self) { line in
                Text(line)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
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

    // Like "15m 50s", in the phone's language.
    static func duration(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds.rounded()).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow))
    }

    static func detailLines(for entry: SyncHistoryEntry) -> [String] {
        let destination = entry.destination == DestinationKind.folder.rawValue ? "folder" : "server"
        var parts = ["\(ExportViewModel.count(entry.recordsSent)) sent"]
        if entry.deletionsSent > 0 { parts.append("\(ExportViewModel.count(entry.deletionsSent)) deleted") }
        parts.append("to \(destination)")
        parts.append(duration(entry.duration))
        var lines = [parts.joined(separator: " · ")]
        if entry.recoveredOutages > 0 {
            // Short enough to fit one line; a longer version was split in two
            // by iOS's balanced line breaking.
            lines.append("Recovered from \(entry.recoveredOutages) server dropout\(entry.recoveredOutages == 1 ? "" : "s").")
        }
        if !entry.failedTypes.isEmpty {
            lines.append("Failed: \(entry.failedTypes.joined(separator: ", "))")
        }
        return lines
    }
}
