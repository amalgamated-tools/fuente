//
//  BackgroundDelivery.swift
//  Fuente
//
//  Syncs when Health gets new data, with the app closed. HealthKit wakes
//  the app (at most hourly per type, for a few types) and runs the
//  observer query's handler; this runs the same incremental sync as the
//  Sync Fuente Shortcuts action, then tells HealthKit it's done.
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
    // off the main thread and gets the changed type's identifier and a
    // handler to call once the change is dealt with; HealthKit backs off if
    // it isn't called.
    func observeChanges(to types: [HKSampleType], onChange: @escaping @Sendable (String, @escaping @Sendable () -> Void) -> Void)
    // Asks iOS to wake the app for these types, even when it isn't running.
    func enableBackgroundDelivery(for types: [HKSampleType]) async
    // Turns it off for every type. Returns false if HealthKit couldn't.
    @discardableResult func disableBackgroundDelivery() async -> Bool
}

extension HealthKitService: HealthChangeObserving {
    private static let deliveryLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.fuente", category: "BackgroundDelivery")

    // One query per type, so a type that can't be observed doesn't stop
    // the others.
    func observeChanges(to types: [HKSampleType], onChange: @escaping @Sendable (String, @escaping @Sendable () -> Void) -> Void) {
        for type in types {
            healthStore.execute(Self.observerQuery(for: type, onChange: onChange))
        }
    }

