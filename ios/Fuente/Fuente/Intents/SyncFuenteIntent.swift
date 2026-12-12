//
//  SyncFuenteIntent.swift
//  Fuente
//
//  The "Sync Fuente" action for Shortcuts and Siri. With a personal
//  automation (for example every morning, or when the phone starts
//  charging) it gives a sync on a schedule, without opening the app.
//

import AppIntents

struct SyncFuenteIntent: AppIntent {
    static let title: LocalizedStringResource = "Sync Fuente"
    static let description = IntentDescription(
        "Sends new and deleted Health data to your Fuente folder or server, without opening the app. Run the first sync in the app."
    )
    static let supportedModes: IntentModes = .background

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Int> & ProvidesDialog {
        let model = ExportViewModel.shared
        let result = await withBackgroundTime(named: "Sync Fuente", onExpire: { model.cancelExport() }) {
            await model.syncInBackground()
        }
        switch result {
        case let .synced(summary, message):
            return .result(value: summary.recordsSent, dialog: "\(message)")
        case .locked:
            return .result(value: 0, dialog: "Skipped because your iPhone is locked. Fuente will catch up next time.")
        case .alreadySyncing:
            return .result(value: 0, dialog: "Fuente is already syncing.")
        case let .stopped(message):
            return .result(value: 0, dialog: "\(message)")
        case .needsPermission:
            throw SyncFuenteError.needsPermission
        case .needsFirstSync:
            throw SyncFuenteError.needsFirstSync
        case let .didNotStart(reason):
            throw SyncFuenteError.didNotStart(reason)
        }
    }
}

// Problems the person has to fix in the app. Shortcuts shows these as an
// error, so an automation doesn't fail silently every day.
enum SyncFuenteError: Error, CustomLocalizedStringResourceConvertible {
    case needsPermission
    case needsFirstSync
    case didNotStart(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .needsPermission:
            "Open Fuente and tap Grant Health Permissions first."
        case .needsFirstSync:
            "Open Fuente and run the first sync there. After that, this action sends only what's new."
        case let .didNotStart(reason):
            "Fuente couldn't sync: \(reason)"
        }
    }
}

// Makes the action show up in Shortcuts and Siri without any setup.
struct FuenteShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SyncFuenteIntent(),
            phrases: [
                "Sync \(.applicationName)",
                "Export my health data with \(.applicationName)",
            ],
            shortTitle: "Sync Health Data",
            systemImageName: "arrow.triangle.2.circlepath"
        )
    }
}
