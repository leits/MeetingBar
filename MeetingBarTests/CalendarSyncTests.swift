//
//  CalendarSyncTests.swift
//  MeetingBar
//
//  Created by Andrii Leitsius on 12.05.2025.
//  Copyright © 2025 Andrii Leitsius. All rights reserved.
//
import Combine
import Defaults
import XCTest

@testable import MeetingBar

@MainActor
class CalendarSyncTests: BaseTestCase {
    private var cancellables = Set<AnyCancellable>()

    func testInjectedStorePublishesCalendarsAndEvents() {
        // 1) Prepare fakes
        let fakeCal = MBCalendar(title: "Cal A", id: "calA", source: nil, email: nil, color: .black)
        let fakeEvt = makeFakeEvent(
            id: "E1",
            start: Date().addingTimeInterval(60),
            end: Date().addingTimeInterval(3600)
        )
        let fakeStore = FakeEventStore(
            calendars: [fakeCal],
            events: [fakeEvt]
        )

        // 2) Create manager with test initializer
        let manager = CalendarSync(
            provider: fakeStore,
            refreshInterval: 0.05
        )

        // 3) Observe first non-empty values of calendars & events
        let calExpectation = expectation(description: "calendars published")
        manager.$calendars
            .drop(while: \.isEmpty)
            .first()
            .sink { cals in
                XCTAssertEqual(cals, [fakeCal])
                calExpectation.fulfill()
            }
            .store(in: &cancellables)

        let evtExpectation = expectation(description: "events published")
        manager.$events
            .drop(while: \.isEmpty)
            .first()
            .sink { evts in
                XCTAssertEqual(evts, [fakeEvt])
                evtExpectation.fulfill()
            }
            .store(in: &cancellables)

        // 4) Wait
        wait(for: [calExpectation, evtExpectation], timeout: 1.0)
    }

    func testGoogleLifecycleRefreshCoalescesOnlyRecentSuccess() async throws {
        let calendar = MBCalendar(title: "Primary", id: "primary", source: nil, email: nil, color: .black)
        let store = FakeEventStore(calendars: [calendar])
        let repository = CalendarRepository(providerName: .googleCalendar) { _ in store }
        var now = Date()
        let sync = CalendarSync(repository: repository, refreshInterval: 0, now: { now })
        defer { sync.stop() }

        let initial = expectation(description: "initial refresh")
        sync.$providerHealth.drop(while: { $0.lastSuccessfulRefresh == nil }).first()
            .sink { _ in initial.fulfill() }.store(in: &cancellables)
        await fulfillment(of: [initial], timeout: 2)
        XCTAssertEqual(store.fetchCallCount, 1)

        try await Task.sleep(nanoseconds: 250_000_000)
        sync.lifecycleRefreshSubject.send()
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(store.fetchCallCount, 1)

        let manual = expectation(description: "manual refresh is not suppressed")
        sync.$providerHealth.dropFirst().first()
            .sink { _ in manual.fulfill() }.store(in: &cancellables)
        try await sync.refreshSources()
        await fulfillment(of: [manual], timeout: 2)
        XCTAssertEqual(store.fetchCallCount, 2)

        now = now.addingTimeInterval(11)
        try await Task.sleep(nanoseconds: 250_000_000)
        let lifecycle = expectation(description: "lifecycle refresh after coalescing window")
        sync.$providerHealth.dropFirst().first()
            .sink { _ in lifecycle.fulfill() }.store(in: &cancellables)
        sync.lifecycleRefreshSubject.send()
        await fulfillment(of: [lifecycle], timeout: 2)
        XCTAssertEqual(store.fetchCallCount, 3)
    }

    func testGoogleQuotaCooldownSkipsManualRefreshAndRecoversAfterDeadline() async throws {
        let calendar = MBCalendar(title: "Primary", id: "primary", source: nil, email: nil, color: .black)
        let store = FakeEventStore(calendars: [calendar])
        store.stubbedEventsError = GoogleCalendarRateLimitError(statusCode: 429, reason: nil, retryAfter: 600)
        let repository = CalendarRepository(providerName: .googleCalendar) { _ in store }
        var now = Date()
        let sync = CalendarSync(repository: repository, refreshInterval: 0, now: { now })
        defer { sync.stop() }

        let failed = expectation(description: "quota failure")
        sync.$providerHealth.drop(while: { !$0.isStale }).first()
            .sink { _ in failed.fulfill() }.store(in: &cancellables)
        await fulfillment(of: [failed], timeout: 2)
        XCTAssertFalse(sync.providerHealth.authRequired)
        XCTAssertEqual(store.fetchCallCount, 1)

        try await Task.sleep(nanoseconds: 250_000_000)
        try await sync.refreshSources()
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(store.fetchCallCount, 1, "Manual refresh must respect Retry-After")
        XCTAssertTrue(sync.providerHealth.isStale)

        now = now.addingTimeInterval(601)
        store.stubbedEventsError = nil
        let recovered = expectation(description: "refresh recovered")
        sync.$providerHealth.drop(while: { $0.isStale }).first()
            .sink { _ in recovered.fulfill() }.store(in: &cancellables)
        try await sync.refreshSources()
        await fulfillment(of: [recovered], timeout: 2)
        XCTAssertEqual(store.fetchCallCount, 2)
        XCTAssertFalse(sync.providerHealth.isStale)
    }

    func testGooglePollingBudgetsAndEventKitInterval() {
        func delay(_ provider: EventStoreProvider = .googleCalendar,
                   locked: Bool = false, imminent: Bool = false,
                   stale: Bool = false, random: Double = 1) -> TimeInterval {
            CalendarSync.periodicDelay(base: 180, provider: provider,
                                       screenLocked: locked, hasImminentMeeting: imminent,
                                       isStale: stale, randomUnit: random)
        }
        XCTAssertEqual(delay(imminent: true), 180)
        XCTAssertEqual(delay(), 300)
        XCTAssertEqual(delay(locked: true), 900)
        XCTAssertEqual(delay(locked: true, imminent: true), 180)
        XCTAssertEqual(delay(locked: true, stale: true), 180)
        XCTAssertEqual(delay(imminent: true, random: 0), 162, accuracy: 0.01)
        XCTAssertEqual(delay(.macOSEventKit, locked: true, random: 0), 180)
    }

