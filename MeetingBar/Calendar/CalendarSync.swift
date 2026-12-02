//
//  CalendarSync.swift
//  MeetingBar
//
//  Created by Andrii Leitsius on 12.05.2025.
//  Copyright © 2025 Andrii Leitsius. All rights reserved.
//
import Cocoa
import Combine
import Defaults
import Foundation
import UserNotifications

public enum CalendarSyncError: LocalizedError {
    case eventStoreNotAvailable
    case calendarAccessFailed(Error)
    case eventFetchFailed(Error)
    case refreshTimedOut(TimeInterval)

    public var errorDescription: String? {
        switch self {
        case .eventStoreNotAvailable:
            return "Event store is not available"
        case let .calendarAccessFailed(error), let .eventFetchFailed(error):
            return error.localizedDescription
        case let .refreshTimedOut(seconds):
            return "Calendar refresh did not finish within \(Int(seconds)) seconds"
        }
    }
}

public enum ProviderSelectionResult: Equatable, Sendable {
    case success
    case cancelled
    case authRequired(String)
    case failed(String)
}

@MainActor
public class CalendarSync: ObservableObject {
    @Published public private(set) var calendars: [MBCalendar] = []
    @Published public private(set) var events: [MBEvent] = []
    @Published public private(set) var providerHealth = ProviderHealth()

    var repository: CalendarRepository
    private let refreshInterval: TimeInterval
    private var cancellables = Set<AnyCancellable>()
    /// Held separately from `cancellables` so we can cancel the previous
    /// repository-store subscription when switching providers, instead of
    /// stacking up additional sinks on every switch.
    private var storeChangeCancellable: AnyCancellable?
    private var storeChangeRefreshTask: Task<Void, Never>?
    private var refreshCycleTask: Task<Void, Never>?
    private var periodicRefreshTask: Task<Void, Never>?
    private var screenLocked = false
    private var quotaFailures = 0
    private var quotaCooldownUntil: Date?
    private var providerGeneration = 0
    private var providerSwitchGeneration = 0
    let refreshSubject = PassthroughSubject<Void, Never>()
    let periodicRefreshSubject = PassthroughSubject<Void, Never>()
    let lifecycleRefreshSubject = PassthroughSubject<Void, Never>()
    private var lastCompletedRefreshAt: Date?
    private var lastCalendarListFetch: Date?
    private let calendarListTTL: TimeInterval = 30 * 60
    private var now: () -> Date = Date.init

    /// Upper bound on a single refresh cycle.
    ///
    /// `flatMap(maxPublishers: .max(1))` below serializes fetches, which means
    /// a cycle that never finishes stops *every* later trigger — the periodic
    /// timer, settings changes and the Refresh button alike — for as long as
    /// the app runs. Bounding the cycle keeps that serialization safe: the
    /// pipeline always gets its value back, the failure is reported as stale
    /// data, and the next trigger starts a clean attempt.
    private var refreshTimeout: TimeInterval = 120

    // MARK: - Initialization

    public init(refreshInterval: TimeInterval = 180) async {
        self.refreshInterval = refreshInterval
        AppSettings.migrateSelectedCalendarsByProviderIfNeeded()
        repository = CalendarRepository(providerName: Defaults[.eventStoreProvider])
        await configureProvider(Defaults[.eventStoreProvider])
        setupPublishers()
        refreshSubject.send() // initial load
    }

