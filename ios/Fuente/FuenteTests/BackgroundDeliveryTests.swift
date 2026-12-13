//
//  BackgroundDeliveryTests.swift
//  FuenteTests
//
//  Covers BackgroundDelivery: syncing when HealthKit reports new data,
//  and turning background delivery on only after the first full sync.
//

import Combine
import Foundation
import HealthKit
import Testing
@testable import Fuente

@MainActor
struct BackgroundDeliveryTests {
    // Stands in for HealthKit: records what was asked of it, and lets a
    // test report a change the way an observer query would.
    final class FakeObserver: HealthChangeObserving, @unchecked Sendable {
        private(set) var observed: [HKSampleType] = []
        private(set) var deliveryCalls: [String] = []
        private(set) var enabled: [HKSampleType] = []
        // Answers for each call to turn delivery off; true once used up.
        var disableResults: [Bool] = []
        private var onChange: (@Sendable (String, @escaping @Sendable () -> Void) -> Void)?

        func observeChanges(to types: [HKSampleType], onChange: @escaping @Sendable (String, @escaping @Sendable () -> Void) -> Void) {
            observed = types
            self.onChange = onChange
        }

        func enableBackgroundDelivery(for types: [HKSampleType]) async {
            deliveryCalls.append("on \(types.count)")
            enabled = types
        }

        func disableBackgroundDelivery() async -> Bool {
            deliveryCalls.append("off")
            return disableResults.isEmpty ? true : disableResults.removeFirst()
        }

        // Reports a change and returns a flag set once it's handled.
        func reportChange(to type: HKSampleType = heartRateType) -> Handled {
            let handled = Handled()
            onChange?(type.identifier) { Task { @MainActor in handled.done = true } }
            return handled
        }
    }

    final class Handled: @unchecked Sendable { var done = false }

    final class Counter {
        var syncs = 0
        var waits = 0
        var active = false
        var cancelled = false
        // Answers for successive "is the app on screen?" checks. Once used
        // up, `active` answers instead.
        var activeAnswers: [Bool] = []
        var activeChecks = 0
        // Whether background time is held, and whether it was each time
        // the delivery waited for a running sync.
        var holdingBackgroundTime = false
        var heldWhileWaiting: [Bool] = []

        func isActive() -> Bool {
            activeChecks += 1
            return activeAnswers.isEmpty ? active : activeAnswers.removeFirst()
        }
    }

    private let bloodPressure = HKCorrelationType.correlationType(forIdentifier: .bloodPressure)!

    // A store of its own per test, so tests don't share saved settings.
    private func freshDefaults() -> UserDefaults {
        let name = "BackgroundDeliveryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private func makeDelivery(
        _ observer: FakeObserver,
        counter: Counter,
        types: [HKSampleType]? = nil,
        wakeTypes: [HKSampleType] = [heartRateType],
        defaults: UserDefaults? = nil,
        result: @escaping (Int) -> BackgroundSyncResult = { _ in .locked },
        settle: Duration = .milliseconds(20),
        deadline: Duration = .seconds(60),
        duringSync: @escaping () async -> Void = {}
    ) -> BackgroundDelivery {
        BackgroundDelivery(
            observer: observer,
            types: types ?? [heartRateType, bloodPressure],
            wakeTypes: wakeTypes,
            defaults: defaults ?? freshDefaults(),
            sync: {
                counter.syncs += 1
                await duringSync()
                counter.cancelled = Task.isCancelled
                return result(counter.syncs)
            },
            waitForIdle: {
                counter.waits += 1
                counter.heldWhileWaiting.append(counter.holdingBackgroundTime)
            },
            isAppActive: { counter.isActive() },
            inBackgroundTime: { work in
                counter.holdingBackgroundTime = true
                defer { counter.holdingBackgroundTime = false }
                return await work()
            },
            settle: settle,
            deadline: deadline
        )
    }