    func testGooglePeriodicRefreshReusesInventoryUntilTTLAndManualBypassesCache() async throws {
        let calendar = MBCalendar(title: "Primary", id: "primary", source: nil, email: nil, color: .black)
        let store = FakeEventStore(calendars: [calendar])
        let repository = CalendarRepository(providerName: .googleCalendar) { _ in store }
        var now = Date()
        let sync = CalendarSync(repository: repository, refreshInterval: 0, now: { now })
        defer { sync.stop() }

        let initial = expectation(description: "initial refresh")
        sync.$providerHealth.drop(while: { $0.lastSuccessfulRefresh == nil }).first()
            .sink { _ in initial.fulfill() }.store(in: &cancellables)
        await fulfillment(of: [initial], timeout: 2)
        XCTAssertEqual(store.fetchCallCount, 1)

        func refresh(periodic: Bool) async throws {
            // Keep this integration test outside the existing 200 ms throttle.
            try await Task.sleep(nanoseconds: 250_000_000)
            let done = expectation(description: "refresh completed")
            sync.$providerHealth.dropFirst().first()
                .sink { _ in done.fulfill() }.store(in: &cancellables)
            if periodic {
                sync.periodicRefreshSubject.send()
            } else {
                try await sync.refreshSources()
            }
            await fulfillment(of: [done], timeout: 2)
        }

        now = now.addingTimeInterval(180)
        try await refresh(periodic: true)
        XCTAssertEqual(store.fetchCallCount, 1)
        XCTAssertEqual(store.fetchedEventCalendarIDs.count, 2)

        now = now.addingTimeInterval(30 * 60)
        try await refresh(periodic: true)
        XCTAssertEqual(store.fetchCallCount, 2)

        try await refresh(periodic: false)
        XCTAssertEqual(store.fetchCallCount, 3)
    }

    func testRefreshPreservesSelectedSharedGoogleCalendars() async throws {
        let primary = MBCalendar(
            title: "Primary", id: "primary", source: nil, email: nil, color: .black)
        let shared = MBCalendar(
            title: "Shared", id: "shared-public", source: nil, email: nil, color: .black)
        Defaults[.eventStoreProvider] = .googleCalendar
        Defaults[.selectedCalendarIDs] = [primary.id, shared.id]
        Defaults[.selectedCalendarIDsByProvider] = [
            EventStoreProvider.googleCalendar.rawValue: [primary.id, shared.id]
        ]
        Defaults[.selectedCalendarIDsByProviderMigrated] = true

        let store = FakeEventStore(calendars: [primary, shared])
        let repository = CalendarRepository(providerName: .googleCalendar) { _ in store }
        let manager = CalendarSync(repository: repository, refreshInterval: 0)

        let initialExp = expectation(description: "initial Google refresh")
        manager.$providerHealth
            .drop(while: { $0.lastSuccessfulRefresh == nil })
            .first()
            .sink { _ in initialExp.fulfill() }
            .store(in: &cancellables)
        await fulfillment(of: [initialExp], timeout: 1.0)

        XCTAssertEqual(
            Set(store.fetchedEventCalendarIDs.last ?? []),
            Set([primary.id, shared.id])
        )

        try await Task.sleep(nanoseconds: 250_000_000)
        let refreshExp = expectation(description: "manual Google refresh")
        manager.$providerHealth
            .dropFirst()
            .first()
            .sink { _ in refreshExp.fulfill() }
            .store(in: &cancellables)

        try await manager.refreshSources()
        await fulfillment(of: [refreshExp], timeout: 1.0)

        XCTAssertEqual(
            AppSettings.selectedCalendarIDs(for: .googleCalendar),
            [primary.id, shared.id]
        )
        XCTAssertEqual(
            Set(store.fetchedEventCalendarIDs.last ?? []),
            Set([primary.id, shared.id])
        )
    }
}

@MainActor class CalendarSyncSwitchProviderTests: BaseTestCase {

    private var cancellables = Set<AnyCancellable>()

    func testSwitchProviderPublishesNewEvents() async throws {
        // Arrange: two fake stores with different events
        let firstEvent = makeFakeEvent(
            id: "A",
            start: Date(),
            end: Date().addingTimeInterval(3600)
        )
        let secondEvent = makeFakeEvent(
            id: "B",
            start: Date().addingTimeInterval(7200),
            end: Date().addingTimeInterval(10_800)
        )

        let storeA = FakeEventStore(events: [firstEvent])
        let storeB = FakeEventStore(events: [secondEvent])

        // Start CalendarSync with Store A
        let manager = CalendarSync(provider: storeA, refreshInterval: 0)

        // Expect the first publication to contain [firstEvent]
        let initialExp = expectation(description: "initial events")
        manager.$events
            .drop(while: \.isEmpty)
            .first()  // Failure == Never
            .sink(
                receiveCompletion: { _ in },
                receiveValue: { events in
                    XCTAssertEqual(events, [firstEvent])
                    initialExp.fulfill()
                }
            )
            .store(in: &cancellables)

        await fulfillment(of: [initialExp], timeout: 1.0)

        // Prepare second expectation BEFORE switching the store
        let switchedExp = expectation(description: "events after switch")
        manager.$events
            .dropFirst()  // skip current value
            .first()
            .sink(
                receiveCompletion: { _ in },
                receiveValue: { events in
                    XCTAssertEqual(events, [secondEvent])
                    switchedExp.fulfill()
                }
            )
            .store(in: &cancellables)

        // Act: replace the provider and trigger refresh
        manager.repository = CalendarRepository(store: storeB)
        try await manager.refreshSources()  // sends refreshSubject

        await fulfillment(of: [switchedExp], timeout: 1.0)

    }

    func testStoreChangeSubscriptionDoesNotStackAfterProviderSwitches() async throws {
        let calendar = MBCalendar(title: "C", id: "c1", source: nil, email: nil, color: .black)
        let store = FakeEventStore(calendars: [calendar])
        let repository = CalendarRepository(providerName: .macOSEventKit) { _ in store }
        let manager = CalendarSync(repository: repository, refreshInterval: 0)

        let initialExp = expectation(description: "initial refresh completed")
        manager.$providerHealth
            .drop(while: { $0.lastAttemptedRefresh == nil })
            .first()
            .sink { _ in initialExp.fulfill() }
            .store(in: &cancellables)
        await fulfillment(of: [initialExp], timeout: 1.0)

        _ = await manager.changeEventStoreProvider(.googleCalendar)
        _ = await manager.changeEventStoreProvider(.macOSEventKit)

        let countBeforeStoreChange = store.refreshSourcesCallCount
        manager.repository.storeChanged.send()
        try await Task.sleep(nanoseconds: 300_000_000)

        XCTAssertEqual(
            store.refreshSourcesCallCount - countBeforeStoreChange,
            1,
            "one store-change notification should trigger one refreshSources call")
    }

    func testRepositoryCancelsProviderOperationsWhenSwitchingAndStopping() async throws {
        let storeA = FakeEventStore()
        let storeB = FakeEventStore(calendars: [
            MBCalendar(
                title: "Google",
                id: "google",
                source: nil,
                email: nil,
                color: .black
            )
        ])
        let repository = CalendarRepository(providerName: .macOSEventKit) { provider in
            provider == .macOSEventKit ? storeA : storeB
        }

        _ = try await repository.switchProvider(to: .googleCalendar)

        XCTAssertEqual(storeA.cancelPendingOperationsCallCount, 1)
        XCTAssertEqual(storeB.cancelPendingOperationsCallCount, 0)

        repository.stop()

        XCTAssertEqual(storeB.cancelPendingOperationsCallCount, 1)
    }

