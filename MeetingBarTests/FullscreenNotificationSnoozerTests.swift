//
//  FullscreenNotificationSnoozerTests.swift
//  MeetingBarTests
//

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
