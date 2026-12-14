import SwiftUI

struct ContentView: View {
    @ObservedObject private var viewModel = ExportViewModel.shared
    @State private var showingSettings = false
    @State private var pendingSetup: SetupLink?
    // A link opened while Settings is up waits here until that sheet has
    // finished dismissing; SwiftUI can drop a sheet presented mid-dismissal.
    @State private var queuedSetup: SetupLink?
    
    var body: some View {
        VStack(spacing: 25) {
            VStack(spacing: 10) {
                Image("LogoMark")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 150)
                    .accessibilityHidden(true)

                Text("Fuente")
                    .font(Brand.bold(40, relativeTo: .largeTitle))
                    .foregroundStyle(Brand.text)

                Text("HEALTH DATA EXPORT")
                    .font(Brand.medium(13, relativeTo: .footnote))
                    .tracking(2)
                    .foregroundStyle(Brand.text.opacity(0.8))
            }
            .padding(.top, 20)
            
            // While syncing, the status shows under the progress bar instead.
            // Removing it (not just hiding it) frees its space; the Spacer
            // below absorbs the change, so nothing visible moves.
            if !viewModel.isExporting {
                Text(viewModel.statusMessage)
                    .font(Brand.medium(15, relativeTo: .subheadline))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }
            
            Spacer()
            
            if !viewModel.isAuthorized {
                // App Review (5.1.1(iv)): the button before the Health sheet
                // must read Continue/Next, not ask the user to grant access.
                VStack(spacing: 16) {
                    Text("Fuente exports the Health data you choose to the destination you set up. Next, iOS asks which types of data Fuente can read. You can change this later in Settings.")
                        .font(Brand.medium(15, relativeTo: .subheadline))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)

                    Button(action: {
                        Task { await viewModel.requestAuthorization() }
                    }) {
                        Text("Continue")
                    }
                    .buttonStyle(BrandButtonStyle())
                }
            } else {
                if viewModel.isExporting {
                    VStack(spacing: 16) {
                        VStack(spacing: 10) {
                            // Native filled horizontal progress bar
                            ProgressView(value: viewModel.exportProgress, total: 1.0)
                                .progressViewStyle(.linear)
                                .tint(Brand.cyan)
                                .frame(width: 250)
                            
                            // Always leave room for three lines, so the bar and
                            // Cancel don't move when a retry notice appears.
                            // Longer text still grows rather than being cut off.
                            ZStack(alignment: .top) {
                                Text("\n\n").hidden()
                                Text(viewModel.statusMessage)
                                    .multilineTextAlignment(.center)
                            }
                            .font(Brand.medium(12, relativeTo: .caption))
                            .foregroundColor(.secondary)
                        }
                        
                        Button(action: {
                            viewModel.cancelExport()
                        }) {
                            Text("Cancel")
                        }
                        // Navy on coral: white text on coral is too faint to read.
                        .buttonStyle(BrandButtonStyle(fill: Brand.coral, foreground: Brand.navy))
                    }
                } else {
                    VStack(spacing: 12) {
                        Button(action: {
                            viewModel.startExport()
                        }) {
                            SyncButtonLabel(destination: viewModel.destinationSettings)
                        }
                        .buttonStyle(BrandButtonStyle())

                        Button("Re-export Everything on Next Sync") {
                            viewModel.resetSyncState()
                        }
                        .font(Brand.medium(13, relativeTo: .footnote))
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Brand.canvas.ignoresSafeArea())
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
            SettingsView(
                settings: viewModel.settings,
                destination: viewModel.destinationSettings,
                history: viewModel.history,
                diagnostics: { [viewModel] in await viewModel.diagnosticsText() }
            ) { change in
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
        .task { await viewModel.restoreAuthorization() }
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
