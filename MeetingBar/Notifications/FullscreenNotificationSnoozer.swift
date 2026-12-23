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
/// A snooze is bound to the exact event `id` it was created for. The owner
/// resolves that `id` against the current snapshot when the delay ends, and
/// the alert is dropped when the event is no longer there or was canceled.
/// See "Fullscreen notification snooze" in docs/ARCHITECTURE.md for why no
/// other identity is accepted.
///
/// Snoozes live in memory only: quitting MeetingBar drops them. The system
/// notification snooze (`SnoozeService`) is a separate flow and is not touched.
@MainActor
final class FullscreenNotificationSnoozer {
    private let sleepAction: @Sendable (TimeInterval) async throws -> Void
    private let resolveEvent: @MainActor (MBEvent) -> MBEvent?
    private let isScreenLocked: @MainActor () -> Bool
    private let present: @MainActor (MBEvent) -> Void

    /// One pending snooze per event. Snoozing an event again replaces its
    /// pending snooze, so an event never stacks several alerts.
    private var tasks: [String: Task<Void, Never>] = [:]
    private var isStopped = false

    /// - Parameter resolveEvent: Maps a snoozed event to its current version,
    ///   or `nil` when it no longer exists. Defaults to the snoozed copy.
    init(
        sleepAction: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        },
        resolveEvent: @escaping @MainActor (MBEvent) -> MBEvent? = { $0 },
        isScreenLocked: @escaping @MainActor () -> Bool = { false },
        present: @escaping @MainActor (MBEvent) -> Void
    ) {
        self.sleepAction = sleepAction
        self.resolveEvent = resolveEvent
        self.isScreenLocked = isScreenLocked
        self.present = present
    }

    /// Returns the scheduled task, or `nil` once the snoozer is stopped.
    /// Production callers ignore it; tests await it.
    @discardableResult
    func snooze(event: MBEvent, for interval: TimeInterval) -> Task<Void, Never>? {
        guard !isStopped else { return nil }
        tasks[event.id]?.cancel()

        let sleep = sleepAction
        let task = Task { [weak self] in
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
        tasks[event.id] = task
        return task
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

        // Show the current version of the event, so an edited meeting link is
        // what the user sees. An event that is no longer in the snapshot, or
        // was canceled while snoozed, does not come back.
        guard let event = resolveEvent(snoozedEvent), event.status != .canceled else { return }
        present(event)
    }
}
