import Carbon
@testable import MeetingBar
import XCTest

final class ScriptsTests: XCTestCase {
    @MainActor
    func testSampleScriptUsesNextEventWithoutLinkBeforeLaterMeeting() {
        let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(12 * 3600)
        let noLink = makeFakeEvent(id: "no-link", start: now.addingTimeInterval(300), end: now.addingTimeInterval(600))
        let linked = makeFakeEvent(id: "linked", start: now.addingTimeInterval(900), end: now.addingTimeInterval(1800), withLink: true)
        var executedIDs: [String] = []
        var messages: [AppMessage] = []

        runAppleScriptForNextEvent(
            events: [linked, noLink], settings: EventSelectionSettings(AppSettings.empty.events), now: now,
            runScript: { event, type in
                executedIDs.append(event.id)
                XCTAssertEqual(type.rawValue, ScriptType.meetingStart.rawValue)
                let parameters = createAppleScriptParametersForEvent(event: event)
                XCTAssertEqual(parameters.atIndex(9)?.stringValue, "EMPTY")
                XCTAssertEqual(parameters.atIndex(10)?.stringValue, "EMPTY")
            },
            postMessage: { messages.append($0) }
        )

        XCTAssertEqual(executedIDs, ["no-link"])
        XCTAssertTrue(messages.isEmpty)
    }

    @MainActor
    func testSampleScriptRespectsSelectionFiltersAndReportsNoEligibleEvent() {
        let now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(12 * 3600)
        let noLink = makeFakeEvent(id: "no-link", start: now.addingTimeInterval(300), end: now.addingTimeInterval(600))
        var settings = AppSettings.empty.events
        settings.nonAllDayEvents = .hide_without_meeting_link
        var messages: [AppMessage] = []

        runAppleScriptForNextEvent(
            events: [noLink], settings: EventSelectionSettings(settings), now: now,
            runScript: { _, _ in XCTFail("A filtered event must not run the script") },
            postMessage: { messages.append($0) }
        )

        XCTAssertEqual(messages, [.nextMeetingMissing])
    }

    func testCreateAppleScriptParametersForEvent() {
        // Given: Create a test event with calendar information
        let calendar = MBCalendar(title: "Work Calendar", id: "x", source: "iCloud", email: nil, color: .black)
        let event = MBEvent(
            id: "test-id",
            lastModifiedDate: nil,
            title: "Test Meeting",
            status: .confirmed,
            notes: "Test Notes",
            location: "Meeting Room 1",
            url: URL(string: "https://zoom.us/j/5551112222")!,
            organizer: nil,
            attendees: [
                MBEventAttendee(email: "j@s.com", name: "John Smith", status: .accepted),
                MBEventAttendee(email: "p@s.com", name: "Olivia Smith", status: .accepted)
            ],
            startDate: Date(),
            endDate: Date().addingTimeInterval(3600),
            isAllDay: false,
            recurrent: true,
            calendar: calendar
        )

        // When: Create AppleScript parameters
        let parameters = createAppleScriptParametersForEvent(event: event)

        // Then: Verify all parameters are present and in correct order
        XCTAssertEqual(parameters.numberOfItems, 14, "Should have 14 parameters")

        // Verify calendar parameters (last two parameters)
        XCTAssertEqual(parameters.atIndex(14)?.stringValue, "John Smith <j@s.com>, Olivia Smith <p@s.com>", "Calendar source should be last parameter")
        XCTAssertEqual(parameters.atIndex(13)?.stringValue, "iCloud", "Calendar source should be last parameter")
        XCTAssertEqual(parameters.atIndex(12)?.stringValue, "Work Calendar", "Calendar name should be second to last")

        // Verify other parameters maintain their positions
        XCTAssertEqual(parameters.atIndex(11)?.stringValue, "Test Notes", "Notes parameter position")
        XCTAssertEqual(parameters.atIndex(10)?.stringValue, "Zoom", "Meeting service parameter position")
        XCTAssertEqual(parameters.atIndex(9)?.stringValue, "https://zoom.us/j/5551112222", "Meeting URL parameter position")
        XCTAssertEqual(parameters.atIndex(8)?.int32Value, 2, "Attendee count parameter position")
        XCTAssertTrue(parameters.atIndex(7)?.booleanValue ?? false, "Recurring parameter position")
        XCTAssertEqual(parameters.atIndex(6)?.stringValue, "Meeting Room 1", "Location parameter position")
        XCTAssertNotNil(parameters.atIndex(5)?.dateValue, "End date parameter position")
        XCTAssertNotNil(parameters.atIndex(4)?.dateValue, "Start date parameter position")
        XCTAssertFalse(parameters.atIndex(3)?.booleanValue ?? true, "All-day parameter position")
        XCTAssertEqual(parameters.atIndex(2)?.stringValue, "Test Meeting", "Title parameter position")
        XCTAssertEqual(parameters.atIndex(1)?.stringValue, "test-id", "Event ID parameter position")
    }

