import Foundation
import XCTest
@testable import KeylineCore

final class RecordHandoffTests: XCTestCase {
    private let uuid = "49F0B89E-66D1-42CA-8BE9-4D01DDF009A1"

    func testContactUsesAddressBookRecordWithoutAnEditAction() throws {
        let url = try XCTUnwrap(RecordLink.contact(uuid + ":ABPerson"))
        XCTAssertEqual(url.absoluteString.removingPercentEncoding, "addressbook://\(uuid):ABPerson")
        XCTAssertEqual(url, RecordLink.contact(uuid))
        XCTAssertNil(url.query)
    }

    func testReminderUsesLocalIDAndRejectsOtherURLs() throws {
        let url = try XCTUnwrap(RecordLink.reminder(uuid))
        XCTAssertEqual(url.absoluteString, "x-apple-reminderkit://REMCDReminder/\(uuid)")
        for value in ["", "reminder:server:" + uuid, "https://example.org/", uuid + "?edit", uuid + "/details"] {
            XCTAssertNil(RecordLink.reminder(value))
            XCTAssertNil(RecordLink.contact(value))
            XCTAssertNil(CalendarOccurrence(eventID: uuid, itemID: value, occurrence: nil).calendarURL(start: .now))
        }
    }

    func testSeriesUsesOriginalOccurrenceAndKeepsExistingLearnedIDs() throws {
        let eventID = "account:series"
        let initial = Date(timeIntervalSinceReferenceDate: 0)
        let next = initial.addingTimeInterval(7 * 86_400)
        let first = CalendarOccurrence(eventID: eventID, itemID: uuid, occurrence: initial)
        let second = CalendarOccurrence(eventID: eventID, itemID: uuid, occurrence: next)
        let moved = next.addingTimeInterval(3_600)
        XCTAssertEqual(first.searchID, "calendar:account:series:0.0")
        XCTAssertNotEqual(first.searchID, second.searchID)
        XCTAssertNotEqual(first.calendarURL(start: initial), second.calendarURL(start: moved))
        XCTAssertEqual(second.calendarURL(start: moved)?.absoluteString,
                       "ical://ekevent/20010108T000000Z/\(uuid)?method=show&options=more")
        let single = CalendarOccurrence(eventID: eventID, itemID: uuid, occurrence: nil)
        XCTAssertEqual(single.searchID, "calendar:account:series")
        XCTAssertEqual(single.calendarURL(start: moved)?.path, "/20010108T010000Z/\(uuid)")
    }
}
