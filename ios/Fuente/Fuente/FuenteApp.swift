//
//  FuenteApp.swift
//  Fuente
//
//  Created by Patrick Veverka on 6/20/26.
//

import SwiftUI

@main
struct FuenteApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    // Starts watching for new Health data on every launch, including when
    // iOS relaunches the app in the background to deliver it. The
    // observers have to be running before launch finishes, or that
    // delivery is missed.
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        BackgroundDelivery.shared?.start(ready: ExportViewModel.shared.$fullSyncDone)
        return true
    }
}