    func testEventIdParameterUsesScriptIdentifierNotInternalId() {
        // scriptIdentifier diverges from id for EventKit occurrences: id carries
        // a per-occurrence suffix for dedup, but meetingStart scripts must still
        // receive the raw identifier they were written against.
        let calendar = MBCalendar(title: "Work Calendar", id: "x", source: "iCloud", email: nil, color: .black)
        let event = MBEvent(
            id: "raw-id:1751610600",
            scriptIdentifier: "raw-id",
            lastModifiedDate: nil,
            title: "Standup",
            status: .confirmed,
            notes: nil,
            location: nil,
            url: nil,
            organizer: nil,
            startDate: Date(),
            endDate: Date().addingTimeInterval(1800),
            isAllDay: false,
            recurrent: true,
            calendar: calendar
        )

        let parameters = createAppleScriptParametersForEvent(event: event)

        XCTAssertEqual(
            parameters.atIndex(1)?.stringValue,
            "raw-id",
            "meetingStart eventId must be scriptIdentifier (raw), not the occurrence-composed id"
        )
        XCTAssertNotEqual(parameters.atIndex(1)?.stringValue, event.id)
    }

    func testCreateAppleScriptParametersWithEmptyCalendarInfo() {
        // Given: Create a test event with minimal calendar information
        let calendar = MBCalendar(title: "", id: "", source: "", email: nil, color: .black)

        let event = MBEvent(
            id: "test_event",
            lastModifiedDate: nil,
            title: "Test event",
            status: .confirmed,
            notes: nil,
            location: nil,
            url: nil,
            organizer: nil,
            startDate: Calendar.current.date(byAdding: .minute, value: 3, to: Date())!,
            endDate: Calendar.current.date(byAdding: .minute, value: 33, to: Date())!,
            isAllDay: false,
            recurrent: false,
            calendar: calendar
        )

        // When: Create AppleScript parameters
        let parameters = createAppleScriptParametersForEvent(event: event)

        // Then: Verify empty calendar values are handled correctly
        XCTAssertEqual(parameters.atIndex(13)?.stringValue, "", "Empty calendar source should be preserved")
        XCTAssertEqual(parameters.atIndex(12)?.stringValue, "", "Empty calendar name should be preserved")

        // Verify default values for optional parameters
        XCTAssertEqual(parameters.atIndex(11)?.stringValue, "EMPTY", "Empty notes should be 'EMPTY'")
        XCTAssertEqual(parameters.atIndex(10)?.stringValue, "EMPTY", "Empty meeting service should be 'EMPTY'")
        XCTAssertEqual(parameters.atIndex(9)?.stringValue, "EMPTY", "Empty meeting URL should be 'EMPTY'")
        XCTAssertEqual(parameters.atIndex(6)?.stringValue, "EMPTY", "Empty location should be 'EMPTY'")
    }

    func testCreateAppleScriptEventCarriesDocumentedJoinPayload() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let end = start.addingTimeInterval(1800)
        let attendees = [
            MBEventAttendee(email: "one@example.com", name: "One", status: .accepted),
            MBEventAttendee(email: "two@example.com", name: "Two", status: .accepted)
        ]
        let event = MBEvent(
            id: "join-event",
            lastModifiedDate: start,
            title: "Join payload",
            status: .confirmed,
            notes: "Agenda",
            location: "Room 42",
            url: URL(string: "https://zoom.us/j/5551112222"),
            organizer: nil,
            attendees: attendees,
            startDate: start,
            endDate: end,
            isAllDay: false,
            recurrent: false,
            calendar: MBCalendar(
                title: "Work",
                id: "work",
                source: "Google",
                email: nil,
                color: .black
            )
        )

        let appleEvent = createAppleScriptEvent(event: event, type: .meetingStart)
        let parameters = appleEvent.paramDescriptor(forKeyword: AEKeyword(keyDirectObject))

