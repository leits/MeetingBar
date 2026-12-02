//
//  AppModel.swift
//  MeetingBar
//
//  Owns `AppState`, dispatches `AppAction`s, and routes side effects through
//  `AppEnvironment`. `AppState`, `AppAction`, and `AppEnvironment` live here
//  too because they exist solely to serve this type.
//

import Combine
import Defaults
import Foundation

// MARK: - Clock

/// One place for workflow code to ask "what time is it?"
///
/// The app still formats dates directly in views where that is presentation
/// work. AppModel decisions use this clock so tests can make time-sensitive
/// behavior deterministic.
struct AppClock {
    var now: @Sendable () -> Date

    static let live = AppClock(now: { Date() })

    static func fixed(_ date: Date) -> AppClock {
        AppClock(now: { date })
    }
}

// MARK: - State

/// Observable calendar and lifecycle state of the application.
///
/// `AppState` is value-typed and derived from lower-level sources of truth
/// (`CalendarSync`, system state). Settings are sampled at workflow boundaries
/// and passed explicitly to decisions; they are not cached in this value.
struct AppState: Equatable {
    // MARK: Calendar

    var calendars: [MBCalendar] = []
    var events: [MBEvent] = []
    var selectedCalendarIDs: [String] = []
    var activeProvider: EventStoreProvider = .macOSEventKit
    var providerChangeInProgress = false
    var providerHealth = ProviderHealth()

    // MARK: System

    /// `true` while the screen is locked or the display is off.
    var screenIsLocked: Bool = false

    /// Incremented when wall-clock interpretation changes so time-derived UI
    /// re-renders even when the calendar data itself has not changed.
    var timeContextRevision = 0

    /// Invalidates UI after a dismissal or language change without duplicating settings in state.
    var presentationRevision = 0

    // MARK: Derived

    /// Next upcoming event that has not been dismissed and is not all-day.
    func nextEvent(settings: EventSelectionSettings, now: Date, linkRequired: Bool = false) -> MBEvent? {
        events.nextEvent(settings: settings, linkRequired: linkRequired, now: now)
    }
}

// MARK: - Routing

enum AppRoute: Equatable {
    case preferences
    case oauthCallback(URL)
    case unknown(URL)
}

// MARK: - Action

/// All events that change application state.
///
/// Dispatched to `AppModel.send(_:)`; never carries
/// AppKit/UserNotifications/EventKit types so the model stays testable
/// without a running host app.
enum AppAction {
    // Lifecycle
    case launched
    case willTerminate

    // System events
    case screenLocked
    case screenUnlocked
    case didWake
    case systemClockChanged
    case timezoneChanged
    case dayChanged
    case networkBecameReachable
    case minuteElapsed

    // Calendar
    case calendarStoreChanged
    case refreshCalendars
    case calendarsLoaded([MBCalendar], provider: EventStoreProvider)
    case eventsLoaded([MBEvent])
    case selectedCalendarsChanged([String])
    case providerHealthChanged(ProviderHealth)
    case calendarRefreshFailed(Error)
    case providerChanged(EventStoreProvider)
    case selectCalendar(id: String, selected: Bool)

    // Settings
    case settingsChanged
    case toggleMeetingTitleVisibility
    case notificationSettingsChanged(NotificationSettingsChange)

    // Provider
    /// Switch the active calendar provider.  `signOut = true` drops the current OAuth session first.
    case changeProvider(EventStoreProvider, signOut: Bool)

    // Notification responses
    case notificationResponse(NotificationResponseAction)
    case joinMeeting(eventID: String)
    case joinNearestMeeting
    case dismissMeeting(eventID: String)
    case dismissNearestMeeting
    case undismissMeeting(eventID: String)
    case clearDismissedMeetings
    case snoozeMeeting(eventID: String, action: NotificationEventTimeAction)

    // Onboarding / external routes
    case onboardingCompleted(EventStoreProvider)
    case openRoute(AppRoute)

    // Notification reconcile
    case reconcileNotifications
}

// MARK: - Environment

/// Injectable side-effect wiring used by `AppModel`.
///
/// Production code injects the real app components; tests inject fakes.
/// `AppEnvironment` must not import AppKit, EventKit, UserNotifications, or
/// AppAuth so that `AppModel` remains hostless-testable.
struct AppEnvironment {
    /// Live stream of the current event list from the active provider.
    var eventsPublisher: AnyPublisher<[MBEvent], Never>

    /// Live stream of calendars paired with the active provider name.
    var calendarsPublisher: AnyPublisher<([MBCalendar], EventStoreProvider), Never>