    func testCancelledSwitchPreservesProviderAndSelectedCalendars() async {
        let eventKitCalendar = MBCalendar(
            title: "EventKit",
            id: "eventkit",
            source: nil,
            email: nil,
            color: .black
        )
        Defaults[.eventStoreProvider] = .macOSEventKit
        Defaults[.selectedCalendarIDs] = [eventKitCalendar.id]
        Defaults[.selectedCalendarIDsByProvider] = [
            EventStoreProvider.macOSEventKit.rawValue: [eventKitCalendar.id],
            EventStoreProvider.googleCalendar.rawValue: ["google-previous"]
        ]
        Defaults[.selectedCalendarIDsByProviderMigrated] = true

        let eventKitStore = FakeEventStore(calendars: [eventKitCalendar])
        let googleStore = FakeEventStore()
        googleStore.stubbedSignInError = AuthError.cancelled
        let repository = CalendarRepository(providerName: .macOSEventKit) { provider in
            provider == .macOSEventKit ? eventKitStore : googleStore
        }
        let manager = CalendarSync(repository: repository, refreshInterval: 0)

        let result = await manager.changeEventStoreProvider(.googleCalendar)

        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(repository.activeProviderName, .macOSEventKit)
        XCTAssertEqual(Defaults[.eventStoreProvider], .macOSEventKit)
        XCTAssertEqual(Defaults[.selectedCalendarIDs], [eventKitCalendar.id])
        XCTAssertEqual(
            AppSettings.selectedCalendarIDs(for: .macOSEventKit),
            [eventKitCalendar.id]
        )
        XCTAssertEqual(
            AppSettings.selectedCalendarIDs(for: .googleCalendar),
            ["google-previous"]
        )
        XCTAssertEqual(eventKitStore.cancelPendingOperationsCallCount, 0)
    }

    func testFailedSwitchPreservesProviderAndProviderScopedSelections() async {
        let eventKitCalendar = MBCalendar(
            title: "EventKit",
            id: "eventkit",
            source: nil,
            email: nil,
            color: .black
        )
        Defaults[.eventStoreProvider] = .macOSEventKit
        Defaults[.selectedCalendarIDs] = [eventKitCalendar.id]
        Defaults[.selectedCalendarIDsByProvider] = [
            EventStoreProvider.macOSEventKit.rawValue: [eventKitCalendar.id],
            EventStoreProvider.googleCalendar.rawValue: ["google-previous"]
        ]
        Defaults[.selectedCalendarIDsByProviderMigrated] = true

        let eventKitStore = FakeEventStore(calendars: [eventKitCalendar])
        let googleStore = FakeEventStore()
        googleStore.stubbedSignInError = AuthError.refreshFailed
        let repository = CalendarRepository(providerName: .macOSEventKit) { provider in
            provider == .macOSEventKit ? eventKitStore : googleStore
        }
        let manager = CalendarSync(repository: repository, refreshInterval: 0)

        let result = await manager.changeEventStoreProvider(.googleCalendar)

        XCTAssertEqual(result, .failed("Google Calendar token refresh failed"))
        XCTAssertEqual(repository.activeProviderName, .macOSEventKit)
        XCTAssertEqual(Defaults[.eventStoreProvider], .macOSEventKit)
        XCTAssertEqual(Defaults[.selectedCalendarIDs], [eventKitCalendar.id])
        XCTAssertEqual(
            AppSettings.selectedCalendarIDs(for: .macOSEventKit),
            [eventKitCalendar.id]
        )
        XCTAssertEqual(
            AppSettings.selectedCalendarIDs(for: .googleCalendar),
            ["google-previous"]
        )
        XCTAssertFalse(manager.providerHealth.authRequired)
        XCTAssertTrue(manager.providerHealth.isStale)
    }

    func testSuccessfulSwitchRestoresProviderScopedCalendarSelections() async {
        let eventKitCalendar = MBCalendar(
            title: "EventKit",
            id: "eventkit",
            source: nil,
            email: nil,
            color: .black
        )
        let googleCalendar = MBCalendar(
            title: "Google",
            id: "google",
            source: nil,
            email: nil,
            color: .black
        )
        Defaults[.eventStoreProvider] = .macOSEventKit
        Defaults[.selectedCalendarIDs] = [eventKitCalendar.id]

        let eventKitStore = FakeEventStore(calendars: [eventKitCalendar])
        let googleStore = FakeEventStore(calendars: [googleCalendar])
        let repository = CalendarRepository(providerName: .macOSEventKit) { provider in
            provider == .macOSEventKit ? eventKitStore : googleStore
        }
        let manager = CalendarSync(repository: repository, refreshInterval: 0)

        let googleResult = await manager.changeEventStoreProvider(.googleCalendar)
        XCTAssertEqual(googleResult, .success)
        XCTAssertTrue(Defaults[.selectedCalendarIDs].isEmpty)
        AppSettings.setCalendarSelection(id: googleCalendar.id, selected: true)

        let eventKitResult = await manager.changeEventStoreProvider(.macOSEventKit)
        XCTAssertEqual(eventKitResult, .success)
        XCTAssertEqual(Defaults[.selectedCalendarIDs], [eventKitCalendar.id])
        XCTAssertEqual(
            AppSettings.selectedCalendarIDs(for: .googleCalendar),
            [googleCalendar.id]
        )
    }

    func testGoogleSwitchWithNoCalendarsPreservesCurrentProvider() async {
        let eventKitCalendar = MBCalendar(
            title: "EventKit",
            id: "eventkit",
            source: nil,
            email: nil,
            color: .black
        )
        Defaults[.eventStoreProvider] = .macOSEventKit
        Defaults[.selectedCalendarIDs] = [eventKitCalendar.id]

        let eventKitStore = FakeEventStore(calendars: [eventKitCalendar])
        let googleStore = FakeEventStore(calendars: [])
        let repository = CalendarRepository(providerName: .macOSEventKit) { provider in
            provider == .macOSEventKit ? eventKitStore : googleStore
        }
        let manager = CalendarSync(repository: repository, refreshInterval: 0)

        let result = await manager.changeEventStoreProvider(.googleCalendar)

        XCTAssertEqual(result, .failed("Google Calendar did not return any calendars"))
        XCTAssertEqual(repository.activeProviderName, .macOSEventKit)
        XCTAssertEqual(Defaults[.eventStoreProvider], .macOSEventKit)
        XCTAssertEqual(Defaults[.selectedCalendarIDs], [eventKitCalendar.id])
    }

