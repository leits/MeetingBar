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
            latestEvent: { _ in updated },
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
            latestEvent: { _ in canceled },
            present: { presented.events.append($0) }
        )

        snoozer.snooze(event: event(id: "canceled"), for: 60)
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
        let presented = PresentedEvents()
        let snoozer = FullscreenNotificationSnoozer(
            // Long snoozes really wait, so the first one is still pending when
            // the second replaces it; short snoozes fire immediately.
            sleepAction: { interval in
                if interval > 100 {
                    try await Task.sleep(nanoseconds: 60_000_000_000)
                }
            },
            present: { presented.events.append($0) }
        )

        snoozer.snooze(event: event(id: "twice"), for: 600)
        snoozer.snooze(event: event(id: "twice"), for: 60)
        await snoozer.waitForPendingSnoozesForTesting()

        XCTAssertEqual(presented.events.map(\.id), ["twice"])
    }

    func testStopCancelsPendingSnoozes() async {
        let presented = PresentedEvents()
        let snoozer = FullscreenNotificationSnoozer(
            sleepAction: { _ in try await Task.sleep(nanoseconds: 60_000_000_000) },
            present: { presented.events.append($0) }
        )

        snoozer.snooze(event: event(id: "stopped"), for: 60)
        snoozer.stop()
        snoozer.snooze(event: event(id: "after-stop"), for: 60)
        await snoozer.waitForPendingSnoozesForTesting()

        XCTAssertTrue(presented.events.isEmpty)
    }
}

@MainActor
private final class PresentedEvents {
    var events: [MBEvent] = []
}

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