    public func changeEventStoreProvider(
        _ newProvider: EventStoreProvider,
        withSignOut: Bool = false
    ) async -> ProviderSelectionResult {
        providerSwitchGeneration += 1
        let switchGeneration = providerSwitchGeneration
        do {
            let newCalendars = try await repository.switchProvider(
                to: newProvider,
                signOutCurrent: withSignOut
            )
            guard switchGeneration == providerSwitchGeneration else { return .cancelled }
            refreshCycleTask?.cancel()
            refreshCycleTask = nil
            AppSettings.setEventStoreProvider(newProvider)
            providerGeneration += 1
            calendars = newCalendars
            lastCalendarListFetch = nil
            lastCompletedRefreshAt = nil
            quotaFailures = 0
            quotaCooldownUntil = nil
            events = []
            scheduleNextPeriodicRefresh()
            providerHealth = ProviderHealth()
            subscribeToRepositoryStoreChanges()
            refreshSubject.send()
            return .success
        } catch {
            // A superseded switch is not a provider failure and must not
            // replace the currently selected provider's health state.
            guard switchGeneration == providerSwitchGeneration else { return .cancelled }
            if error is CancellationError { return .cancelled }
            let attempted = Date()
            let errorDescription = String(describing: error)
            MeetingBarLogger.calendar.error(
                "Provider switch sign-in failed: \(errorDescription, privacy: .private)"
            )
            providerHealth = ProviderHealth.failure(
                previous: providerHealth,
                attempted: attempted,
                error: error
            )
            return providerSelectionResult(for: error)
        }
    }

    private func providerSelectionResult(for error: Error) -> ProviderSelectionResult {
        if let authError = error as? AuthError {
            switch authError {
            case .cancelled:
                return .cancelled
            case .notSignedIn:
                return .authRequired(error.localizedDescription)
            case .refreshFailed, .temporarilyUnavailable:
                return .failed(error.localizedDescription)
            }
        }
        if case .unauthorized = error as? GoogleCalendarError {
            return .authRequired(error.localizedDescription)
        }
        return .failed(error.localizedDescription)
    }

    private func configureProvider(_ providerName: EventStoreProvider) async {
        subscribeToRepositoryStoreChanges()
    }

    private func subscribeToRepositoryStoreChanges() {
        // Cancel any previous subscription before re-attaching to the (new)
        // repository. Without this, switching providers would stack sinks
        // and trigger N refreshes per store change.
        storeChangeCancellable?.cancel()
        storeChangeCancellable = repository.storeChanged
            .sink { [weak self] in
                guard let self else { return }
                self.storeChangeRefreshTask?.cancel()
                self.storeChangeRefreshTask = Task { [weak self] in
                    do {
                        try await self?.refreshSources()
                    } catch {
                        let errorDescription = String(describing: error)
                        MeetingBarLogger.calendar.error(
                            "Calendar reload after store change failed: \(errorDescription, privacy: .private)"
                        )
                    }
                }
            }
    }

    public func stop() {
        providerSwitchGeneration += 1
        storeChangeRefreshTask?.cancel()
        storeChangeRefreshTask = nil
        refreshCycleTask?.cancel()
        refreshCycleTask = nil
        periodicRefreshTask?.cancel()
        periodicRefreshTask = nil
        storeChangeCancellable?.cancel()
        storeChangeCancellable = nil
        cancellables.removeAll()
        repository.stop()
    }

    public func refreshSources() async throws {
        await repository.refreshSources()
        refreshSubject.send()
    }