    /// Live connection and refresh health for the active provider.
    var providerHealthPublisher: AnyPublisher<ProviderHealth, Never>

    /// Live selected-calendar IDs for the active provider.
    var selectedCalendarIDsPublisher: AnyPublisher<[String], Never>

    /// Trigger a fresh calendar + event fetch from the active provider.
    /// Results flow back through `eventsPublisher` / `calendarsPublisher`.
    var triggerRefresh: @MainActor () -> Void

    /// Reconcile system notification requests with the current event plan.
    var reconcileNotifications: @MainActor ([MBEvent]) async -> Void

    /// Switch the active calendar provider. `signOut = true` drops the current session first.
    var changeProvider: @MainActor (EventStoreProvider, Bool) async -> ProviderSelectionResult

    /// Synchronous snapshot after provider changes. CalendarSync updates its
    /// calendars before returning success, while its publisher is delivered to
    /// AppModel on the next main-queue cycle.
    var currentCalendarSnapshot: @MainActor () -> ([MBCalendar], EventStoreProvider)

    /// Add or remove a calendar from the user's selection. CalendarSync
    /// observes the underlying setting and re-fetches automatically.
    var toggleCalendarSelection: @MainActor (String, Bool) -> Void

    /// Open the meeting for an event. Later PRs move every entry point onto
    /// this route; for now it lets AppModel own the action vocabulary.
    var openMeeting: @MainActor (MBEvent) -> Void

    /// Dismiss an event from next-meeting workflows.
    var dismissEvent: @MainActor (MBEvent) -> Void

    /// Remove one event dismissal.
    var undismissEvent: @MainActor (String) -> Void

    /// Remove all event dismissals.
    var clearDismissedEvents: @MainActor () -> Void

    /// Toggle whether meeting names are hidden in status bar/menu surfaces.
    var toggleMeetingTitleVisibility: @MainActor () -> Void

    /// Snooze an event notification.
    var snoozeEvent: @MainActor (MBEvent, NotificationEventTimeAction) async -> Void

    /// Finish onboarding by persisting completion and selecting the provider.
    var completeOnboarding: @MainActor (EventStoreProvider) async -> ProviderSelectionResult

    /// Open Preferences from an app URL route.
    var openPreferences: @MainActor () -> Void

    /// Resume an OAuth callback from an app URL route.
    var resumeOAuthFlow: @MainActor (URL) -> Void

    /// Current wall-clock time for workflow decisions.
    var clock: AppClock

    /// Sample current selection settings when an action runs, not when the model is created.
    var eventSelectionSettings: @MainActor () -> EventSelectionSettings
    var notificationSettingsPublisher: AnyPublisher<NotificationSettingsChange, Never>
    var applyLanguage: @MainActor (AppLanguage) -> Bool
    var joinNotificationsEnabled: @MainActor () -> Bool
    var clearDeliveredNotifications: @MainActor () -> Void
    var setCalendarScreenLocked: @MainActor (Bool) -> Void = { _ in }
    var triggerLifecycleRefresh: (@MainActor () -> Void)? = nil

    @MainActor
    static func live(
        calendarSync: CalendarSync,
        notificationScheduler: NotificationScheduler,
        snoozeService: SnoozeService,
        openPreferences: @escaping @MainActor () -> Void = {},
        resumeOAuthFlow: @escaping @MainActor (URL) -> Void = { _ in }
    ) -> AppEnvironment {
        AppEnvironment(
            eventsPublisher: calendarSync.$events.eraseToAnyPublisher(),
            calendarsPublisher: calendarSync.$calendars
                .map { calendars in
                    (calendars, calendarSync.repository.activeProviderName)
                }
                .eraseToAnyPublisher(),
            providerHealthPublisher: calendarSync.$providerHealth.eraseToAnyPublisher(),
            selectedCalendarIDsPublisher: Defaults.publisher(
                .selectedCalendarIDs,
                options: [.initial]
            )
            .map(\.newValue)
            .eraseToAnyPublisher(),
            triggerRefresh: {
                calendarSync.refreshSubject.send()
            },
            reconcileNotifications: { events in
                await notificationScheduler.reconcile(
                    events: events,
                    settings: .currentForScheduler
                )
            },
            changeProvider: { newProvider, signOut in
                await calendarSync.changeEventStoreProvider(newProvider, withSignOut: signOut)
            },
            currentCalendarSnapshot: {
                (calendarSync.calendars, calendarSync.repository.activeProviderName)
            },
            toggleCalendarSelection: { id, selected in
                AppSettings.setCalendarSelection(id: id, selected: selected)
            },
            openMeeting: { event in
                MeetingOpener.open(event: event)
            },
            dismissEvent: { event in
                AppSettings.dismissEvent(event)
            },
            undismissEvent: { eventID in
                AppSettings.undismissEvent(id: eventID)
            },
            clearDismissedEvents: {
                AppSettings.clearDismissedEvents()
            },
            toggleMeetingTitleVisibility: {
                AppSettings.toggleMeetingTitleVisibility()
            },
            snoozeEvent: { event, action in
                await snoozeService.snooze(event: event, action: action)
            },
            completeOnboarding: { provider in
                guard calendarSync.repository.activeProviderName == provider else {
                    return .failed("The selected calendar provider is not active")
                }
                guard !AppSettings.selectedCalendarIDs(for: provider).isEmpty else {
                    return .failed("Select at least one calendar")
                }
                AppSettings.completeOnboarding()
                return .success
            },
            openPreferences: openPreferences,
            resumeOAuthFlow: resumeOAuthFlow,
            clock: .live,
            eventSelectionSettings: { .current },
            notificationSettingsPublisher: AppSettings.notificationChanges,
            applyLanguage: { I18N.instance.changeLanguage(to: $0) },
            joinNotificationsEnabled: { Defaults[.joinEventNotification] },
            clearDeliveredNotifications: { notificationScheduler.clearDeliveredNotifications() },
            setCalendarScreenLocked: { calendarSync.setScreenLocked($0) },
            triggerLifecycleRefresh: { calendarSync.lifecycleRefreshSubject.send() }
        )
    }
}

