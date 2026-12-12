//
//  BackgroundDelivery.swift
//  Fuente
//
//  Syncs when Health gets new data, with the app closed. HealthKit wakes
//  the app (at most hourly per type) and runs the observer query's
//  handler; this runs the same incremental sync as the Sync Fuente
//  Shortcuts action, then tells HealthKit it's done.
//

import Combine
import Foundation
import HealthKit
import OSLog
import UIKit

// Lets HealthKit tell the app about new data. A protocol so tests can
// fake it.
protocol HealthChangeObserving: AnyObject {
    // Starts a long-running observer query for each type. `onChange` runs
    // off the main thread and gets a handler to call once the change is
    // dealt with; HealthKit backs off if it isn't called.
    func observeChanges(to types: [HKSampleType], onChange: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void)
    // Asks iOS to wake the app for these types, even when it isn't running.
    func enableBackgroundDelivery(for types: [HKSampleType]) async
    func disableBackgroundDelivery() async
}

extension HealthKitService: HealthChangeObserving {
    private static let deliveryLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.fuente", category: "BackgroundDelivery")

    // One query per type, so a type that can't be observed doesn't stop
    // the others.
    func observeChanges(to types: [HKSampleType], onChange: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void) {
        for type in types {
            healthStore.execute(Self.observerQuery(for: type, onChange: onChange))
        }
    }

    // Nonisolated so the handler isn't tied to the main actor: HealthKit
    // calls it on a queue of its own.
    nonisolated private static func observerQuery(
        for type: HKSampleType,
        onChange: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void
    ) -> HKObserverQuery {
        HKObserverQuery(sampleType: type, predicate: nil) { _, completion, error in
            if let error {
                deliveryLogger.error("Observer for \(type.identifier, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                completion()
                return
            }
            onChange { completion() }
        }
    }

    // Hourly keeps battery use low. Types that allow less often get their
    // own limit from iOS.
    func enableBackgroundDelivery(for types: [HKSampleType]) async {
        var failed = 0
        for type in types {
            do {
                try await healthStore.enableBackgroundDelivery(for: type, frequency: .hourly)
            } catch {
                failed += 1
                Self.deliveryLogger.notice("No background delivery for \(type.identifier, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        Self.deliveryLogger.notice("Background delivery on for \(types.count - failed) of \(types.count) types")
    }

    func disableBackgroundDelivery() async {
        do {
            try await healthStore.disableAllBackgroundDelivery()
            Self.deliveryLogger.notice("Background delivery off")
        } catch {
            Self.deliveryLogger.error("Couldn't turn off background delivery: \(error.localizedDescription, privacy: .public)")
        }
    }
}

@MainActor
final class BackgroundDelivery {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.fuente", category: "BackgroundDelivery")

    // The one the app uses. Started at launch, so the observers are ready
    // when iOS relaunches the app in the background for new data.
    static let shared: BackgroundDelivery? = {
        let model = ExportViewModel.shared
        guard let observer = model.healthKit as? HealthChangeObserving else { return nil }
        return BackgroundDelivery(
            observer: observer,
            types: model.healthKit.typesToSync,
            sync: {
                await withBackgroundTime(named: "Health changed", onExpire: { model.cancelExport() }) {
                    await model.syncInBackground()
                }
            },
            isAppActive: { UIApplication.shared.applicationState == .active }
        )
    }()

    private let observer: any HealthChangeObserving
    private let types: [HKSampleType]
    private let sync: () async -> BackgroundSyncResult
    private let isAppActive: () -> Bool
    private let settle: Duration

    private var started = false
    // Handlers for changes the next sync will send.
    private var waiting: [() -> Void] = []
    private var pending: Task<Void, Never>?
    private var deliveryUpdate: Task<Void, Never>?
    private var readiness: AnyCancellable?

    // `settle` is how long to wait after a change before syncing: HealthKit
    // reports each type separately, so one Watch sync can wake the app for
    // a dozen types at once.
    init(
        observer: any HealthChangeObserving,
        types: [HKSampleType],
        sync: @escaping () async -> BackgroundSyncResult,
        isAppActive: @escaping () -> Bool,
        settle: Duration = .seconds(2)
    ) {
        // Blood pressure readings are correlations, which can't be
        // observed. Their systolic and diastolic values can.
        self.types = types.filter { !($0 is HKCorrelationType) }
        self.observer = observer
        self.sync = sync
        self.isAppActive = isAppActive
        self.settle = settle
    }

    // Starts the observers, and turns background delivery on while
    // `ready` is true: once the first full sync has finished in the app.
    // Before that, waking the app would only waste battery, since a
    // background sync won't start the full export.
    func start(ready: some Publisher<Bool, Never>) {
        guard !started else { return }
        started = true
        // Held strongly: the observers run for the life of the app.
        observer.observeChanges(to: types) { done in
            Task { @MainActor in self.changeObserved(done) }
        }
        readiness = ready.removeDuplicates().sink { [weak self] ready in
            self?.setDelivery(enabled: ready)
        }
    }

    // Runs one sync for every change reported within `settle` of the
    // first. With the app on screen the person syncs themselves, so this
    // also ignores the report each observer makes when it starts.
    func changeObserved(_ done: @escaping () -> Void) {
        guard !isAppActive() else { return done() }
        waiting.append(done)
        guard pending == nil else { return }
        let settle = settle
        pending = Task { [weak self] in
            try? await Task.sleep(for: settle)
            await self?.runSync()
        }
    }

    // Waits for the scheduled sync. For tests.
    func waitForSync() async {
        while let pending {
            await pending.value
        }
    }

    // Waits for background delivery to be turned on or off. For tests.
    func waitForDeliveryUpdate() async {
        await deliveryUpdate?.value
    }

    private func runSync() async {
        let handlers = waiting
        waiting = []
        let result = await sync()
        Self.logger.notice("Background sync for new Health data: \(String(describing: result), privacy: .public)")
        handlers.forEach { $0() }
        pending = nil
        // Changes reported mid-sync may have come after their type was
        // read, so they get a sync of their own.
        if !waiting.isEmpty {
            let next = waiting
            waiting = []
            next.forEach { changeObserved($0) }
        }
    }

    // Updates run in order, so a quick reset after a sync can't leave
    // delivery on.
    private func setDelivery(enabled: Bool) {
        let previous = deliveryUpdate
        let observer = observer
        let types = types
        deliveryUpdate = Task {
            await previous?.value
            if enabled {
                await observer.enableBackgroundDelivery(for: types)
            } else {
                await observer.disableBackgroundDelivery()
            }
        }
    }
}

// Asks iOS for time to finish `body` in the background. If the time runs
// out, `onExpire` should stop the work; a stopped sync picks up where it
// left off next time.
@MainActor
func withBackgroundTime<T>(
    named name: String,
    onExpire: @escaping @MainActor () -> Void,
    _ body: () async -> T
) async -> T {
    let app = UIApplication.shared
    let taskID = app.beginBackgroundTask(withName: name) { onExpire() }
    defer {
        if taskID != .invalid { app.endBackgroundTask(taskID) }
    }
    return await body()
}