    /// Runs `operation` under `refreshTimeout`, cancelling it on expiry.
    ///
    /// Providers are expected to bound their own network work; this is the
    /// backstop that lets the serialized refresh pipeline assume a cycle
    /// terminates. Note the bound only covers work that *responds* to
    /// cancellation: a task group awaits its remaining children before
    /// unwinding, so an operation that ignores cancellation still holds this
    /// call open. That is sufficient here because every provider path bottoms
    /// out in a cancellation-aware `URLSession` call under an explicit request
    /// timeout — it is not a guard against an arbitrary non-cancellable hang.
    private func withRefreshTimeout<T: Sendable>(
        _ operation: @escaping @Sendable @MainActor () async throws -> T
    ) async throws -> T {
        let timeout = refreshTimeout
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * Double(NSEC_PER_SEC)))
                throw CalendarSyncError.refreshTimedOut(timeout)
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw CalendarSyncError.refreshTimedOut(timeout)
            }
            return result
        }
    }

    /// Fetches events for the selected calendars within the specified date range
    private func fetchEvents(fromCalendars: [MBCalendar]) async throws -> [MBEvent] {
        let rawEvents: [MBEvent]
        do {
            rawEvents = try await repository.fetchCurrentPeriodEvents(fromAllCalendars: fromCalendars)
        } catch {
            throw CalendarSyncError.eventFetchFailed(error)
        }

        let deduplicatedEvents = rawEvents.deduplicatedPreferringResolvedAttendee()

        if !AppSettings.current.events.dismissedEvents.isEmpty {
            AppSettings.refreshDismissedEvents(using: deduplicatedEvents)
        }
        return deduplicatedEvents.filtered().sorted { $0.startDate < $1.startDate }
    }

    /// Keep EventKit's existing interval. Google polling slows only when
    /// there is no known ongoing or imminent meeting. The jitter is bounded
    /// above by the freshness budget; it never delays an active poll past 3 min.
    static func periodicDelay(
        base: TimeInterval,
        provider: EventStoreProvider,
        screenLocked: Bool,
        hasImminentMeeting: Bool,
        isStale: Bool,
        randomUnit: Double
    ) -> TimeInterval {
        guard provider == .googleCalendar else { return base }
        let budget: TimeInterval
        if hasImminentMeeting || isStale {
            budget = base
        } else if screenLocked {
            budget = base * 5
        } else {
            budget = base * 5 / 3
        }
        let jitter = min(1, max(0, randomUnit))
        return budget * (0.9 + 0.1 * jitter)
    }

    func setScreenLocked(_ locked: Bool) {
        guard screenLocked != locked else { return }
        screenLocked = locked
        if repository.activeProviderName == .googleCalendar {
            scheduleNextPeriodicRefresh()
        }
    }

    private func scheduleNextPeriodicRefresh() {
        periodicRefreshTask?.cancel()
        periodicRefreshTask = nil
        guard refreshInterval > 0 else { return }
        let now = Date()
        let imminent = events.contains {
            $0.endDate > now && $0.startDate <= now.addingTimeInterval(30 * 60)
        }
        let normalDelay = Self.periodicDelay(
            base: refreshInterval,
            provider: repository.activeProviderName,
            screenLocked: screenLocked,
            hasImminentMeeting: imminent,
            isStale: providerHealth.isStale || providerHealth.lastSuccessfulRefresh == nil,
            randomUnit: Double.random(in: 0...1)
        )
        let cooldown = quotaCooldownUntil.map { max(0, $0.timeIntervalSince(self.now())) } ?? 0
        // Cap each sleep to avoid overflowing nanoseconds on a malformed or
        // exceptionally long Retry-After value; the gate still honors the deadline.
        let delay = max(normalDelay, min(cooldown, 24 * 60 * 60))
        periodicRefreshTask = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                try Task.checkCancellation()
            } catch {
                return
            }
            // Rearm even if a tick is coalesced by the refresh pipeline.
            self?.scheduleNextPeriodicRefresh()
            self?.periodicRefreshSubject.send()
        }
    }

    private func quotaError(from error: Error) -> GoogleCalendarRateLimitError? {
        if let quota = error as? GoogleCalendarRateLimitError { return quota }
        switch error {
        case let CalendarSyncError.eventFetchFailed(underlying),
             let CalendarSyncError.calendarAccessFailed(underlying):
            return quotaError(from: underlying)
        default:
            return nil
        }
    }

    private enum RefreshReason: Equatable {
        case periodic, explicit, lifecycle
    }

    private func setupPublishers() {
        // A) Defaults changes as an “empty” trigger
        let defaultsPub = Defaults.publisher(keys:
            .selectedCalendarIDs,
            .showEventsForPeriod,
            .customRegexes,
            .declinedEventsAppereance,
            .showPendingEvents,
            .showTentativeEvents,
            .allDayEvents,
            .nonAllDayEvents, options: []).map { _ in () }.eraseToAnyPublisher()

        // C) Manual trigger
        let manualPub = refreshSubject.eraseToAnyPublisher()

        // D) Merge all triggers; throttle drops bursts.
        // Throttle (not debounce) so the first trigger in a window passes through
        // immediately — manual refresh feels instant — while subsequent rapid
        // triggers (e.g. several Defaults changes in one preferences update) are
        // collapsed into a single fetch. debounce would also delay a fast periodic
        // timer indefinitely if its interval is shorter than the debounce window.
        let periodicPub = periodicRefreshSubject.map { RefreshReason.periodic }
        let trigger = Publishers.Merge4(
            defaultsPub.map { RefreshReason.explicit },
            periodicPub,
            manualPub.map { RefreshReason.explicit },
            lifecycleRefreshSubject.map { RefreshReason.lifecycle }
        )
            .throttle(for: .milliseconds(200), scheduler: RunLoop.main, latest: false)

        // E) When any fires, fetch calendars & events.
        // flatMap(maxPublishers: .max(1)) serializes fetches so at most one runs
        // at a time; if another trigger arrives during a fetch, it queues exactly once.
        trigger
            .flatMap(maxPublishers: .max(1)) { [weak self] reason -> AnyPublisher<RefreshResult, Never> in
                guard let self = self else {
                    return Just(
                        RefreshResult(
                            calendars: [],
                            events: [],
                            health: ProviderHealth(),
                            providerGeneration: -1
                        )
                    ).eraseToAnyPublisher()
                }
                // Capture current state on the main thread before entering the async Task.
                // On failure we republish these so the UI keeps showing last known data.
                let preservedCalendars = self.calendars
                let preservedEvents = self.events
                let previousHealth = self.providerHealth
                let providerGeneration = self.providerGeneration
                return Deferred {
                    Future<RefreshResult, Never> { promise in
                        self.refreshCycleTask = Task { [weak self] in
                            let attempted = Date()
                            // Every exit path below must fulfil `promise`,
                            // including this one: an unfulfilled Future stalls
                            // the serialized pipeline permanently.
                            guard let self else {
                                promise(.success(RefreshResult(
                                    calendars: preservedCalendars,
                                    events: preservedEvents,
                                    health: previousHealth,
                                    providerGeneration: providerGeneration
                                )))
                                return
                            }
                            // Startup/wake/unlock/network-restored often arrive together.
                            // Only suppress redundant lifecycle work after a completed success.
                            // Never apply this to manual, selection or date-range changes.
                            if reason == .lifecycle,
                               self.repository.activeProviderName == .googleCalendar,
                               let completed = self.lastCompletedRefreshAt {
                                let age = self.now().timeIntervalSince(completed)
                                if age >= 0 && age < 10 {
                                    promise(.success(RefreshResult(
                                        calendars: preservedCalendars,
                                        events: preservedEvents,
                                        health: previousHealth,
                                        providerGeneration: providerGeneration,
                                        skipped: true
                                    )))
                                    return
                                }
                            }
                            // All ordinary refresh triggers, including manual and wake,
                            // respect the server cooldown. Do not advance health timestamps.
                            if self.repository.activeProviderName == .googleCalendar,
                               let deadline = self.quotaCooldownUntil,
                               self.now() < deadline {
                                promise(.success(RefreshResult(
                                    calendars: preservedCalendars,
                                    events: preservedEvents,
                                    health: previousHealth,
                                    providerGeneration: providerGeneration,
                                    skipped: true
                                )))
                                return
                            }
                            var fetchedCalendars: [MBCalendar]?
                            do {
                                // Only scheduled Google refreshes reuse the inventory.
                                // Explicit refreshes still check calendar access immediately.
                                let checkedAt = self.now()
                                let reuseInventory = reason == .periodic
                                    && self.repository.activeProviderName == .googleCalendar
                                    && self.lastCalendarListFetch.map {
                                        let age = checkedAt.timeIntervalSince($0)
                                        return age >= 0 && age < self.calendarListTTL
                                    } == true
                                    && !previousHealth.isStale
                                let cals: [MBCalendar]
                                if reuseInventory {
                                    cals = preservedCalendars
                                } else {
                                    cals = try await self.withRefreshTimeout {
                                        try await self.repository.fetchAllCalendars()
                                    }
                                }
                                try Task.checkCancellation()
                                fetchedCalendars = cals
                                let evts = try await self.withRefreshTimeout {
                                    try await self.fetchEvents(fromCalendars: cals)
                                }
                                if self.providerGeneration == providerGeneration {
                                    self.quotaFailures = 0
                                    self.quotaCooldownUntil = nil
                                    self.lastCompletedRefreshAt = self.now()
                                }
                                let health = ProviderHealth.success(attempted: attempted)
                                promise(.success(RefreshResult(
                                    calendars: cals,
                                    events: evts,
                                    health: health,
                                    providerGeneration: providerGeneration,
                                    calendarListFetchedAt: reuseInventory ? nil : checkedAt
                                )))
                            } catch {
                                if self.providerGeneration == providerGeneration {
                                    self.lastCompletedRefreshAt = nil
                                }
                                if self.providerGeneration == providerGeneration,
                                   self.repository.activeProviderName == .googleCalendar,
                                   let quota = self.quotaError(from: error) {
                                    self.quotaFailures = min(self.quotaFailures + 1, 5)
                                    let delay = GoogleCalendarRateLimitError.retryDelay(
                                        failures: self.quotaFailures, retryAfter: quota.retryAfter,
                                        randomUnit: Double.random(in: 0...1)
                                    )
                                    self.quotaCooldownUntil = self.now().addingTimeInterval(delay)
                                }
                                let errorDescription = String(describing: error)
                                MeetingBarLogger.calendar.error(
                                    "Event refresh failed: \(errorDescription, privacy: .private)"
                                )
                                let health = ProviderHealth.failure(
                                    previous: previousHealth,
                                    attempted: attempted,
                                    error: error
                                )
                                // Keep the last good meetings on a missing
                                // EventKit selection, but expose the latest
                                // calendar inventory so Preferences can remove
                                // the unavailable saved IDs. Other failures
                                // retain the previous full snapshot.
                                let visibleCalendars: [MBCalendar]
                                if case .eventFetchFailed(let cause) = error as? CalendarSyncError,
                                   cause is EventKitCalendarSelectionError,
                                   let fetchedCalendars {
                                    visibleCalendars = fetchedCalendars
                                } else {
                                    visibleCalendars = preservedCalendars
                                }
                                promise(.success(RefreshResult(
                                    calendars: visibleCalendars,
                                    events: preservedEvents,
                                    health: health,
                                    providerGeneration: providerGeneration
                                )))
                            }
                        }
                    }
                }
                .eraseToAnyPublisher()
            }
            .receive(on: RunLoop.main)
            .sink { [weak self] result in
                guard let self,
                      result.providerGeneration == self.providerGeneration,
                      !result.skipped else {
                    return
                }
                if let fetchedAt = result.calendarListFetchedAt {
                    self.lastCalendarListFetch = fetchedAt
                }
                self.calendars = result.calendars
                self.events = result.events
                self.providerHealth = result.health
                if self.repository.activeProviderName == .googleCalendar {
                    self.scheduleNextPeriodicRefresh()
                }
            }
            .store(in: &cancellables)
        scheduleNextPeriodicRefresh()
    }

    /// Result of a single refresh cycle. On failure, `calendars` and `events`
    /// are the preserved last-known-good values so the UI keeps showing them.
    private struct RefreshResult {
        let calendars: [MBCalendar]
        let events: [MBEvent]
        let health: ProviderHealth
        let providerGeneration: Int
        var calendarListFetchedAt: Date? = nil
        var skipped = false
    }

    #if DEBUG
        /// Test-only initializer: inject your own store and skip
        /// the async system-store configuration.
        public init(provider: EventStore,
                    refreshInterval: TimeInterval = 0,
                    refreshTimeout: TimeInterval = 120) {
            self.refreshInterval = refreshInterval
            self.refreshTimeout = refreshTimeout
            self.repository = CalendarRepository(store: provider)
            setupPublishers()
            refreshSubject.send()
        }

        /// Test-only initializer: inject a repository that can switch between
        /// deterministic fake providers.
        public init(repository: CalendarRepository,
                    refreshInterval: TimeInterval = 0,
                    refreshTimeout: TimeInterval = 120,
                    now: @escaping () -> Date = Date.init) {
            self.refreshInterval = refreshInterval
            self.refreshTimeout = refreshTimeout
            self.now = now
            self.repository = repository
            subscribeToRepositoryStoreChanges()
            setupPublishers()
            refreshSubject.send()
        }
    #endif
}
