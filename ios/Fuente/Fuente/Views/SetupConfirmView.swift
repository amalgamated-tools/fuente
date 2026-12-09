//
//  SetupConfirmView.swift
//  Fuente
//
//  Asks before applying a fuente://setup link. Any web page or app can open
//  such a link, so without this a malicious one could quietly send your
//  health data to someone else's server.
//

import SwiftUI

struct SetupConfirmView: View {
    let link: SetupLink
    let replacing: String?
    let isExporting: Bool
    let onConnect: (SetupLink) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(link.serverURLString)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                } header: {
                    Text("Connect to This Server?")
                } footer: {
                    Text("Fuente will send your health data here. Only connect if this is your own server, for example one you just set up with `fuente setup-qr`.")
                }

                if let replacing {
                    Section {
                        Label {
                            Text("This replaces your current server, \(replacing). The next sync will send your full history to the new one.")
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                        }
                    }
                }

                if isExporting {
                    Section {
                        Text("Wait for the current sync to finish, or cancel it, before connecting.")
                            .foregroundColor(.secondary)
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundColor(.red)
                    }
                }
            }
            .navigationTitle("Server Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect") {
                        do {
                            try onConnect(link)
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .disabled(isExporting)
                }
            }
        }
    }
}