    func testCalendarSyncStopCancelsActiveProviderOperations() {
        let store = FakeEventStore()
        let manager = CalendarSync(provider: store, refreshInterval: 0)

        manager.stop()

        XCTAssertEqual(store.cancelPendingOperationsCallCount, 1)
    }
}

@MainActor
final class FailedRefreshTests: BaseTestCase {
    private var cancellables = Set<AnyCancellable>()

    private let fakeCal = MBCalendar(
        title: "Cal", id: "calA", source: nil, email: nil, color: .black)

    func test_failedRefreshPreservesExistingCalendars() async throws {
        let store = FakeEventStore(calendars: [fakeCal])
        let manager = CalendarSync(provider: store, refreshInterval: 0)

        let initialExp = expectation(description: "initial calendars loaded")
        manager.$calendars.drop(while: \.isEmpty).first()
            .sink { _ in initialExp.fulfill() }
            .store(in: &cancellables)
        await fulfillment(of: [initialExp], timeout: 1.0)

        store.stubbedError = NSError(domain: "test", code: 1)

        let preservedExp = expectation(description: "calendars preserved after failure")
        manager.$calendars.dropFirst().first()
            .sink { cals in
                XCTAssertEqual(
                    cals, [self.fakeCal], "calendars must not be cleared on refresh failure")
                preservedExp.fulfill()
            }
            .store(in: &cancellables)

        try await manager.refreshSources()
        await fulfillment(of: [preservedExp], timeout: 1.0)
    }

    func test_failedRefreshPreservesExistingEvents() async throws {
        let fakeEvt = makeFakeEvent(
            id: "E1", start: Date().addingTimeInterval(60), end: Date().addingTimeInterval(3600))
        let store = FakeEventStore(calendars: [fakeCal], events: [fakeEvt])

        Defaults[.selectedCalendarIDs] = ["calA"]
        let manager = CalendarSync(provider: store, refreshInterval: 0)

        let initialExp = expectation(description: "initial events loaded")
        manager.$events.drop(while: \.isEmpty).first()
            .sink { _ in initialExp.fulfill() }
            .store(in: &cancellables)
        await fulfillment(of: [initialExp], timeout: 1.0)

        store.stubbedError = NSError(domain: "test", code: 1)

        let preservedExp = expectation(description: "events preserved after failure")
        manager.$events.dropFirst().first()
            .sink { evts in
                XCTAssertEqual(
                    evts, [fakeEvt], "events must be the exact preserved set after refresh failure")
                preservedExp.fulfill()
            }
            .store(in: &cancellables)

        try await manager.refreshSources()
        await fulfillment(of: [preservedExp], timeout: 1.0)
    }

    func test_timedOutRefreshPreservesEventsAndNextRefreshRecovers() async throws {
        let previousEvent = makeFakeEvent(
            id: "OLD",
            start: Date().addingTimeInterval(60),
            end: Date().addingTimeInterval(3600)
        )
        let recoveredEvent = makeFakeEvent(
            id: "NEW",
            start: Date().addingTimeInterval(120),
            end: Date().addingTimeInterval(3600)
        )
        let store = FakeEventStore(calendars: [fakeCal], events: [previousEvent])
        Defaults[.selectedCalendarIDs] = [fakeCal.id]
        let manager = CalendarSync(
            provider: store,
            refreshInterval: 0,
            refreshTimeout: 0.05
        )

        let initialExp = expectation(description: "initial events loaded")
        manager.$events
            .drop(while: { $0 != [previousEvent] })
            .first()
            .sink { _ in initialExp.fulfill() }
            .store(in: &cancellables)
        await fulfillment(of: [initialExp], timeout: 1.0)

        store.fetchDelay = 0.2
        let staleExp = expectation(description: "timed out refresh marks data stale")
        manager.$providerHealth
            .drop(while: { !$0.isStale })
            .first()
            .sink { health in
                XCTAssertTrue(health.lastErrorDescription?.contains("did not finish") == true)
                staleExp.fulfill()
            }
            .store(in: &cancellables)

        try await manager.refreshSources()
        await fulfillment(of: [staleExp], timeout: 1.0)

        XCTAssertEqual(manager.events, [previousEvent])
        XCTAssertTrue(manager.providerHealth.isStale)
        let fetchCountAfterTimeout = store.fetchCallCount

        // CalendarSync throttles triggers for 200 ms. Move beyond that window
        // so this is a distinct refresh cycle, matching a later manual/network trigger.
        try await Task.sleep(nanoseconds: 250_000_000)
        store.fetchDelay = 0
        store.stubbedEvents = [recoveredEvent]

        let recoveredEventsExp = expectation(description: "next refresh publishes recovered events")
        manager.$events
            .drop(while: { $0 != [recoveredEvent] })
            .first()
            .sink { _ in recoveredEventsExp.fulfill() }
            .store(in: &cancellables)
        let healthyExp = expectation(description: "next refresh clears stale health")
        manager.$providerHealth
            .drop(while: { $0.isStale || $0.lastSuccessfulRefresh == nil })
            .first()
            .sink { _ in healthyExp.fulfill() }
            .store(in: &cancellables)

        try await manager.refreshSources()
        await fulfillment(of: [recoveredEventsExp, healthyExp], timeout: 1.0)

        XCTAssertEqual(manager.events, [recoveredEvent])
        XCTAssertFalse(manager.providerHealth.isStale)
        XCTAssertGreaterThan(store.fetchCallCount, fetchCountAfterTimeout)
    }

    func test_failedInitialRefreshDoesNotCrash() {
        let store = FakeEventStore()
        store.stubbedError = NSError(domain: "test", code: 1)
        let manager = CalendarSync(provider: store, refreshInterval: 0)

        let exp = expectation(description: "brief wait after failed initial refresh")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exp.fulfill() }
        wait(for: [exp], timeout: 1.0)

        XCTAssertEqual(manager.calendars, [])
        XCTAssertEqual(manager.events, [])
    }
}

@MainActor
final class RefreshCoalescingTests: BaseTestCase {
    private var cancellables = Set<AnyCancellable>()

    func test_rapidTriggersResultInSingleFetch() async throws {
        let fakeCal = MBCalendar(title: "Cal", id: "calA", source: nil, email: nil, color: .black)
        let store = FakeEventStore(calendars: [fakeCal])
        store.fetchDelay = 0.2  // slow enough that the fetch is still running when the rapid triggers arrive

        let manager = CalendarSync(provider: store, refreshInterval: 0)

        let initialExp = expectation(description: "initial load")
        manager.$calendars.drop(while: \.isEmpty).first()
            .sink { _ in initialExp.fulfill() }
            .store(in: &cancellables)
        await fulfillment(of: [initialExp], timeout: 2.0)

        let countBefore = store.fetchCallCount

        // Fire three triggers in rapid succession — only the first should start a fetch
        manager.refreshSubject.send()
        manager.refreshSubject.send()
        manager.refreshSubject.send()

        // Wait longer than fetchDelay so the single fetch can complete
        try await Task.sleep(nanoseconds: 400_000_000)

        XCTAssertEqual(
            store.fetchCallCount - countBefore, 1,
            "only one fetch should run despite three triggers")
    }
}

