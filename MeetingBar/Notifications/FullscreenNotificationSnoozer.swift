//
//  FullscreenNotificationSnoozer.swift
//  MeetingBar
//

import Foundation

/// Snooze durations offered by the fullscreen notification: the same fixed
/// durations as the system notification snooze actions.
enum FullscreenNotificationSnoozeOptions {
    static let minutes: [Int] = [
        NotificationEventTimeAction.fiveMinuteLater,
        .tenMinuteLater,
        .fifteenMinuteLater,
        .thirtyMinuteLater
    ].map(\.durationInMins)
    static let defaultMinutes = NotificationEventTimeAction.fiveMinuteLater.durationInMins

    static func interval(minutes: Int) -> TimeInterval {
        TimeInterval(minutes * 60)
    }
}

/// Shows a snoozed fullscreen notification again after the chosen delay.
///
/// Snoozes live in memory only: quitting MeetingBar drops them. The system
/// notification snooze (`SnoozeService`) is a separate flow and is not touched.
@MainActor
final class FullscreenNotificationSnoozer {
    private let sleepAction: @Sendable (TimeInterval) async throws -> Void
    private let latestEvent: @MainActor (String) -> MBEvent?
    private let isScreenLocked: @MainActor () -> Bool
    private let present: @MainActor (MBEvent) -> Void

    /// One pending snooze per event. Snoozing an event again replaces its
    /// pending snooze, so an event never stacks several alerts.
    private var tasks: [String: Task<Void, Never>] = [:]
    private var isStopped = false

    init(
        sleepAction: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        },
        latestEvent: @escaping @MainActor (String) -> MBEvent? = { _ in nil },
        isScreenLocked: @escaping @MainActor () -> Bool = { false },
        present: @escaping @MainActor (MBEvent) -> Void
    ) {
        self.sleepAction = sleepAction
        self.latestEvent = latestEvent
        self.isScreenLocked = isScreenLocked
        self.present = present
    }

    func snooze(event: MBEvent, for interval: TimeInterval) {
        guard !isStopped else { return }
        tasks[event.id]?.cancel()

        let sleep = sleepAction
        tasks[event.id] = Task { [weak self] in
            do {
                try await sleep(max(interval, 0))
            } catch {
                // Cancelled by a newer snooze of the same event or by stop().
                return
            }
            await MainActor.run {
                guard let self, !Task.isCancelled else { return }
                self.fire(snoozedEvent: event)
            }
        }
    }

    func stop() {
        isStopped = true
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
    }

    /// Test-only synchronization for pending snoozes. Production callers must
    /// never wait for a snooze to finish.
    func waitForPendingSnoozesForTesting() async {
        let pending = Array(tasks.values)
        for task in pending {
            await task.value
        }
    }

    private func fire(snoozedEvent: MBEvent) {
        tasks[snoozedEvent.id] = nil
        guard !isStopped, !isScreenLocked() else { return }

        // Prefer the current provider snapshot so an edited meeting link or
        // time is shown. Fall back to the snoozed copy rather than drop an
        // alert the user explicitly asked to see again.
        let event = latestEvent(snoozedEvent.id) ?? snoozedEvent
        guard event.status != .canceled else { return }
        present(event)
    }
}