    // Nonisolated so the handler isn't tied to the main actor: HealthKit
    // calls it on a queue of its own.
    nonisolated private static func observerQuery(
        for type: HKSampleType,
        onChange: @escaping @Sendable (String, @escaping @Sendable () -> Void) -> Void
    ) -> HKObserverQuery {
        HKObserverQuery(sampleType: type, predicate: nil) { _, completion, error in
            if let error {
                deliveryLogger.error("Observer for \(type.identifier, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                completion()
                return
            }
            onChange(type.identifier) { completion() }
        }
    }

    // Hourly keeps battery use low. Types that allow less often get their
    // own limit from iOS. Each type turned on asks iOS for a wake-up.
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

    @discardableResult func disableBackgroundDelivery() async -> Bool {
        do {
            try await healthStore.disableAllBackgroundDelivery()
            Self.deliveryLogger.notice("Background delivery off")
            return true
        } catch {
            Self.deliveryLogger.error("Couldn't turn off background delivery: \(error.localizedDescription, privacy: .public)")
            return false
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
            sync: { await model.syncInBackground(recordIfEmpty: false) },
            waitForIdle: { await model.waitUntilIdle() },
            isAppActive: { UIApplication.shared.applicationState == .active },
            inBackgroundTime: { work in
                await withBackgroundTime(named: "Health changed", work)
            }
        )
    }()

    // The types that wake the app, from those it syncs. Each wake syncs
    // every type, so only types people log by hand or that change a few
    // times a day are here. iOS holds back an app's wake-ups for hours
    // once it asks for too many: turning on all of Fuente's types at once
    // did that, and types like steps or heart rate change every few
    // minutes. Blood pressure's two values are saved together, so one
    // of them is enough; a scale saves weight with its other readings.
    nonisolated static let wakeTypes: [HKSampleType] = [
        HKQuantityType(.bodyMass),
        HKQuantityType(.bloodPressureSystolic),
        HKQuantityType(.bloodGlucose),
        HKCategoryType(.sleepAnalysis),
        HKObjectType.workoutType(),
    ]

    // Where the types background delivery is on for are kept, so a change
    // to `wakeTypes` turns off the ones dropped.
    static let wakeTypesKey = "backgroundDeliveryTypes"

    private let observer: any HealthChangeObserving
    private let types: [HKSampleType]
    private let wakeTypes: [HKSampleType]
    private let defaults: UserDefaults
    private let sync: () async -> BackgroundSyncResult
    private let waitForIdle: () async -> Void
    private let isAppActive: () -> Bool
    private let inBackgroundTime: (@escaping @MainActor () async -> BackgroundSyncResult) async -> BackgroundSyncResult
    private let settle: Duration
    private let deadline: Duration

    private var started = false
    // Handlers for changes the next sync will send, and the types they're
    // for.
    private var waiting: [() -> Void] = []
    private var changedTypes: Set<String> = []
    // Types reported while the app was on screen and not synced since.
    // Leaving the app syncs them, so a change isn't held until the next
    // wake-up just because the app was open when it came.
    private var changedWhileOpen: Set<String> = []
    // What the sync running now was started after, and what was reported
    // since. Only a sync that sends everything retires the first; the
    // second came too late for it to be sure of.
    private var coveredBySync: Set<String> = []
    private var changedSinceSyncStart: Set<String> = []
    private var pending: Task<Void, Never>?
    // The wait before the scheduled sync, while it's still waiting.
    private var settling: Task<Void, Never>?
    private var deliveryUpdate: Task<Void, Never>?
    private var readiness: AnyCancellable?
    private var appEvents: Set<AnyCancellable> = []

    // `settle` is how long to wait after a change before syncing: HealthKit
    // reports each type separately, so one Watch sync can wake the app for
    // a dozen types at once. `deadline` is how long the sync gets before
    // it's stopped and HealthKit is told the change was handled: iOS gives
    // about 30 seconds per wake, and settling uses some of it.
    init(
        observer: any HealthChangeObserving,
        types: [HKSampleType],
        wakeTypes: [HKSampleType] = BackgroundDelivery.wakeTypes,
        defaults: UserDefaults = .standard,
        sync: @escaping () async -> BackgroundSyncResult,
        waitForIdle: @escaping () async -> Void,
        isAppActive: @escaping () -> Bool,
        inBackgroundTime: @escaping (@escaping @MainActor () async -> BackgroundSyncResult) async -> BackgroundSyncResult = { await $0() },
        settle: Duration = .seconds(2),
        deadline: Duration = .seconds(25)
    ) {
        // Blood pressure readings are correlations, which can't be
        // observed. Their systolic and diastolic values can.
        let types = types.filter { !($0 is HKCorrelationType) }
        self.types = types
        // Every type is observed, so a change syncs while the app is in
        // memory, but only these wake it.
        self.wakeTypes = wakeTypes.filter(types.contains)
        self.defaults = defaults
        self.observer = observer
        self.sync = sync
        self.waitForIdle = waitForIdle
        self.isAppActive = isAppActive
        self.inBackgroundTime = inBackgroundTime
        self.settle = settle
        self.deadline = deadline
    }

    // Starts the observers, and turns background delivery on while
    // `ready` is true: once the first full sync has finished in the app.
    // Before that, waking the app would only waste battery, since a
    // background sync won't start the full export.
    // `leftScreen` fires when the app goes to the background,
    // `syncStarted` when any sync starts, and `syncCompleted` when one
    // sends everything with no failures.
    func start(
        ready: some Publisher<Bool, Never>,
        leftScreen: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher(),
        syncStarted: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher(),
        syncCompleted: AnyPublisher<Void, Never> = Empty().eraseToAnyPublisher()
    ) {
        guard !started else { return }
        started = true
        // Held strongly: the observers run for the life of the app.
        observer.observeChanges(to: types) { type, done in
            Task { @MainActor in self.changeObserved(type, done) }
        }
        readiness = ready.removeDuplicates().sink { [weak self] ready in
            self?.setDelivery(enabled: ready)
        }
        leftScreen.sink { [weak self] in self?.appLeftScreen() }.store(in: &appEvents)
        syncStarted.sink { [weak self] in self?.syncDidStart() }.store(in: &appEvents)
        syncCompleted.sink { [weak self] in self?.syncDidComplete() }.store(in: &appEvents)
    }

    // Runs one sync for every change reported within `settle` of the
    // first. A change reported with the app on screen, including the
    // report each observer makes when it starts, waits until the app is
    // left, so a sync never runs while the person is using the app.
    func changeObserved(_ type: String, _ done: @escaping () -> Void) {
        guard !isAppActive() else {
            rememberForLeaving([type])
            return done()
        }
        waiting.append(done)
        changedTypes.insert(type)
        scheduleSync()
    }

    private func rememberForLeaving(_ types: Set<String>) {
        changedWhileOpen.formUnion(types)
        changedSinceSyncStart.formUnion(types)
    }

    // Syncs what changed while the app was on screen. Straight away, with
    // no settling: iOS gives an app only a few seconds after it's left,
    // and the sync asks for more background time once it starts. A sync
    // already waiting to start is started now, including one for reports
    // made as the app opened, before iOS counted it as active. One already
    // running syncs again after.
    func appLeftScreen() {
        guard !changedWhileOpen.isEmpty || !changedTypes.isEmpty else { return }
        // HealthKit was already told these changes were handled.
        waiting.append {}
        changedTypes.formUnion(changedWhileOpen)
        changedWhileOpen = []
        scheduleSync(after: .zero)
        settling?.cancel()
    }

    // A sync reads every type after it starts, so one that sends
    // everything covers what changed while the app was open before it.
    // Until it has, those changes are kept in case it fails.
    // Changes still settling when a sync starts with the app on screen
    // came before it, usually reported as the app opened, before iOS
    // counted it as active. The sync reads them, so they're treated as
    // changes from while the app was open, and their wait is ended so
    // HealthKit is told they were handled now, not once the app is left.
    func syncDidStart() {
        if !changedTypes.isEmpty, isAppActive() {
            rememberForLeaving(changedTypes)
            changedTypes = []
            settling?.cancel()
        }
        coveredBySync = changedWhileOpen
        changedSinceSyncStart = []
    }

    func syncDidComplete() {
        changedWhileOpen.subtract(coveredBySync.subtracting(changedSinceSyncStart))
        coveredBySync = []
    }

    private func scheduleSync(after delay: Duration? = nil) {
        guard pending == nil else { return }
        let settle = delay ?? settle
        // Cancelling the wait starts the sync early.
        let wait = Task<Void, Never> { try? await Task.sleep(for: settle) }
        settling = wait
        pending = Task { [weak self] in
            await wait.value
            self?.settling = nil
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
        let handlers = Acknowledgement(waiting)
        waiting = []
        let changed = changedTypes
        changedTypes = []
        // The app may have opened while the changes settled, including
        // at launch, when it's inactive for a moment before it's active.
        // Nothing left if a sync in the app took the changes over.
        if changed.isEmpty || isAppActive() {
            rememberForLeaving(changed)
            handlers.send()
        } else {
            // Every observer reports when the app launches or opens, so
            // that reports every type, whatever changed. Otherwise the
            // types named are the ones that changed.
            // Which types changed is health information, so the names
            // are private in the log.
            if changed.count >= types.count {
                Self.logger.notice("Health reported new data for every type, as the app opened")
            } else {
                Self.logger.notice("Health reported new data for \(changed.count) types: \(changed.sorted().joined(separator: ", "), privacy: .private)")
            }
            // Background time is held for the whole run, including any
            // wait for a sync already running.
            let work = Task { await self.inBackgroundTime { await self.syncWhenIdle() } }
            let deadline = deadline
            let timer = Task {
                try? await Task.sleep(for: deadline)
                guard !Task.isCancelled else { return }
                Self.logger.notice("Background sync for new Health data ran out of time")
                work.cancel()
                handlers.send()
            }
            let result = await work.value
            timer.cancel()
            Self.logger.notice("Background sync for new Health data: \(result.logDescription, privacy: .public)")
            handlers.send()
            // HealthKit won't report these again, so a run that didn't send
            // everything, such as one that found the iPhone locked, tries
            // again the next time the app is left.
            if !result.sentEverything {
                rememberForLeaving(changed)
            }
        }
        pending = nil
        // Changes reported mid-sync may have come after their type was
        // read, so they get a sync of their own.
        guard !waiting.isEmpty else { return }
        if isAppActive() {
            let next = Acknowledgement(waiting)
            waiting = []
            rememberForLeaving(changedTypes)
            changedTypes = []
            next.send()
        } else {
            scheduleSync()
        }
    }

    // A sync already running, started by the app or Shortcuts, may have
    // read a type before it changed. So wait for it to finish, then sync
    // again; never alongside it.
    private func syncWhenIdle() async -> BackgroundSyncResult {
        let result = await sync()
        guard result == .alreadySyncing else { return result }
        await waitForIdle()
        guard !Task.isCancelled else { return result }
        return await sync()
    }

    // Updates run in order, so a quick reset after a sync can't leave
    // delivery on.
    private func setDelivery(enabled: Bool) {
        let previous = deliveryUpdate
        let observer = observer
        let wakeTypes = wakeTypes
        let ids = wakeTypes.map(\.identifier)
        let defaults = defaults
        let key = Self.wakeTypesKey
        deliveryUpdate = Task {
            await previous?.value
            if enabled {
                // HealthKit can only turn off every type at once. That's
                // needed when the saved list differs, or is missing, as
                // after a build that turned on every type. An empty list
                // means it's all off already.
                // If turning off fails, the list isn't saved, so the next
                // launch tries again.
                let saved = defaults.stringArray(forKey: key)
                var cleared = true
                if saved != ids, saved?.isEmpty != true {
                    cleared = await observer.disableBackgroundDelivery()
                }
                await observer.enableBackgroundDelivery(for: wakeTypes)
                if cleared {
                    defaults.set(ids, forKey: key)
                }
            } else if await observer.disableBackgroundDelivery() {
                defaults.set([String](), forKey: key)
            } else {
                // Unknown, so the next time it's turned on clears it first.
                defaults.removeObject(forKey: key)
            }
        }
    }
}

// Calls each of HealthKit's completion handlers exactly once, whether the
// sync finishes or runs out of time first.
@MainActor
private final class Acknowledgement {
    private var handlers: [() -> Void]

    init(_ handlers: [() -> Void]) {
        self.handlers = handlers
    }

    func send() {
        let handlers = handlers
        self.handlers = []
        handlers.forEach { $0() }
    }
}

// Asks iOS for time to finish `body` in the background. If the time runs
// out, or the caller is cancelled, `body` is cancelled: a sync then stops
// only the export it started, and picks up where it left off next time.
// On expiry iOS gets its time back at once, without waiting for an
// upload that's still finishing.
@MainActor
func withBackgroundTime<T: Sendable>(
    named name: String,
    _ body: @escaping @MainActor () async -> T
) async -> T {
    let work = Task { @MainActor in await body() }
    let backgroundTime = BackgroundTime(named: name) { work.cancel() }
    defer { backgroundTime.end() }
    return await withTaskCancellationHandler {
        await work.value
    } onCancel: {
        work.cancel()
    }
}

@MainActor
private final class BackgroundTime {
    private var taskID: UIBackgroundTaskIdentifier = .invalid

    init(named name: String, onExpire: @escaping @MainActor () -> Void) {
        taskID = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated {
                onExpire()
                self?.end()
            }
        }
    }

    func end() {
        guard taskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskID)
        taskID = .invalid
    }
}