@MainActor
final class RefreshTriggerTests: BaseTestCase {

    private var cancellables = Set<AnyCancellable>()

    func test_eventsRefreshWhenShowEventsPeriodChanges() {
        // Fake store that can swap its stubbed events on the fly
        let first = makeFakeEvent(
            id: "P-A",
            start: .init(),
            end: .init().addingTimeInterval(60))
        let second = makeFakeEvent(
            id: "P-B",
            start: .init().addingTimeInterval(120),
            end: .init().addingTimeInterval(240))

        let store = FakeEventStore(events: [first])

        // Start with `.today`
        Defaults[.showEventsForPeriod] = .today
        let manager = CalendarSync(provider: store, refreshInterval: 0)

        // Expect initial publication with [first]
        let initialExp = expectation(description: "initial events")
        manager.$events
            .drop(while: \.isEmpty)
            .first()
            .sink { events in
                XCTAssertEqual(events, [first])
                initialExp.fulfill()
            }
            .store(in: &cancellables)

        wait(for: [initialExp], timeout: 1.0)

        // Prepare expectation BEFORE flipping the Default
        let switchedExp = expectation(description: "events after period change")
        manager.$events
            .dropFirst()  // skip current value
            .first()
            .sink { events in
                XCTAssertEqual(events, [second])
                switchedExp.fulfill()
            }
            .store(in: &cancellables)

        // ↻ Mutate store, then toggle Default → Combine trigger fires
        store.stubbedEvents = [second]
        Defaults[.showEventsForPeriod] = .today_n_tomorrow

        wait(for: [switchedExp], timeout: 1.0)
    }

    func test_refreshSourcesPublishesEvents() async throws {
        let ev = makeFakeEvent(
            id: "R",
            start: .init(),
            end: .init().addingTimeInterval(60))
        let store = FakeEventStore(events: [ev])
        let manager = CalendarSync(provider: store, refreshInterval: 0)

        // Expectation BEFORE calling refreshSources()
        let exp = expectation(description: "events after manual refresh")
        manager.$events
            .dropFirst()  // skip the initial []
            .first()  // grab only the first non-empty publish
            .sink { events in
                XCTAssertEqual(events, [ev])
                exp.fulfill()
            }
            .store(in: &cancellables)

        // Act
        try await manager.refreshSources()

        await fulfillment(of: [exp], timeout: 1)
    }
}

@MainActor
final class ProviderHealthTests: BaseTestCase {
    private var cancellables = Set<AnyCancellable>()

    func test_successfulRefreshClearsError() async throws {
        let store = FakeEventStore(calendars: [
            MBCalendar(title: "C", id: "c1", source: nil, email: nil, color: .black)
        ])
        let manager = CalendarSync(provider: store, refreshInterval: 0)

        let exp = expectation(description: "health after success")
        manager.$providerHealth
            .drop(while: { $0.lastAttemptedRefresh == nil })
            .first()
            .sink { health in
                XCTAssertNotNil(health.lastSuccessfulRefresh)
                XCTAssertNil(health.lastErrorDescription)
                XCTAssertFalse(health.isStale)
                XCTAssertFalse(health.authRequired)
                exp.fulfill()
            }
            .store(in: &cancellables)

        await fulfillment(of: [exp], timeout: 1.0)
    }

    func test_failedRefreshSetsErrorAndPreservesLastSuccess() async throws {
        let store = FakeEventStore(calendars: [
            MBCalendar(title: "C", id: "c1", source: nil, email: nil, color: .black)
        ])
        let manager = CalendarSync(provider: store, refreshInterval: 0)

        let initialExp = expectation(description: "initial success")
        manager.$providerHealth
            .drop(while: { $0.lastSuccessfulRefresh == nil })
            .first()
            .sink { _ in initialExp.fulfill() }
            .store(in: &cancellables)
        await fulfillment(of: [initialExp], timeout: 1.0)

        let lastSuccess = manager.providerHealth.lastSuccessfulRefresh
        store.stubbedError = NSError(
            domain: "test", code: 42, userInfo: [NSLocalizedDescriptionKey: "network gone"])

        let failExp = expectation(description: "health after failure")
        manager.$providerHealth
            .dropFirst()
            .first()
            .sink { health in
                XCTAssertEqual(
                    health.lastSuccessfulRefresh, lastSuccess,
                    "prior success date must be preserved")
                XCTAssertNotNil(health.lastErrorDescription)
                XCTAssertTrue(health.isStale)
                XCTAssertFalse(health.authRequired)
                failExp.fulfill()
            }
            .store(in: &cancellables)

        try await manager.refreshSources()
        await fulfillment(of: [failExp], timeout: 1.0)
    }

    func test_authErrorSetsAuthRequired() {
        let attempted = Date()
        let health = ProviderHealth.failure(
            previous: ProviderHealth(lastSuccessfulRefresh: attempted.addingTimeInterval(-60)),
            attempted: attempted,
            error: AuthError.notSignedIn
        )

        XCTAssertTrue(health.authRequired)
        XCTAssertTrue(health.isStale)
        XCTAssertEqual(health.lastErrorDescription, "Google Calendar authorization is required")
    }

    func test_eventKitReadPermissionFailureIsNotGoogleAuth() {
        let lastSuccess = Date(timeIntervalSince1970: 1_700_000_000)
        let health = ProviderHealth.failure(
            previous: ProviderHealth(lastSuccessfulRefresh: lastSuccess),
            attempted: lastSuccess.addingTimeInterval(60),
            error: CalendarSyncError.eventFetchFailed(EventKitReadAccessError.denied)
        )
        XCTAssertTrue(health.calendarPermissionRequired)
        XCTAssertFalse(health.authRequired)
        XCTAssertTrue(health.isStale)
        XCTAssertEqual(health.lastSuccessfulRefresh, lastSuccess)
        XCTAssertNotNil(health.lastErrorDescription)
        XCTAssertFalse(ProviderHealth.success(attempted: lastSuccess).calendarPermissionRequired)
    }

    func test_wrappedAuthErrorSetsAuthRequired() {
        let attempted = Date()
        let previousSuccess = attempted.addingTimeInterval(-60)
        let health = ProviderHealth.failure(
            previous: ProviderHealth(lastSuccessfulRefresh: previousSuccess),
            attempted: attempted,
            error: CalendarSyncError.eventFetchFailed(AuthError.notSignedIn)
        )

        XCTAssertTrue(health.authRequired)
        XCTAssertEqual(health.lastSuccessfulRefresh, previousSuccess)
    }