// MARK: - Model

/// Central application model.
///
/// `AppModel` must not import AppKit, EventKit, UserNotifications, or AppAuth.
/// All side effects are performed through `AppEnvironment`.
@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var state: AppState = AppState()

    private let environment: AppEnvironment
    private var refreshTask: Task<Void, Never>?
    private var providerChangeTask: Task<Void, Never>?
    private var providerChangeGeneration = 0
    private var onboardingTask: Task<Void, Never>?
    private var notificationReconcileTask: Task<Void, Never>?
    private var snoozeTasks: [String: Task<Void, Never>] = [:]
    private var cancellables = Set<AnyCancellable>()

    init(environment: AppEnvironment) {
        self.environment = environment

        // `@Published` delivers the current value immediately on subscription,
        // so AppModel is up-to-date even if CalendarSync already fetched.
        environment.eventsPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] events in
                self?.send(.eventsLoaded(events))
            }
            .store(in: &cancellables)

        environment.calendarsPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] (calendars, provider) in
                self?.send(.calendarsLoaded(calendars, provider: provider))
            }
            .store(in: &cancellables)

        environment.providerHealthPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] health in
                self?.send(.providerHealthChanged(health))
            }
            .store(in: &cancellables)

        environment.selectedCalendarIDsPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] selectedCalendarIDs in
                self?.send(.selectedCalendarsChanged(selectedCalendarIDs))
            }
            .store(in: &cancellables)

        environment.notificationSettingsPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] change in
                self?.send(.notificationSettingsChanged(change))
            }
            .store(in: &cancellables)

        // Observe on the same queue as presentation, after the state mutation completes.
        // Read the latest state when delivered so queued intermediate snapshots cannot
        // clear notifications after newer events have already arrived.
        $state
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.clearObsoleteDeliveredNotifications() }
            .store(in: &cancellables)
    }

    // MARK: Action dispatch

    func send(_ action: AppAction) {
        switch action {
        case .launched, .willTerminate, .screenLocked, .screenUnlocked,
             .didWake, .systemClockChanged, .timezoneChanged, .dayChanged,
             .networkBecameReachable, .minuteElapsed:
            handleLifecycleAction(action)
        case .calendarStoreChanged, .refreshCalendars, .calendarsLoaded,
             .eventsLoaded, .selectedCalendarsChanged, .providerHealthChanged,
             .calendarRefreshFailed, .providerChanged,
             .selectCalendar, .changeProvider, .settingsChanged,
             .toggleMeetingTitleVisibility:
            handleCalendarAction(action)
        case .notificationResponse, .joinMeeting, .joinNearestMeeting, .dismissMeeting,
             .dismissNearestMeeting, .undismissMeeting, .clearDismissedMeetings,
             .snoozeMeeting:
            handleMeetingAction(action)
        case .onboardingCompleted, .openRoute:
            handleExternalAction(action)
        case .reconcileNotifications:
            reconcileNotificationsFromState()
        case .notificationSettingsChanged(let change):
            switch change {
            case .plan:
                clearObsoleteDeliveredNotifications()
            case .dismissals:
                state.presentationRevision += 1
            case .selection:
                state.presentationRevision += 1
                return
            case .language(let language):
                guard environment.applyLanguage(language) else { return }
                state.presentationRevision += 1
            }
            reconcileNotificationsFromState()
        }
    }

    // MARK: Convenience methods for system triggers

    /// Self-documenting wrappers around `send(_:)` for the most common
    /// system-event paths. Callers don't need to import `AppAction` to
    /// route a wake/lock/timezone change through the model.
    func handleLaunch() { send(.launched) }
    func handleWillTerminate() { send(.willTerminate) }
    func handleScreenLock() { send(.screenLocked) }
    func handleScreenUnlock() { send(.screenUnlocked) }
    func handleWake() { send(.didWake) }
    func handleSystemClockChange() { send(.systemClockChanged) }
    func handleTimezoneChange() { send(.timezoneChanged) }
    func handleDayChange() { send(.dayChanged) }
    func handleNetworkBecameReachable() { send(.networkBecameReachable) }
    func handleMinuteTick() { send(.minuteElapsed) }
    func handleCalendarStoreChange() { send(.calendarStoreChanged) }
    func requestRefresh() { send(.refreshCalendars) }
    func reconcileNotifications() { send(.reconcileNotifications) }

    /// Add or remove a calendar from the user's selection. Routes through
    /// `AppEnvironment` so the model stays free of `Defaults` writes.
    func toggleCalendarSelection(id: String, selected: Bool) {
        send(.selectCalendar(id: id, selected: selected))
    }

    func nextEvent(linkRequired: Bool = false) -> MBEvent? {
        state.nextEvent(
            settings: environment.eventSelectionSettings(),
            now: environment.clock.now(),
            linkRequired: linkRequired
        )
    }

    /// Onboarding is an async workflow because provider authorization can
    /// prompt the user. Provider setup happens before this method; completion
    /// only succeeds for the active provider with at least one selected calendar.
    func completeOnboarding(with provider: EventStoreProvider) async -> ProviderSelectionResult {
        guard state.activeProvider == provider else {
            return .failed("The selected calendar provider is not active")
        }
        guard !state.selectedCalendarIDs.isEmpty else {
            return .failed("Select at least one calendar")
        }
        return await environment.completeOnboarding(provider)
    }

    /// Performs the transactional provider flow and returns its explicit result
    /// so onboarding can decide whether it is safe to advance.
    func changeProvider(
        to provider: EventStoreProvider,
        signOut: Bool = false
    ) async -> ProviderSelectionResult {
        let generation = beginProviderChange()
        return await performProviderChange(
            to: provider,
            signOut: signOut,
            generation: generation
        )
    }

    // MARK: Private

    private func event(withID id: String) -> MBEvent? {
        state.events.first { $0.id == id }
    }

    private func handleLifecycleAction(_ action: AppAction) {
        switch action {
        case .launched:
            scheduleRefresh(lifecycle: true)
        case .willTerminate:
            cancelPendingOperations()
        case .minuteElapsed:
            state.timeContextRevision += 1
        case .screenLocked:
            state.screenIsLocked = true
            environment.setCalendarScreenLocked(true)
        case .screenUnlocked:
            state.screenIsLocked = false
            environment.setCalendarScreenLocked(false)
            scheduleRefresh(lifecycle: true)
        case .systemClockChanged, .timezoneChanged:
            state.timeContextRevision += 1
            reconcileNotificationsFromState()
            scheduleRefresh()
        case .didWake, .networkBecameReachable:
            scheduleRefresh(lifecycle: true)
        case .dayChanged:
            scheduleRefresh()
        default:
            break
        }
    }

    private func handleCalendarAction(_ action: AppAction) {
        switch action {
        case .calendarStoreChanged, .refreshCalendars, .settingsChanged:
            scheduleRefresh()
        case .toggleMeetingTitleVisibility:
            environment.toggleMeetingTitleVisibility()
        case .calendarsLoaded(let calendars, let provider):
            state.calendars = calendars
            state.activeProvider = provider
        case .eventsLoaded(let events):
            state.events = events
            send(.reconcileNotifications)
        case .selectedCalendarsChanged(let selectedCalendarIDs):
            state.selectedCalendarIDs = selectedCalendarIDs
        case .providerHealthChanged(let health):
            state.providerHealth = health
        case .calendarRefreshFailed:
            break
        case .providerChanged(let provider):
            resetProviderState(to: provider)
            scheduleRefresh()
        case .selectCalendar(let id, let selected):
            environment.toggleCalendarSelection(id, selected)
        case .changeProvider(let provider, let signOut):
            providerChangeTask?.cancel()
            let generation = beginProviderChange()
            providerChangeTask = Task { [weak self] in
                guard let self else { return }
                _ = await self.performProviderChange(
                    to: provider,
                    signOut: signOut,
                    generation: generation
                )
            }
        default:
            break
        }
    }

    private func handleMeetingAction(_ action: AppAction) {
        switch action {
        case .notificationResponse(let response):
            switch response {
            case .join(let eventID):
                send(.joinMeeting(eventID: eventID))
            case .dismiss(let eventID):
                send(.dismissMeeting(eventID: eventID))
            case .snooze(let eventID, let action):
                send(.snoozeMeeting(eventID: eventID, action: action))
            }
        case .joinMeeting(let eventID):
            performWithEvent(id: eventID) { event in
                environment.openMeeting(event)
            }
        case .joinNearestMeeting:
            if let event = nextEvent() {
                environment.openMeeting(event)
            }
        case .dismissMeeting(let eventID):
            performWithEvent(id: eventID) { event in
                environment.dismissEvent(event)
            }
        case .dismissNearestMeeting:
            if let event = nextEvent() {
                environment.dismissEvent(event)
            }
        case .undismissMeeting(let eventID):
            environment.undismissEvent(eventID)
        case .clearDismissedMeetings:
            environment.clearDismissedEvents()
        case .snoozeMeeting(let eventID, let action):
            scheduleSnooze(eventID: eventID, action: action)
        default:
            break
        }
    }

    private func handleExternalAction(_ action: AppAction) {
        switch action {
        case .onboardingCompleted(let provider):
            onboardingTask?.cancel()
            onboardingTask = Task { [weak self] in
                guard let self else { return }
                _ = await completeOnboarding(with: provider)
            }
        case .openRoute(let route):
            handleRoute(route)
        default:
            break
        }
    }

    private func handleRoute(_ route: AppRoute) {
        switch route {
        case .preferences:
            environment.openPreferences()
        case .oauthCallback(let url):
            environment.resumeOAuthFlow(url)
        case .unknown:
            break
        }
    }

    private func performWithEvent(id: String, perform: (MBEvent) -> Void) {
        guard let event = event(withID: id) else { return }
        perform(event)
    }

    private func reconcileNotificationsFromState() {
        let events = state.events
        notificationReconcileTask?.cancel()
        notificationReconcileTask = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            await environment.reconcileNotifications(events)
        }
    }

    private func clearObsoleteDeliveredNotifications() {
        // Preserve the former .noUpcoming presentation rule: idle (no selected
        // calendars) and an event beyond the title threshold must not clear.
        guard environment.joinNotificationsEnabled(),
              !state.selectedCalendarIDs.isEmpty,
              nextEvent() == nil else { return }
        environment.clearDeliveredNotifications()
    }

    private func resetProviderState(to provider: EventStoreProvider) {
        state.activeProvider = provider
        state.calendars = []
        state.events = []
    }

    private func beginProviderChange() -> Int {
        providerChangeGeneration += 1
        state.providerChangeInProgress = true
        return providerChangeGeneration
    }

    private func performProviderChange(
        to provider: EventStoreProvider,
        signOut: Bool,
        generation: Int
    ) async -> ProviderSelectionResult {
        let result = await environment.changeProvider(provider, signOut)
        guard generation == providerChangeGeneration else { return .cancelled }

        if result == .success {
            let (calendars, snapshotProvider) = environment.currentCalendarSnapshot()
            state.activeProvider = provider
            state.calendars = snapshotProvider == provider ? calendars : []
            state.events = []
        }
        state.providerChangeInProgress = false
        return result
    }

    private func scheduleRefresh(lifecycle: Bool = false) {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            if lifecycle, let trigger = environment.triggerLifecycleRefresh {
                trigger()
            } else {
                environment.triggerRefresh()
            }
        }
    }

    private func scheduleSnooze(
        eventID: String,
        action: NotificationEventTimeAction
    ) {
        guard let event = event(withID: eventID) else { return }
        snoozeTasks[eventID]?.cancel()
        snoozeTasks[eventID] = Task { [weak self] in
            guard let self else { return }
            await environment.snoozeEvent(event, action)
        }
    }

    private func cancelPendingOperations() {
        refreshTask?.cancel()
        refreshTask = nil
        providerChangeTask?.cancel()
        providerChangeTask = nil
        providerChangeGeneration += 1
        state.providerChangeInProgress = false
        onboardingTask?.cancel()
        onboardingTask = nil
        notificationReconcileTask?.cancel()
        notificationReconcileTask = nil
        snoozeTasks.values.forEach { $0.cancel() }
        snoozeTasks.removeAll()
        cancellables.removeAll()
    }
}
