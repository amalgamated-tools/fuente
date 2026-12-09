import SwiftUI

struct ContentView: View {
    @StateObject private var viewModel = ExportViewModel()
    @State private var showingSettings = false
    @State private var pendingSetup: SetupLink?
    // A link opened while Settings is up waits here until that sheet has
    // finished dismissing; SwiftUI can drop a sheet presented mid-dismissal.
    @State private var queuedSetup: SetupLink?
    
    var body: some View {
        VStack(spacing: 25) {
            Image(systemName: "heart.text.square.fill")
                .font(.system(size: 70))
                .foregroundColor(.red)
            
            Text("Fuente")
                .font(.largeTitle)
                .bold()
            
            Text(viewModel.statusMessage)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            
            Spacer()
            
            if !viewModel.isAuthorized {
                Button(action: {
                    Task { await viewModel.requestAuthorization() }
                }) {
                    Text("Grant Health Permissions")
                        .bold()
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.blue)
                        .foregroundColor(.white)
                        .cornerRadius(12)
                }
            } else {
                if viewModel.isExporting {
                    VStack(spacing: 16) {
                        VStack(spacing: 10) {
                            // Native filled horizontal progress bar
                            ProgressView(value: viewModel.exportProgress, total: 1.0)
                                .progressViewStyle(.linear)
                                .tint(.green)
                                .frame(width: 250)
                            
                            Text(viewModel.statusMessage)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        
                        Button(action: {
                            viewModel.cancelExport()
                        }) {
                            Text("Cancel")
                                .bold()
                                .frame(maxWidth: .infinity)
                                .padding()
                                .background(Color.red)
                                .foregroundColor(.white)
                                .cornerRadius(12)
                        }
                    }
                } else {
                    VStack(spacing: 12) {
                        Button(action: {
                            viewModel.startExport()
                        }) {
                            SyncButtonLabel(destination: viewModel.destinationSettings)
                                .bold()
                                .frame(maxWidth: .infinity)
                                .padding()
                                .background(Color.green)
                                .foregroundColor(.white)
                                .cornerRadius(12)
                        }

                        Button("Re-export Everything on Next Sync") {
                            viewModel.resetSyncState()
                        }
                        .font(.footnote)
                    }
                }
            }
            
            #if DEBUG
            Button(action: {
                Task { await viewModel.seedSampleData() }
            }) {
                Text("Seed Sample Data (Debug)")
                    .font(.footnote)
                    .bold()
                    .frame(maxWidth: .infinity)
                    .padding()
                    .background(Color.orange.opacity(0.85))
                    .foregroundColor(.white)
                    .cornerRadius(12)
            }
            .disabled(viewModel.isExporting)
            #endif
        }
        .padding(30)
        // Health data can't be read while the iPhone is locked, so keep the
        // screen on for the length of a sync.
        .onChange(of: viewModel.isExporting) { _, exporting in
            UIApplication.shared.isIdleTimerDisabled = exporting
        }
        .overlay(alignment: .topTrailing) {
            Button {
                showingSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.title2)
            }
            .accessibilityLabel("Settings")
            .disabled(viewModel.isExporting)
            .padding()
        }
        .sheet(isPresented: $showingSettings, onDismiss: {
            if let link = queuedSetup {
                queuedSetup = nil
                pendingSetup = link
            }
        }) {
            SettingsView(settings: viewModel.settings, destination: viewModel.destinationSettings) { change in
                try viewModel.saveSettings(
                    kind: change.kind,
                    folderBookmark: change.folderBookmark,
                    serverURL: change.serverURL,
                    token: change.token
                )
            }
        }
        .sheet(item: $pendingSetup) { link in
            SetupConfirmView(
                link: link,
                replacing: viewModel.serverReplaced(by: link),
                isExporting: viewModel.isExporting,
                onConnect: viewModel.applySetupLink
            )
        }
        .onOpenURL { url in
            do {
                let link = try SetupLink.parse(url)
                if showingSettings {
                    queuedSetup = link
                    showingSettings = false
                } else {
                    pendingSetup = link
                }
            } catch {
                viewModel.statusMessage = "❌ \(error.localizedDescription)"
            }
        }
    }
}

// Observes the destination directly, so the label updates when Settings
// switches it.
private struct SyncButtonLabel: View {
    @ObservedObject var destination: DestinationSettings

    var body: some View {
        Text(destination.kind == .folder ? "Sync to Folder" : "Sync to Fuente Server")
    }
}