    func test_googleUnauthorizedErrorSetsAuthRequired() {
        let attempted = Date()
        let previousSuccess = attempted.addingTimeInterval(-60)
        let url = URL(string: "https://www.googleapis.com/calendar/v3/users/me/calendarList")!
        let health = ProviderHealth.failure(
            previous: ProviderHealth(lastSuccessfulRefresh: previousSuccess),
            attempted: attempted,
            error: GoogleCalendarError.unauthorized(url)
        )

        XCTAssertTrue(health.authRequired)
        XCTAssertTrue(health.isStale)
        XCTAssertEqual(health.lastSuccessfulRefresh, previousSuccess)
    }

    func test_googleForbiddenCalendarDoesNotSetAuthRequired() {
        let attempted = Date()
        let previousSuccess = attempted.addingTimeInterval(-60)
        let url = URL(string: "https://www.googleapis.com/calendar/v3/calendars/bad/events")!
        let health = ProviderHealth.failure(
            previous: ProviderHealth(lastSuccessfulRefresh: previousSuccess),
            attempted: attempted,
            error: GoogleCalendarError.forbiddenCalendar(calendarID: "bad", url: url)
        )

        XCTAssertFalse(health.authRequired)
        XCTAssertTrue(health.isStale)
        XCTAssertEqual(health.lastSuccessfulRefresh, previousSuccess)
    }

    func test_genericFailureIsStaleButNotAuthRequired() {
        let attempted = Date()
        let previousSuccess = attempted.addingTimeInterval(-60)
        let health = ProviderHealth.failure(
            previous: ProviderHealth(lastSuccessfulRefresh: previousSuccess),
            attempted: attempted,
            error: NSError(domain: "network", code: -1009)
        )

        XCTAssertFalse(health.authRequired)
        XCTAssertTrue(health.isStale)
        XCTAssertEqual(health.lastSuccessfulRefresh, previousSuccess)
    }

    func test_invalidPaginationKeepsLastSuccessAndDoesNotRequireReconnect() {
        let attempted = Date()
        let previousSuccess = attempted.addingTimeInterval(-60)
        let url = URL(string: "https://www.googleapis.com/calendar/v3/users/me/calendarList")!
        let error = GoogleCalendarError.invalidPagination(url)
        let health = ProviderHealth.failure(
            previous: ProviderHealth(lastSuccessfulRefresh: previousSuccess),
            attempted: attempted,
            error: CalendarSyncError.eventFetchFailed(error)
        )

        XCTAssertFalse(health.authRequired)
        XCTAssertTrue(health.isStale)
        XCTAssertEqual(health.lastSuccessfulRefresh, previousSuccess)
        XCTAssertEqual(health.lastErrorDescription, error.errorDescription)
    }

    func test_refreshFailureIsStaleButDoesNotRequireReauthorization() {
        let attempted = Date()
        let previousSuccess = attempted.addingTimeInterval(-60)
        let health = ProviderHealth.failure(
            previous: ProviderHealth(lastSuccessfulRefresh: previousSuccess),
            attempted: attempted,
            error: AuthError.refreshFailed
        )

        XCTAssertFalse(health.authRequired)
        XCTAssertTrue(health.isStale)
        XCTAssertEqual(health.lastSuccessfulRefresh, previousSuccess)
        XCTAssertEqual(health.lastErrorDescription, "Google Calendar token refresh failed")
    }

    func test_eventFetchAuthFailurePreservesDataAndMarksAuthRequired() async throws {
        let calendar = MBCalendar(title: "C", id: "c1", source: nil, email: nil, color: .black)
        let event = makeFakeEvent(
            id: "auth",
            start: Date().addingTimeInterval(60),
            end: Date().addingTimeInterval(3600)
        )
        let store = FakeEventStore(calendars: [calendar], events: [event])
        Defaults[.selectedCalendarIDs] = [calendar.id]
        let manager = CalendarSync(provider: store, refreshInterval: 0)

        let initialExp = expectation(description: "initial success")
        manager.$providerHealth
            .drop(while: { $0.lastSuccessfulRefresh == nil })
            .first()
            .sink { _ in initialExp.fulfill() }
            .store(in: &cancellables)
        await fulfillment(of: [initialExp], timeout: 1.0)

        let lastSuccess = manager.providerHealth.lastSuccessfulRefresh
        store.stubbedEventsError = AuthError.notSignedIn

        let failureExp = expectation(description: "event fetch failure health")
        manager.$providerHealth
            .dropFirst()
            .first()
            .sink { health in
                XCTAssertEqual(health.lastSuccessfulRefresh, lastSuccess)
                XCTAssertTrue(health.authRequired)
                XCTAssertTrue(health.isStale)
                XCTAssertEqual(
                    health.lastErrorDescription, "Google Calendar authorization is required")
                failureExp.fulfill()
            }
            .store(in: &cancellables)

        try await manager.refreshSources()
        await fulfillment(of: [failureExp], timeout: 1.0)

        XCTAssertEqual(manager.calendars, [calendar])
        XCTAssertEqual(manager.events, [event])
    }

    func test_providerSwitchSignInFailureMarksProviderHealthAuthRequired() async throws {
        let calendar = MBCalendar(title: "C", id: "c1", source: nil, email: nil, color: .black)
        let store = FakeEventStore(calendars: [calendar])
        let repository = CalendarRepository(providerName: .macOSEventKit) { _ in store }
        let manager = CalendarSync(repository: repository, refreshInterval: 0)

        let initialExp = expectation(description: "initial success")
        manager.$providerHealth
            .drop(while: { $0.lastSuccessfulRefresh == nil })
            .first()
            .sink { _ in initialExp.fulfill() }
            .store(in: &cancellables)
        await fulfillment(of: [initialExp], timeout: 1.0)

        let lastSuccess = manager.providerHealth.lastSuccessfulRefresh
        store.stubbedSignInError = AuthError.notSignedIn

        let result = await manager.changeEventStoreProvider(.googleCalendar)

        XCTAssertEqual(
            result,
            .authRequired("Google Calendar authorization is required")
        )
        XCTAssertEqual(manager.providerHealth.lastSuccessfulRefresh, lastSuccess)
        XCTAssertNotNil(manager.providerHealth.lastAttemptedRefresh)
        XCTAssertEqual(
            manager.providerHealth.lastErrorDescription,
            "Google Calendar authorization is required"
        )
        XCTAssertTrue(manager.providerHealth.isStale)
        XCTAssertTrue(manager.providerHealth.authRequired)
    }
}