    // Lets the main actor run the tasks the observer's callbacks start.
    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func observesEveryTypeExceptCorrelations() {
        let observer = FakeObserver()
        let delivery = makeDelivery(observer, counter: Counter())
        delivery.start(ready: Just(false))
        #expect(observer.observed == [heartRateType])
    }

    @Test func runsOneSyncForChangesReportedTogether() async {
        let observer = FakeObserver()
        let counter = Counter()
        let delivery = makeDelivery(observer, counter: counter)
        delivery.start(ready: Just(false))

        let reports = (0..<5).map { _ in observer.reportChange() }
        await settle()
        await delivery.waitForSync()
        await settle()

        #expect(counter.syncs == 1)
        #expect(reports.allSatisfy { $0.done })
    }

    // A change reported while a sync runs may have come after its type
    // was read, so it gets a sync of its own.
    @Test func syncsAgainForAChangeReportedMidSync() async {
        let observer = FakeObserver()
        let counter = Counter()
        var late: Handled?
        let delivery = makeDelivery(observer, counter: counter, duringSync: {
            if counter.syncs == 1 {
                late = observer.reportChange()
                for _ in 0..<20 { await Task.yield() }
            }
        })
        delivery.start(ready: Just(false))

        let first = observer.reportChange()
        await settle()
        await delivery.waitForSync()
        await settle()

        #expect(counter.syncs == 2)
        #expect(first.done)
        #expect(late?.done == true)
    }

    // With the app open the person syncs themselves. This also skips the
    // report each observer makes when it starts.
    @Test func leavesChangesAloneWhileTheAppIsOnScreen() async {
        let observer = FakeObserver()
        let counter = Counter()
        counter.active = true
        let delivery = makeDelivery(observer, counter: counter)
        delivery.start(ready: Just(false))

        let report = observer.reportChange()
        await settle()
        await delivery.waitForSync()

        #expect(counter.syncs == 0)
        #expect(report.done)
    }

    // Opening the app while changes settle, or the moment at launch when
    // it's inactive, mustn't start a sync on screen.
    @Test func skipsTheSyncIfTheAppOpensWhileChangesSettle() async {
        let observer = FakeObserver()
        let counter = Counter()
        // In the background when the change arrives, on screen by the time
        // the changes have settled. No timing involved, so slow CI can't
        // let the sync start first.
        counter.activeAnswers = [false, true]
        let delivery = makeDelivery(observer, counter: counter)
        delivery.start(ready: Just(false))

        let report = observer.reportChange()
        await settle()
        await delivery.waitForSync()
        await settle()

        #expect(counter.activeChecks == 2)
        #expect(counter.syncs == 0)
        #expect(report.done)
    }

    // A change reported while the app is open, such as the one every
    // observer reports at launch, is synced once the app is left, so it
    // isn't held until the next wake-up.
    @Test func syncsChangesFromWhileOpenOnceTheAppIsLeft() async {
        let observer = FakeObserver()
        let counter = Counter()
        counter.active = true
        let left = PassthroughSubject<Void, Never>()
        let delivery = makeDelivery(observer, counter: counter, result: { _ in
            .synced(SyncSummary(), message: "✅ Synced 2 new.")
        })
        delivery.start(ready: Just(false), leftScreen: left.eraseToAnyPublisher())

        _ = observer.reportChange()
        _ = observer.reportChange()
        await settle()
        await delivery.waitForSync()
        #expect(counter.syncs == 0)

        counter.active = false
        left.send()
        await settle()
        await delivery.waitForSync()
        #expect(counter.syncs == 1)

        // Leaving again with nothing new doesn't sync.
        left.send()
        await settle()
        await delivery.waitForSync()
        #expect(counter.syncs == 1)
    }

    @Test func leavingWithoutChangesDoesNotSync() async {
        let observer = FakeObserver()
        let counter = Counter()
        let delivery = makeDelivery(observer, counter: counter)
        delivery.start(ready: Just(false))

        delivery.appLeftScreen()
        await settle()
        await delivery.waitForSync()

        #expect(counter.syncs == 0)
    }

