//
//  FullscreenNotificationSnoozerTests.swift
//  MeetingBarTests
//

import AppKit
import XCTest

@testable import MeetingBar

@MainActor
final class FullscreenNotificationSnoozerTests: BaseTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func event(
        id: String,
        status: MBEventStatus = .confirmed,
        withLink: Bool = true
    ) -> MBEvent {
        makeFakeEvent(
            id: id,
            start: now,
            end: now.addingTimeInterval(1800),
            status: status,
            withLink: withLink
        )
    }

    /// An EventKit-style event: the id embeds the start date, while
    /// `scriptIdentifier` keeps the calendar item identifier.
    private func eventKitEvent(
        item: String,
        startsIn offset: TimeInterval,
        recurrent: Bool = false
    ) -> MBEvent {
        let start = now.addingTimeInterval(offset)
        return MBEvent(
            id: "\(item):\(Int(start.timeIntervalSince1970))",
            scriptIdentifier: item,
            lastModifiedDate: now,
            title: "Event \(item)",
            status: .confirmed,
            notes: nil,
            location: nil,
            url: nil,
            organizer: nil,
            startDate: start,
            endDate: start.addingTimeInterval(1800),
            isAllDay: false,
            recurrent: recurrent,
            calendar: MBCalendar(
                title: "Test Calendar", id: "cal", source: nil, email: nil, color: .black)
        )
    }

    private var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        // A zero offset is always a valid time zone, so this cannot fail.
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    func testSnoozeOptionsMatchSystemNotificationSnoozeDurations() {
        XCTAssertEqual(FullscreenNotificationSnoozeOptions.minutes, [5, 10, 15, 30])
        XCTAssertTrue(
            FullscreenNotificationSnoozeOptions.minutes.contains(
                FullscreenNotificationSnoozeOptions.defaultMinutes))
        XCTAssertEqual(FullscreenNotificationSnoozeOptions.interval(minutes: 10), 600)
    }

    func testSnoozePresentsEventAgainAfterRequestedInterval() async {
        let intervals = IntervalRecorder()
        let presented = PresentedEvents()
        let snoozer = FullscreenNotificationSnoozer(
            sleepAction: { interval in intervals.record(interval) },
            present: { presented.events.append($0) }
        )

        snoozer.snooze(event: event(id: "snoozed"), for: 600)
        XCTAssertTrue(presented.events.isEmpty)
        await snoozer.waitForPendingSnoozesForTesting()

        XCTAssertEqual(intervals.values, [600])
        XCTAssertEqual(presented.events.map(\.id), ["snoozed"])
    }

    func testSnoozePresentsLatestEventSnapshot() async {
        // The provider dropped the meeting link while the alert was snoozed.
        let updated = event(id: "edited", withLink: false)
        let presented = PresentedEvents()
        let snoozer = FullscreenNotificationSnoozer(
            sleepAction: { _ in },
            resolveEvent: { _ in updated },
            present: { presented.events.append($0) }
        )

        snoozer.snooze(event: event(id: "edited"), for: 60)
        await snoozer.waitForPendingSnoozesForTesting()

        XCTAssertEqual(presented.events, [updated])
    }

    func testSnoozeSkipsEventCanceledWhileSnoozed() async {
        let canceled = event(id: "canceled", status: .canceled)
        let presented = PresentedEvents()
        let snoozer = FullscreenNotificationSnoozer(
            sleepAction: { _ in },
            resolveEvent: { _ in canceled },
            present: { presented.events.append($0) }
        )

        snoozer.snooze(event: event(id: "canceled"), for: 60)
        await snoozer.waitForPendingSnoozesForTesting()

        XCTAssertTrue(presented.events.isEmpty)
    }

    func testSnoozeSkipsEventRemovedWhileSnoozed() async {
        let presented = PresentedEvents()
        let snoozer = FullscreenNotificationSnoozer(
            sleepAction: { _ in },
            resolveEvent: { _ in nil },
            present: { presented.events.append($0) }
        )

        snoozer.snooze(event: event(id: "removed"), for: 60)
        await snoozer.waitForPendingSnoozesForTesting()

        XCTAssertTrue(presented.events.isEmpty)
    }

    func testSnoozeDoesNotPresentWhileScreenIsLocked() async {
        let presented = PresentedEvents()
        let snoozer = FullscreenNotificationSnoozer(
            sleepAction: { _ in },
            isScreenLocked: { true },
            present: { presented.events.append($0) }
        )

        snoozer.snooze(event: event(id: "locked"), for: 60)
        await snoozer.waitForPendingSnoozesForTesting()

        XCTAssertTrue(presented.events.isEmpty)
    }

    func testSnoozingSameEventAgainReplacesPendingSnooze() async {
        let gate = SleepGate()
        let presented = PresentedEvents()
        let snoozer = FullscreenNotificationSnoozer(
            // Only the first, long snooze waits on the gate. The gate ignores
            // cancellation, so the superseded task reaches its cancellation
            // check instead of exiting from the sleep.
            sleepAction: { interval in
                if interval > 100 {
                    await gate.wait()
                }
            },
            present: { presented.events.append($0) }
        )

        let superseded = snoozer.snooze(event: event(id: "twice"), for: 600)
        await gate.waitUntilWaiting()
        snoozer.snooze(event: event(id: "twice"), for: 60)
        await snoozer.waitForPendingSnoozesForTesting()
        XCTAssertEqual(presented.events.map(\.id), ["twice"])

        await gate.open()
        _ = await superseded?.value

        XCTAssertEqual(presented.events.map(\.id), ["twice"])
    }

    func testStopCancelsPendingSnoozes() async {
        let probe = CancellationProbe()
        let presented = PresentedEvents()
        let snoozer = FullscreenNotificationSnoozer(
            // Five seconds bounds the test if stop() ever stops cancelling.
            sleepAction: { _ in
                await probe.markStarted()
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    await probe.markCancelled()
                    throw error
                }
            },
            present: { presented.events.append($0) }
        )

        let pending = snoozer.snooze(event: event(id: "stopped"), for: 60)
        await probe.waitUntilStarted()
        snoozer.stop()
        let afterStop = snoozer.snooze(event: event(id: "after-stop"), for: 60)
        XCTAssertNil(afterStop)
        _ = await pending?.value

        let wasCancelled = await probe.wasCancelled
        XCTAssertTrue(wasCancelled)
        XCTAssertTrue(presented.events.isEmpty)
    }

    // MARK: - SnoozedFullscreenEventResolver

    func testResolverReturnsCurrentVersionWithSameID() {
        let snoozed = event(id: "same-id")
        let current = event(id: "same-id", withLink: false)

        XCTAssertEqual(
            SnoozedFullscreenEventResolver.resolve(snoozed, in: [event(id: "other"), current]),
            current
        )
    }

    func testResolverTreatsMissingEventAsRemoved() {
        XCTAssertNil(
            SnoozedFullscreenEventResolver.resolve(
                event(id: "deleted"), in: [event(id: "other")], now: now, calendar: utcCalendar)
        )
    }

    func testResolverKeepsSnoozedEventThatEndedBeforeTheSnapshotRange() {
        // Ended yesterday: after midnight the snapshot no longer covers it.
        let snoozed = eventKitEvent(item: "late", startsIn: -8 * 3600)

        XCTAssertLessThan(snoozed.endDate, utcCalendar.startOfDay(for: now))
        XCTAssertEqual(
            SnoozedFullscreenEventResolver.resolve(
                snoozed, in: [event(id: "other")], now: now, calendar: utcCalendar),
            snoozed
        )
    }

    func testResolverFollowsRescheduleOfEventThatEndedBeforeTheSnapshotRange() {
        // Snoozed copy ended yesterday; it was then moved to run past midnight,
        // so the rescheduled version is inside the snapshot.
        let snoozed = eventKitEvent(item: "late", startsIn: -8 * 3600)
        let rescheduled = eventKitEvent(item: "late", startsIn: -23_000)

        XCTAssertLessThan(snoozed.endDate, utcCalendar.startOfDay(for: now))
        XCTAssertGreaterThan(rescheduled.endDate, utcCalendar.startOfDay(for: now))
        XCTAssertEqual(
            SnoozedFullscreenEventResolver.resolve(
                snoozed, in: [rescheduled], now: now, calendar: utcCalendar),
            rescheduled
        )
    }

    func testResolverFollowsEventKitEventRescheduledOnTheSameDay() {
        let snoozed = eventKitEvent(item: "item", startsIn: 0)
        let rescheduled = eventKitEvent(item: "item", startsIn: 3600)

        XCTAssertNotEqual(snoozed.id, rescheduled.id)
        XCTAssertEqual(
            SnoozedFullscreenEventResolver.resolve(
                snoozed,
                in: [eventKitEvent(item: "other", startsIn: 0), rescheduled],
                now: now,
                calendar: utcCalendar
            ),
            rescheduled
        )
    }

    func testResolverDoesNotPickAnotherDayOccurrenceOfRecurringEvent() {
        let snoozed = eventKitEvent(item: "series", startsIn: 0, recurrent: true)
        let tomorrow = eventKitEvent(item: "series", startsIn: 86_400, recurrent: true)

        XCTAssertNil(
            SnoozedFullscreenEventResolver.resolve(
                snoozed, in: [tomorrow], now: now, calendar: utcCalendar)
        )
    }

    func testResolverTreatsAmbiguousSameDayMatchesAsRemoved() {
        let snoozed = eventKitEvent(item: "series", startsIn: 0, recurrent: true)
        let candidates = [
            eventKitEvent(item: "series", startsIn: 1800, recurrent: true),
            eventKitEvent(item: "series", startsIn: 3600, recurrent: true)
        ]

        XCTAssertNil(
            SnoozedFullscreenEventResolver.resolve(
                snoozed, in: candidates, now: now, calendar: utcCalendar)
        )
    }
}

/// Suspends callers until opened. Deliberately not cancellable.
private actor SleepGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var observers: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !isOpen else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
            observers.forEach { $0.resume() }
            observers.removeAll()
        }
    }

    func waitUntilWaiting() async {
        guard waiters.isEmpty else { return }
        await withCheckedContinuation { observers.append($0) }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private actor CancellationProbe {
    private(set) var wasCancelled = false
    private var hasStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []

    func markStarted() {
        hasStarted = true
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
    }

    func markCancelled() {
        wasCancelled = true
    }

    func waitUntilStarted() async {
        guard !hasStarted else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }
}

@MainActor
private final class PresentedEvents {
    var events: [MBEvent] = []
}

/// `@unchecked Sendable`: `lock` guards every access to `recorded`.
private final class IntervalRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [TimeInterval] = []

    var values: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func record(_ interval: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        recorded.append(interval)
    }
}