        XCTAssertEqual(
            appleEvent.paramDescriptor(forKeyword: AEKeyword(keyASSubroutineName))?.stringValue,
            ScriptType.meetingStart.rawValue
        )
        XCTAssertEqual(parameters?.atIndex(1)?.stringValue, event.scriptIdentifier)
        XCTAssertEqual(parameters?.atIndex(2)?.stringValue, event.title)
        XCTAssertEqual(parameters?.atIndex(3)?.booleanValue, event.isAllDay)
        XCTAssertEqual(parameters?.atIndex(4)?.dateValue, start)
        XCTAssertEqual(parameters?.atIndex(5)?.dateValue, end)
        XCTAssertEqual(parameters?.atIndex(6)?.stringValue, event.location)
        XCTAssertEqual(parameters?.atIndex(8)?.int32Value, 2)
        XCTAssertEqual(parameters?.atIndex(9)?.stringValue, event.meetingLink?.url.absoluteString)
        XCTAssertEqual(parameters?.atIndex(10)?.stringValue, MeetingServices.zoom.rawValue)
        XCTAssertEqual(parameters?.atIndex(11)?.stringValue, event.notes)
    }

    func testCreateAppleScriptParametersHandlesCustomMeetingService() {
        var event = makeFakeEvent(
            id: "custom-service",
            start: Date(),
            end: Date().addingTimeInterval(1800)
        )
        event.meetingLink = MeetingLink(
            service: nil,
            url: URL(string: "https://meetings.example.com/custom-room")!
        )

        let parameters = createAppleScriptParametersForEvent(event: event)

        XCTAssertEqual(parameters.atIndex(9)?.stringValue, event.meetingLink?.url.absoluteString)
        XCTAssertEqual(parameters.atIndex(10)?.stringValue, "EMPTY")
    }

    func testMissingMeetingStartHandlerIsRecognized() throws {
        // Run a top-level script (like the default join-script placeholder) through the same
        // NSUserAppleScriptTask path the app uses; it rejects the meetingStart event.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let scriptURL = dir.appendingPathComponent("noHandler.scpt")
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
        compile.arguments = ["-o", scriptURL.path, "-e", "return 1"]
        try compile.run()
        compile.waitUntilExit()

        let finished = expectation(description: "script finished")
        let taskError = ThreadSafeErrorBox()
        try NSUserAppleScriptTask(url: scriptURL).execute(withAppleEvent: makeMeetingStartEvent()) { _, error in
            taskError.set(error)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 10)

        let error = try XCTUnwrap(taskError.value) as NSError
        XCTAssertTrue(isMissingScriptHandler(error), "\(error.domain) \(error.code) \(error.userInfo)")
    }

    func testJoinScriptWithoutHandlerStillRuns() throws {
        // End to end through the app's join path: a handler-less script must fall back to plain execution.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let marker = dir.appendingPathComponent("ran")
        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
        compile.arguments = [
            "-o", dir.appendingPathComponent("joinEventScript.scpt").path,
            "-e", "do shell script \"touch '\(marker.path)'\""
        ]
        try compile.run()
        compile.waitUntilExit()

        let performer = SystemMeetingOpeningPerformer(settings: MeetingOpenSettings(
            defaultBrowser: systemDefaultBrowser,
            providerBrowsers: [:],
            runJoinEventScript: true,
            joinEventScriptLocation: dir
        ))
        performer.runJoinEventScriptIfConfigured(
            event: makeFakeEvent(id: "join", start: Date(), end: Date().addingTimeInterval(600), withLink: true)
        )

        let ran = expectation(for: NSPredicate { _, _ in FileManager.default.fileExists(atPath: marker.path) },
                              evaluatedWith: nil)
        wait(for: [ran], timeout: 10)
    }

    func testOtherScriptErrorsAreNotTreatedAsMissingHandler() {
        var errorInfo: NSDictionary?
        let script = NSAppleScript(source: "on meetingStart()\nerror \"boom\" number 42\nend meetingStart")!
        _ = script.executeAppleEvent(makeMeetingStartEvent(), error: &errorInfo)
        let info = errorInfo as? [String: Any]
        XCTAssertEqual(info?[NSAppleScript.errorNumber] as? Int, 42)
        XCTAssertFalse(isMissingScriptHandler(NSError(domain: NSCocoaErrorDomain, code: 0, userInfo: info)))
    }

    private func makeMeetingStartEvent() -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor.appleEvent(
            withEventClass: AEEventClass(kASAppleScriptSuite),
            eventID: AEEventID(kASSubroutineEvent),
            targetDescriptor: .null(),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(NSAppleEventDescriptor(string: "meetingstart"), forKeyword: AEKeyword(keyASSubroutineName))
        event.setParam(NSAppleEventDescriptor.list(), forKeyword: keyDirectObject)
        return event
    }
}

// The completion handler runs on another thread, so it cannot mutate a captured local var.
private final class ThreadSafeErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var error: Error?

    func set(_ error: Error?) {
        lock.lock()
        self.error = error
        lock.unlock()
    }

    var value: Error? {
        lock.lock()
        defer { lock.unlock() }
        return error
    }
}
