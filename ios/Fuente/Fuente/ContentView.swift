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
                Button(action: {
                    Task {
                        if let protobufBytes = await hkManager.exportAllData() {
                            // Perfect! You now have raw binary data.
                            // Next, we'll pipe this via URLSession to your Go server endpoint.
                            print("Generated Protobuf size: \(protobufBytes.count) bytes")
                        }
                    }
                }) {
                    if hkManager.isExporting {
                        VStack(spacing: 10) {
                                // This renders a beautiful, filled native horizontal progress bar
                                ProgressView(value: hkManager.exportProgress, total: 1.0)
                                    .progressViewStyle(.linear)
                                    .tint(.green)
                                    .frame(width: 250)
                                
                                Text(hkManager.statusMessage)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                    } else {
                        Text("Stream to Home Lab Backend")
                            .bold()
                            .frame(maxWidth: .infinity)
                            .padding()
                            .background(Color.green)
                            .foregroundColor(.white)
                            .cornerRadius(12)
                    }
                }
                .disabled(hkManager.isExporting)
            }
        }
        .padding(30)
    }
}