    // A sync started in the app reads every type, so once it sends
    // everything the changes from before it don't need another sync when
    // the app is left.
    @Test func aSyncWhileOpenCoversTheChangesBeforeIt() async {
        let observer = FakeObserver()
        let counter = Counter()
        counter.active = true
        let started = PassthroughSubject<Void, Never>()
        let completed = PassthroughSubject<Void, Never>()
        let delivery = makeDelivery(observer, counter: counter)
        delivery.start(
            ready: Just(false),
            syncStarted: started.eraseToAnyPublisher(),
            syncCompleted: completed.eraseToAnyPublisher()
        )

        _ = observer.reportChange()
        await settle()
        started.send()
        completed.send()
        counter.active = false
        delivery.appLeftScreen()
        await settle()
        await delivery.waitForSync()

        #expect(counter.syncs == 0)
    }

    // Observers can report as the app opens, before iOS counts it as
    // active, so those changes wait to settle. A sync started in the app
    // during that wait covers them too.
    @Test func aSyncWhileOpenCoversChangesStillSettling() async {
        let observer = FakeObserver()
        let counter = Counter()
        counter.activeAnswers = [false]
        counter.active = true
        let started = PassthroughSubject<Void, Never>()
        let completed = PassthroughSubject<Void, Never>()
        let delivery = makeDelivery(observer, counter: counter, settle: .seconds(1))
        delivery.start(
            ready: Just(false),
            syncStarted: started.eraseToAnyPublisher(),
            syncCompleted: completed.eraseToAnyPublisher()
        )

        let report = observer.reportChange()
        await settle()
        started.send()
        completed.send()
        await delivery.waitForSync()
        #expect(report.done)

        counter.active = false
        delivery.appLeftScreen()
        await settle()
        await delivery.waitForSync()
        #expect(counter.syncs == 0)
    }

    @Test func leavingAfterAFailedSyncStillSyncsChangesThatWereSettling() async {
        let observer = FakeObserver()
        let counter = Counter()
        counter.activeAnswers = [false]
        counter.active = true
        let started = PassthroughSubject<Void, Never>()
        let delivery = makeDelivery(observer, counter: counter, settle: .seconds(1))
        delivery.start(ready: Just(false), syncStarted: started.eraseToAnyPublisher())

        _ = observer.reportChange()
        await settle()
        started.send()
        await delivery.waitForSync()

        counter.active = false
        delivery.appLeftScreen()
        await settle()
        await delivery.waitForSync()
        #expect(counter.syncs == 1)
    }

    // A sync in the app that fails or is cancelled may not have read the
    // changed type, so leaving still syncs it.
    @Test func leavingAfterAFailedSyncWhileOpenStillSyncs() async {
        let observer = FakeObserver()
        let counter = Counter()
        counter.active = true
        let started = PassthroughSubject<Void, Never>()
        let delivery = makeDelivery(observer, counter: counter)
        delivery.start(ready: Just(false), syncStarted: started.eraseToAnyPublisher())

        _ = observer.reportChange()
        await settle()
        started.send()
        counter.active = false
        delivery.appLeftScreen()
        await settle()
        await delivery.waitForSync()

        #expect(counter.syncs == 1)
    }

    // A sync in the app that takes over reports still settling from
    // launch tells HealthKit they were handled straight away, without
    // waiting out the settle or syncing again on leaving.
    @Test func aSyncWhileOpenAcknowledgesReportsSettlingFromLaunch() async throws {
        let observer = FakeObserver()
        let counter = Counter()
        let started = PassthroughSubject<Void, Never>()
        let completed = PassthroughSubject<Void, Never>()
        let delivery = makeDelivery(observer, counter: counter, settle: .seconds(600))
        delivery.start(
            ready: Just(false),
            syncStarted: started.eraseToAnyPublisher(),
            syncCompleted: completed.eraseToAnyPublisher()
        )

        // Reported before iOS counted the app as active.
        let handled = observer.reportChange()
        await settle()
        counter.active = true
        started.send()
        try await waitUntil { handled.done }
        completed.send()
        counter.active = false
        delivery.appLeftScreen()
        await settle()
        await delivery.waitForSync()

        #expect(counter.syncs == 0)
    }

