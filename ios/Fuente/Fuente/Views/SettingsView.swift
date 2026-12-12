//
//  SettingsView.swift
//  Fuente
//
//  Where syncs go: a Fuente server (address and API token) or a folder in
//  the Files app.
//

import SwiftUI
import UniformTypeIdentifiers

struct SettingsChange {
    let kind: DestinationKind
    // A newly picked folder, or nil to keep the saved one.
    let folderBookmark: Data?
    let serverURL: String
    let token: String?
}

struct SettingsView: View {
    @ObservedObject var settings: ServerSettings
    @ObservedObject var destination: DestinationSettings
    let history: SyncHistory
    let diagnostics: @Sendable () async -> String
    let onSave: (SettingsChange) throws -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var kind: DestinationKind = .server
    @State private var pickedBookmark: Data?
    @State private var pickedFolderName: String?
    @State private var showingFolderPicker = false
    @State private var serverURL = ""
    @State private var token = ""
    @State private var removeToken = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Sync To", selection: $kind) {
                        Text("Fuente Server").tag(DestinationKind.server)
                        Text("Folder").tag(DestinationKind.folder)
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("Sync To")
                } footer: {
                    Text("Changing where you sync sends your full history to the new place on the next sync.")
                }

                if kind == .folder {
                    folderSection
                } else {
                    serverSections
                }

                medicationsSection

                troubleshootingSection

                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundColor(.red)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                }
            }
            .fileImporter(isPresented: $showingFolderPicker, allowedContentTypes: [.folder]) { result in
                pickFolder(result)
            }
        }
        // On the stack rather than the form: the form reappears when coming
        // back from Sync History, which would discard unsaved edits.
        .onAppear {
            serverURL = settings.serverURLString
            kind = destination.kind
        }
    }

    // iOS shows its medication picker once, on the first sync. After that,
    // sharing is changed per medication in the Health app.
    private var medicationsSection: some View {
        Section {
            Text("To choose which medications Fuente exports, open Health, tap your profile picture, then Apps → Fuente.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("Medications")
        }
    }

    private var troubleshootingSection: some View {
        Section {
            NavigationLink("Sync History") {
                SyncHistoryView(history: history)
            }
            ShareLink(
                item: DiagnosticsFile(build: { [diagnostics] in await diagnostics() }),
                preview: SharePreview("Fuente diagnostics")
            ) {
                Label("Share Diagnostics", systemImage: "square.and.arrow.up")
            }
        } header: {
            Text("Troubleshooting")
        } footer: {
            Text("Diagnostics are a text file with your recent syncs and this session's log. They don't include your health data or API token, and go only where you choose to share them.")
        }
    }

    private var folderSection: some View {
        Section {
            HStack {
                Text("Folder")
                Spacer()
                Text(pickedFolderName ?? destination.folderName ?? "None")
                    .foregroundColor(.secondary)
            }
            Button(destination.folderName == nil && pickedFolderName == nil ? "Choose Folder…" : "Change Folder…") {
                showingFolderPicker = true
            }
        } header: {
            Text("Export Folder")
        } footer: {
            Text("Fuente writes a \"Fuente\" folder here with one JSON Lines file per data type per month. Pick a folder in iCloud Drive or another provider to get the files on your other devices.")
        }
    }

    @ViewBuilder
    private var serverSections: some View {
        Section {
            TextField("https://fuente.example.com", text: $serverURL)
                .keyboardType(.URL)
                .textContentType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text("Server Address")
        } footer: {
            Text("Where your Fuente server is running, including the port if it isn't 80 or 443.")
        }

        Section {
            SecureField(settings.hasToken && !removeToken ? "Saved — enter a new one to replace it" : "API token",
                        text: $token)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if settings.hasToken && !removeToken {
                Button("Remove Saved Token", role: .destructive) {
                    removeToken = true
                    token = ""
                }
            }
        } header: {
            Text("API Token")
        } footer: {
            Text("The FUENTE_API_TOKEN value from your server. It's stored in this device's Keychain.")
        }
    }

    private func pickFolder(_ result: Result<URL, Error>) {
        do {
            let url = try result.get()
            pickedBookmark = try DestinationSettings.bookmark(for: url)
            pickedFolderName = DestinationSettings.displayName(for: url)
            errorMessage = nil
        } catch {
            errorMessage = "Couldn't use that folder: \(error.localizedDescription)"
        }
    }

    // nil keeps the saved token; "" removes it. A whitespace-only field
    // counts as empty, so a stray space can't delete the saved token.
    static func tokenToSave(input: String, removeToken: Bool) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return removeToken ? "" : nil
    }

    private func save() {
        let newToken = Self.tokenToSave(input: token, removeToken: removeToken)
        do {
            try onSave(SettingsChange(
                kind: kind,
                folderBookmark: pickedBookmark,
                serverURL: serverURL,
                token: newToken
            ))
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
