import SwiftUI

struct ContentView: View {
    @StateObject private var hkManager = HealthKitManager()
    
    var body: some View {
        VStack(spacing: 25) {
            Image(systemName: "heart.text.square.fill")
                .font(.system(size: 70))
                .foregroundColor(.red)
            
            Text("Fuente")
                .font(.largeTitle)
                .bold()
            
            Text(hkManager.statusMessage)
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            
            Spacer()
            
            if !hkManager.isAuthorized {
                Button(action: {
                    Task { await hkManager.requestAuthorization() }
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
                if hkManager.isExporting {
                    VStack(spacing: 16) {
                        VStack(spacing: 10) {
                            // Native filled horizontal progress bar
                            ProgressView(value: hkManager.exportProgress, total: 1.0)
                                .progressViewStyle(.linear)
                                .tint(.green)
                                .frame(width: 250)
                            
                            Text(hkManager.statusMessage)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        
                        Button(action: {
                            hkManager.cancelExport()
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
                    Button(action: {
                        hkManager.startExport()
                    }) {
                        Text("Stream to Home Lab Backend")
                            .bold()
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color.green)
                            .foregroundColor(.white)
                            .cornerRadius(12)
                    }
                }
            }
            
            #if DEBUG
            Button(action: {
                Task { await hkManager.seedSampleData() }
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
            .disabled(hkManager.isExporting)
            #endif
        }
        .padding(30)
    }
}