    // A change reported after a sync in the app started may have come
    // after its type was read, so that sync finishing doesn't cover it.
    @Test func aSyncWhileOpenDoesNotCoverChangesAfterItStarted() async {
        let observer = FakeObserver()
        let counter = Counter()
        counter.active = true
        let started = PassthroughSubject<Void, Never>()
        let completed = PassthroughSubject<Void, Never>()
        let delivery = makeDelivery(observer, counter: counter)
        delivery.start(
            ready: Just(false),
            syncStarted: started.eraseToAnyPublisher(),
            syncCompleted: completed.eraseToAnyPublisher()
        )

        _ = observer.reportChange()
        await settle()
        started.send()
        _ = observer.reportChange()
        await settle()
        completed.send()
        counter.active = false
        delivery.appLeftScreen()
        await settle()
        await delivery.waitForSync()

        #expect(counter.syncs == 1)
    }

    // HealthKit won't report a change again, so a sync on leaving that
    // didn't send everything, here because the iPhone was locked, runs
    // again the next time the app is left. One that did doesn't.
    @Test func retriesOnTheNextLeaveAfterASyncThatDidNotSendEverything() async {
        let observer = FakeObserver()
        let counter = Counter()
        counter.active = true
        let delivery = makeDelivery(observer, counter: counter, result: { syncs in
            syncs == 1 ? .locked : .synced(SyncSummary(), message: "✅ Synced 1 new.")
        })
        delivery.start(ready: Just(false))

        _ = observer.reportChange()
        await settle()
        counter.active = false
        for _ in 0..<3 {
            delivery.appLeftScreen()
            await settle()
            await delivery.waitForSync()
        }

        #expect(counter.syncs == 2)
    }

    // Leaving starts a sync that's still waiting for changes to settle
    // rather than leaving it to wait out the delay without background
    // time.
    @Test func leavingStartsASyncWaitingToSettle() async throws {
        let observer = FakeObserver()
        let counter = Counter()
        counter.active = true
        let delivery = makeDelivery(observer, counter: counter, settle: .seconds(600))
        delivery.start(ready: Just(false))

        _ = observer.reportChange()
        await settle()
        counter.active = false
        // Reported as the app leaves the screen: waits to settle.
        _ = observer.reportChange()
        await settle()
        #expect(counter.syncs == 0)

        delivery.appLeftScreen()
        try await waitUntil { counter.syncs == 1 }
        await delivery.waitForSync()
        #expect(counter.syncs == 1)
    }

    // Reports made as the app opened, before iOS counted it as active,
    // wait to settle. Leaving before they have starts their sync at once,
    // while the app still has time.
    @Test func leavingStartsASyncForReportsFromOpening() async throws {
        let observer = FakeObserver()
        let counter = Counter()
        let delivery = makeDelivery(observer, counter: counter, settle: .seconds(600))
        delivery.start(ready: Just(false))

        _ = observer.reportChange()
        await settle()
        #expect(counter.syncs == 0)

        delivery.appLeftScreen()
        try await waitUntil { counter.syncs == 1 }
        await delivery.waitForSync()
        #expect(counter.syncs == 1)
    }

    // A change skipped because the app opened while it settled is synced
    // once the app is left.
    @Test func syncsAChangeSkippedAsTheAppOpenedOnceItIsLeft() async {
        let observer = FakeObserver()
        let counter = Counter()
        counter.activeAnswers = [false, true]
        let delivery = makeDelivery(observer, counter: counter)
        delivery.start(ready: Just(false))

        _ = observer.reportChange()
        await settle()
        await delivery.waitForSync()
        #expect(counter.syncs == 0)

        delivery.appLeftScreen()
        await settle()
        await delivery.waitForSync()
        #expect(counter.syncs == 1)
    }