@MainActor
final class ConcurrentProviderSwitchTests: BaseTestCase {
    func testSupersededSignInDoesNotReplaceSelectedProviderOrMarkStale() async throws {
        let gate = ProviderSignInGate()
        let currentStore = FakeEventStore(calendars: [
            MBCalendar(title: "Local", id: "local", source: nil, email: nil, color: .black)
        ])
        let pendingStore = SuspendedSignInEventStore(gate: gate)
        Defaults[.eventStoreProvider] = .macOSEventKit
        Defaults[.selectedCalendarIDs] = ["local"]

        let repository = CalendarRepository(providerName: .macOSEventKit) { name -> EventStore in
            if name == .googleCalendar { return pendingStore }
            return currentStore
        }
        let sync = CalendarSync(repository: repository, refreshInterval: 0)
        let outdatedSwitch = Task { await sync.changeEventStoreProvider(.googleCalendar) }
        await gate.waitUntilEntered()

        // A newer provider choice wins, even if the earlier OAuth callback
        // completes later, after the second selection has committed.
        let currentChoice = await sync.changeEventStoreProvider(.macOSEventKit)
        XCTAssertEqual(currentChoice, .success)
        XCTAssertEqual(pendingStore.cancelPendingOperationsCallCount, 1)
        await gate.release()
        let superseded = await outdatedSwitch.value

        XCTAssertEqual(superseded, .cancelled)
        XCTAssertEqual(repository.activeProviderName, .macOSEventKit)
        XCTAssertEqual(Defaults[.eventStoreProvider], .macOSEventKit)
        XCTAssertEqual(Defaults[.selectedCalendarIDs], ["local"])
        XCTAssertFalse(sync.providerHealth.authRequired)
        XCTAssertFalse(sync.providerHealth.isStale)
        sync.stop()
    }

    func testOlderGoogleSwitchCannotCancelNewerGoogleSignIn() async throws {
        let gate = ProviderAttemptSequenceGate()
        let google = SequencedSignInEventStore(gate: gate)
        let local = FakeEventStore(calendars: [
            MBCalendar(title: "Local", id: "local", source: nil, email: nil, color: .black)
        ])
        let repository = CalendarRepository(providerName: .macOSEventKit) { provider -> EventStore in
            provider == .googleCalendar ? google : local
        }

        let first = Task { try await repository.switchProvider(to: .googleCalendar) }
        await gate.waitForAttempt(1)
        let second = try await repository.switchProvider(to: .macOSEventKit)
        XCTAssertEqual(second.map(\.id), ["local"])
        XCTAssertEqual(google.cancelCount, 1)

        let third = Task { try await repository.switchProvider(to: .googleCalendar) }
        await gate.waitForAttempt(2)
        await gate.release(1)

        do {
            _ = try await first.value
            XCTFail("Superseded switch must not commit")
        } catch is CancellationError {
            // Expected: old task may finish, but must not cancel attempt 2.
        }
        XCTAssertEqual(google.cancelCount, 1)
        await gate.release(2)
        let calendars = try await third.value
        XCTAssertEqual(calendars.map(\.id), ["google"])
        XCTAssertEqual(repository.activeProviderName, .googleCalendar)
        repository.stop()
    }

