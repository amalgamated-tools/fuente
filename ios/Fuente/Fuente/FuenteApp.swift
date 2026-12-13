//
//  FuenteApp.swift
//  Fuente
//
//  Created by Patrick Veverka on 6/20/26.
//

import Combine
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
        let model = ExportViewModel.shared
        BackgroundDelivery.shared?.start(
            ready: model.$fullSyncDone,
            leftScreen: NotificationCenter.default
                .publisher(for: UIApplication.didEnterBackgroundNotification)
                .map { _ in }
                .eraseToAnyPublisher(),
            syncStarted: model.$isExporting
                .removeDuplicates()
                .filter { $0 }
                .map { _ in }
                .eraseToAnyPublisher(),
            syncCompleted: model.syncCompleted.eraseToAnyPublisher()
        )
        return true
    }
}