    // A sync the app or Shortcuts started may have read the type before
    // it changed, so the change gets a sync once that one finishes.
    @Test func syncsAgainAfterASyncThatWasAlreadyRunning() async {
        let observer = FakeObserver()
        let counter = Counter()
        let delivery = makeDelivery(observer, counter: counter, result: { $0 == 1 ? .alreadySyncing : .locked })
        delivery.start(ready: Just(false))

        let report = observer.reportChange()
        await settle()
        await delivery.waitForSync()
        await settle()

        #expect(counter.syncs == 2)
        #expect(counter.waits == 1)
        // iOS could suspend the app during the wait otherwise.
        #expect(counter.heldWhileWaiting == [true])
        #expect(report.done)
    }

    // HealthKit backs off if it isn't told in time, so a slow sync is
    // stopped and the change acknowledged at the deadline.
    @Test func stopsASlowSyncAtTheDeadline() async throws {
        let observer = FakeObserver()
        let counter = Counter()
        let delivery = makeDelivery(observer, counter: counter, deadline: .milliseconds(50)) {
            try? await Task.sleep(for: .seconds(30))
        }
        delivery.start(ready: Just(false))

        let report = observer.reportChange()
        try await waitUntil { report.done }
        await delivery.waitForSync()

        #expect(counter.syncs == 1)
        #expect(counter.cancelled)
    }

    @Test func turnsDeliveryOnAfterTheFullSyncAndOffAfterAReset() async {
        let observer = FakeObserver()
        let ready = CurrentValueSubject<Bool, Never>(false)
        let delivery = makeDelivery(observer, counter: Counter())
        delivery.start(ready: ready)
        await delivery.waitForDeliveryUpdate()

        ready.send(true)
        ready.send(true)
        await delivery.waitForDeliveryUpdate()
        ready.send(false)
        await delivery.waitForDeliveryUpdate()

        #expect(observer.deliveryCalls == ["off", "on 1", "off"])
    }

    // If turning delivery off fails, the state is unknown, so turning it
    // on later clears every type first.
    @Test func clearsEveryTypeAfterAFailedTurnOff() async {
        let observer = FakeObserver()
        observer.disableResults = [false]
        let defaults = freshDefaults()
        defaults.set([heartRateType.identifier], forKey: BackgroundDelivery.wakeTypesKey)
        let ready = CurrentValueSubject<Bool, Never>(false)
        let delivery = makeDelivery(observer, counter: Counter(), defaults: defaults)
        delivery.start(ready: ready)
        await delivery.waitForDeliveryUpdate()
        #expect(defaults.stringArray(forKey: BackgroundDelivery.wakeTypesKey) == nil)

        ready.send(true)
        await delivery.waitForDeliveryUpdate()
        #expect(observer.deliveryCalls == ["off", "off", "on 1"])
    }

    // Asking iOS to wake the app for every type at once got its wake-ups
    // held back for hours, so only a few types wake it. Every type is
    // still observed, so changes sync while the app is in memory.
    @Test func wakesOnlyForTheWakeTypes() async {
        let observer = FakeObserver()
        let delivery = makeDelivery(
            observer, counter: Counter(),
            types: [heartRateType, stepCountType, bloodPressure],
            wakeTypes: [stepCountType, HKQuantityType(.bodyMass)]
        )
        delivery.start(ready: Just(true))
        await delivery.waitForDeliveryUpdate()

        #expect(observer.observed == [heartRateType, stepCountType])
        // Body mass isn't synced here, so it can't wake the app.
        #expect(observer.enabled == [stepCountType])
    }

