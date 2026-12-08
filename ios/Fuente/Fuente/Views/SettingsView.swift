//
//  SettingsView.swift
//  Fuente
//
//  Server address and API token for the Fuente server destination.
//

import SwiftUI

struct SettingsView: View {
    @ObservedObject var settings: ServerSettings
    let onSave: (_ serverURL: String, _ token: String?) throws -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var serverURL = ""
    @State private var token = ""
    @State private var removeToken = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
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
            .onAppear { serverURL = settings.serverURLString }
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
            try onSave(serverURL, newToken)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
