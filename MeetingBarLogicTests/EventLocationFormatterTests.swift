//
//  EventLocationFormatterTests.swift
//  MeetingBarLogicTests
//

import XCTest

@testable import MeetingBarLogic

final class EventLocationFormatterTests: XCTestCase {
    private let twoRooms = "Room North (8) [Video], Room South (4) [Video]"

    func testShowsFirstRoomAndCountsTheRest() {
        XCTAssertEqual(
            EventLocationFormatter.format(twoRooms, maxEntries: 1),
            "Room North (8) [Video] +1"
        )
    }

    func testShowsAllRoomsWithinLimit() {
        XCTAssertEqual(
            EventLocationFormatter.format(twoRooms, maxEntries: 2),
            "Room North (8) [Video], Room South (4) [Video]"
        )
        XCTAssertEqual(
            EventLocationFormatter.format(twoRooms, maxEntries: 5),
            "Room North (8) [Video], Room South (4) [Video]"
        )
    }

    func testLimitBelowOneStillShowsOneEntry() {
        XCTAssertEqual(EventLocationFormatter.format("Room A, Room B", maxEntries: 0), "Room A +1")
    }

    func testMissingOrBlankLocationReturnsNil() {
        XCTAssertNil(EventLocationFormatter.format(nil, maxEntries: 3))
        XCTAssertNil(EventLocationFormatter.format("", maxEntries: 3))
        XCTAssertNil(EventLocationFormatter.format(" , \n ,", maxEntries: 3))
    }

    func testNewlinesAreFlattened() {
        XCTAssertEqual(EventLocationFormatter.format("Room\nA", maxEntries: 1), "Room A")
        XCTAssertEqual(EventLocationFormatter.format("Room\r\nA", maxEntries: 1), "Room A")
        XCTAssertNil(EventLocationFormatter.format("\r\n", maxEntries: 1))
    }
}