    // A build that turned on every type left them on. HealthKit can only
    // turn them all off, so that happens once before the wake types go on.
    @Test func turnsOffTypesLeftOnByAnOlderBuild() async {
        let observer = FakeObserver()
        let defaults = freshDefaults()
        let delivery = makeDelivery(observer, counter: Counter(), defaults: defaults)
        delivery.start(ready: Just(true))
        await delivery.waitForDeliveryUpdate()

        #expect(observer.deliveryCalls == ["off", "on 1"])
        #expect(defaults.stringArray(forKey: BackgroundDelivery.wakeTypesKey) == [heartRateType.identifier])
    }

    @Test func turnsOffTypesDroppedFromTheWakeTypes() async {
        let observer = FakeObserver()
        let defaults = freshDefaults()
        defaults.set([heartRateType.identifier, stepCountType.identifier], forKey: BackgroundDelivery.wakeTypesKey)
        let delivery = makeDelivery(observer, counter: Counter(), defaults: defaults)
        delivery.start(ready: Just(true))
        await delivery.waitForDeliveryUpdate()

        #expect(observer.deliveryCalls == ["off", "on 1"])
    }

    // If HealthKit couldn't turn the old types off, the next launch has to
    // try again rather than take the new list as done.
    @Test func retriesTurningOffOldTypesAfterAFailure() async {
        let observer = FakeObserver()
        observer.disableResults = [false]
        let defaults = freshDefaults()
        let first = makeDelivery(observer, counter: Counter(), defaults: defaults)
        first.start(ready: Just(true))
        await first.waitForDeliveryUpdate()
        #expect(defaults.stringArray(forKey: BackgroundDelivery.wakeTypesKey) == nil)

        let second = makeDelivery(observer, counter: Counter(), defaults: defaults)
        second.start(ready: Just(true))
        await second.waitForDeliveryUpdate()
        #expect(observer.deliveryCalls == ["off", "on 1", "off", "on 1"])
        #expect(defaults.stringArray(forKey: BackgroundDelivery.wakeTypesKey) == [heartRateType.identifier])
    }

    // Each launch turns delivery on again, as Apple asks. With the same
    // types nothing is turned off, which would ask iOS for new wake-ups.
    @Test func leavesTheSameWakeTypesOnAtLaunch() async {
        let observer = FakeObserver()
        let defaults = freshDefaults()
        defaults.set([heartRateType.identifier], forKey: BackgroundDelivery.wakeTypesKey)
        let delivery = makeDelivery(observer, counter: Counter(), defaults: defaults)
        delivery.start(ready: Just(true))
        await delivery.waitForDeliveryUpdate()

        #expect(observer.deliveryCalls == ["on 1"])
    }

    // A wake type that isn't synced would never be enabled.
    @Test func everyWakeTypeIsSynced() {
        let synced = HealthKitService().typesToSync
        #expect(BackgroundDelivery.wakeTypes.allSatisfy(synced.contains))
    }

    @Test func startsOnlyOnce() {
        let observer = FakeObserver()
        let ready = CurrentValueSubject<Bool, Never>(true)
        let delivery = makeDelivery(observer, counter: Counter())
        delivery.start(ready: ready)
        delivery.start(ready: Just(false))
        #expect(observer.observed.count == 1)
    }

    // The flag background delivery follows: set by a sync that reaches
    // the end, cleared by a reset or a new destination.
    @Test func viewModelReportsWhenTheFullSyncIsDone() async throws {
        let hk = ScriptedHealthKit()
        hk.needsRequest = false
        hk.append([.add(heartRateSample())], to: heartRateType)
        let anchors = InMemoryAnchorStore()
        let viewModel = ExportViewModel(healthKit: hk, anchors: anchors, destination: RecordingDestination())
        #expect(!viewModel.fullSyncDone)

        _ = await viewModel.startExport().value
        #expect(viewModel.fullSyncDone)
        #expect(ExportViewModel(healthKit: hk, anchors: anchors, destination: RecordingDestination()).fullSyncDone)

        viewModel.resetSyncState()
        #expect(!viewModel.fullSyncDone)
        #expect(!viewModel.hasCompletedFullSync)
    }
}