    func testReauthorizationCancelledDuringSignOutNeverRestartsSignIn() async throws {
        let signOutGate = ProviderSignOutGate()
        let google = DelayedSignOutEventStore(gate: signOutGate)
        let local = FakeEventStore(calendars: [
            MBCalendar(title: "Local", id: "local", source: nil, email: nil, color: .black)
        ])
        let repository = CalendarRepository(providerName: .googleCalendar) { provider -> EventStore in
            provider == .googleCalendar ? google : local
        }

        let first = Task {
            try await repository.switchProvider(to: .googleCalendar, signOutCurrent: true)
        }
        await signOutGate.waitUntilStarted()
        _ = try await repository.switchProvider(to: .macOSEventKit)
        await signOutGate.release()

        do {
            _ = try await first.value
            XCTFail("Superseded sign-out must not start another sign-in")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertEqual(google.signInCount, 0)
        XCTAssertEqual(repository.activeProviderName, .macOSEventKit)
        repository.stop()
    }

    func testStaleSwitchCannotCommitAfterPreviousProviderSignOutCompletes() async throws {
        let gate = ProviderSignOutGate()
        let google = DelayedSignOutEventStore(gate: gate)
        let local = FakeEventStore(calendars: [
            MBCalendar(title: "Local", id: "local", source: nil, email: nil, color: .black)
        ])
        let repository = CalendarRepository(providerName: .googleCalendar) { provider -> EventStore in
            provider == .googleCalendar ? google : local
        }

        let outdated = Task {
            try await repository.switchProvider(to: .macOSEventKit, signOutCurrent: true)
        }
        await gate.waitUntilStarted()
        let current = try await repository.switchProvider(to: .googleCalendar)
        XCTAssertEqual(current.map(\.id), ["google"])
        await gate.release()

        do {
            _ = try await outdated.value
            XCTFail("A superseded switch must not commit after sign-out finishes")
        } catch is CancellationError {
            // The new selection remains authoritative.
        }
        XCTAssertEqual(repository.activeProviderName, .googleCalendar)
        // Cancellation may be requested both when superseding and when the old
        // task settles; only the final selected provider is the contract.
        repository.stop()
    }

    func testSwitchWithSignOutRetiresOldProviderOnlyAfterNewOneLoads() async throws {
        let old = FakeEventStore(calendars: [
            MBCalendar(title: "Local", id: "local", source: nil, email: nil, color: .black)
        ])
        let next = FakeEventStore(calendars: [
            MBCalendar(title: "Google", id: "google", source: nil, email: nil, color: .black)
        ])
        let repository = CalendarRepository(providerName: .macOSEventKit) { provider in
            provider == .macOSEventKit ? old : next
        }

        let calendars = try await repository.switchProvider(
            to: .googleCalendar, signOutCurrent: true
        )

        XCTAssertEqual(calendars.map(\.id), ["google"])
        XCTAssertEqual(repository.activeProviderName, .googleCalendar)
        XCTAssertEqual(old.signOutCallCount, 1)
        XCTAssertEqual(next.signInCallCount, 1)
        XCTAssertEqual(next.cancelPendingOperationsCallCount, 0)
        repository.stop()
    }

    func testStoppingDuringPendingProviderSignInDoesNotCommitLateResult() async {
        let gate = ProviderSignInGate()
        let currentStore = FakeEventStore()
        let pendingStore = SuspendedSignInEventStore(gate: gate)
        let repository = CalendarRepository(providerName: .macOSEventKit) { name -> EventStore in
            if name == .googleCalendar { return pendingStore }
            return currentStore
        }
        let sync = CalendarSync(repository: repository, refreshInterval: 0)
        let change = Task { await sync.changeEventStoreProvider(.googleCalendar) }
        await gate.waitUntilEntered()
        sync.stop()
        await gate.release()

        let result = await change.value
        XCTAssertEqual(result, .cancelled)
        XCTAssertEqual(repository.activeProviderName, .macOSEventKit)
    }
}

private actor ProviderSignInGate {
    private var entered = false
    private var released = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func holdSignIn() async {
        entered = true
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
        if !released {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
    }

    func waitUntilEntered() async {
        guard !entered else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        released = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }
}

private final class SuspendedSignInEventStore: AuthenticatedEventStore, @unchecked Sendable {
    private let gate: ProviderSignInGate
    @MainActor private(set) var cancelPendingOperationsCallCount = 0

    init(gate: ProviderSignInGate) {
        self.gate = gate
    }

    func signIn(forcePrompt _: Bool) async throws {
        await gate.holdSignIn()
    }

    func signOut() async {}
    func refreshSources() async {}

    func fetchAllCalendars() async throws -> [MBCalendar] {
        [MBCalendar(title: "Google", id: "google", source: nil, email: nil, color: .black)]
    }

    func fetchEventsForDateRange(
        for _: [MBCalendar], from _: Date, to _: Date
    ) async throws -> [MBEvent] {
        []
    }

    @MainActor
    func cancelPendingOperations() {
        cancelPendingOperationsCallCount += 1
    }
}

@MainActor
final class MissingSelectedEventKitCalendarsTests: BaseTestCase {
    private var cancellables = Set<AnyCancellable>()

    func testLostSelectedCalendarsPreserveLastKnownGoodEventsAndMarkStale() async throws {
        let calendar = MBCalendar(
            title: "Local", id: "old-calendar", source: nil, email: nil, color: .black
        )
        let now = Date()
        let event = MBEvent(
            id: "known-meeting",
            lastModifiedDate: now,
            title: "Known meeting",
            status: .confirmed,
            notes: nil,
            location: nil,
            url: URL(string: "https://meet.google.com/abc-defg-hij"),
            organizer: nil,
            startDate: now.addingTimeInterval(600),
            endDate: now.addingTimeInterval(1800),
            isAllDay: false,
            recurrent: false,
            calendar: calendar
        )
        Defaults[.selectedCalendarIDs] = [calendar.id]
        let store = FakeEventStore(calendars: [calendar], events: [event])
        store.respectsCalendarFilter = true
        let sync = CalendarSync(provider: store, refreshInterval: 0)
        defer { sync.stop() }

        let loaded = expectation(description: "initial successful event fetch")
        sync.$events.filter { $0 == [event] }.first()
            .sink { _ in loaded.fulfill() }
            .store(in: &cancellables)
        await fulfillment(of: [loaded], timeout: 2.0)

        store.stubbedCalendars = []
        let stale = expectation(description: "lost selected calendars mark provider stale")
        sync.$providerHealth.filter(\.isStale).first()
            .sink { _ in stale.fulfill() }
            .store(in: &cancellables)

        try await sync.refreshSources()
        await fulfillment(of: [stale], timeout: 2.0)

        XCTAssertEqual(sync.events, [event])
        XCTAssertTrue(sync.calendars.isEmpty, "Expose new inventory while retaining last good events")
        XCTAssertTrue(sync.providerHealth.isStale)
        XCTAssertTrue(sync.providerHealth.lastErrorDescription?.contains(
            "Previously selected macOS calendars are no longer available"
        ) == true)
        XCTAssertFalse(sync.providerHealth.authRequired)
    }

    func testUserClearingAllSelectionsCanPublishEmptyEvents() async throws {
        let calendar = MBCalendar(
            title: "Local", id: "old-calendar", source: nil, email: nil, color: .black
        )
        let store = FakeEventStore(calendars: [calendar])
        Defaults[.selectedCalendarIDs] = []
        let repository = CalendarRepository(store: store)

        let events = try await repository.fetchCurrentPeriodEvents(fromAllCalendars: [])

        XCTAssertTrue(events.isEmpty)
    }
}


private actor ProviderAttemptSequenceGate {
    private var startedCount = 0
    private var continuations: [Int: CheckedContinuation<Void, Never>] = [:]
    private var startWaiters: [(Int, CheckedContinuation<Void, Never>)] = []

    func awaitAttempt() async {
        startedCount += 1
        let attempt = startedCount
        let ready = startWaiters.filter { $0.0 <= startedCount }
        startWaiters.removeAll { $0.0 <= startedCount }
        ready.forEach { $0.1.resume() }
        await withCheckedContinuation { continuations[attempt] = $0 }
    }

    func waitForAttempt(_ attempt: Int) async {
        if startedCount >= attempt { return }
        await withCheckedContinuation { startWaiters.append((attempt, $0)) }
    }

    func release(_ attempt: Int) {
        continuations.removeValue(forKey: attempt)?.resume()
    }
}

private final class SequencedSignInEventStore: AuthenticatedEventStore, @unchecked Sendable {
    private let gate: ProviderAttemptSequenceGate
    @MainActor private(set) var cancelCount = 0

    init(gate: ProviderAttemptSequenceGate) { self.gate = gate }

    func signIn(forcePrompt _: Bool) async throws { await gate.awaitAttempt() }
    func signOut() async {}
    func refreshSources() async {}
    func fetchAllCalendars() async throws -> [MBCalendar] {
        [MBCalendar(title: "Google", id: "google", source: nil, email: nil, color: .black)]
    }
    func fetchEventsForDateRange(
        for _: [MBCalendar], from _: Date, to _: Date
    ) async throws -> [MBEvent] { [] }

    @MainActor func cancelPendingOperations() { cancelCount += 1 }
}

private actor ProviderSignOutGate {
    private var entered = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []
    private var released = false

    func signOut() async {
        entered = true
        startedWaiters.forEach { $0.resume() }
        startedWaiters.removeAll()
        if !released {
            await withCheckedContinuation { finishWaiters.append($0) }
        }
    }

    func waitUntilStarted() async {
        if entered { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func release() {
        released = true
        finishWaiters.forEach { $0.resume() }
        finishWaiters.removeAll()
    }
}

private final class DelayedSignOutEventStore: AuthenticatedEventStore, @unchecked Sendable {
    private let gate: ProviderSignOutGate
    @MainActor private(set) var signInCount = 0

    init(gate: ProviderSignOutGate) { self.gate = gate }
    func signIn(forcePrompt _: Bool) async throws {
        await MainActor.run { signInCount += 1 }
    }
    func signOut() async { await gate.signOut() }
    func refreshSources() async {}
    func fetchAllCalendars() async throws -> [MBCalendar] {
        [MBCalendar(title: "Google", id: "google", source: nil, email: nil, color: .black)]
    }
    func fetchEventsForDateRange(
        for _: [MBCalendar], from _: Date, to _: Date
    ) async throws -> [MBEvent] { [] }
    @MainActor func cancelPendingOperations() {}
}
