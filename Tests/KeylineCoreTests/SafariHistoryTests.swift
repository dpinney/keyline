import Foundation
import XCTest
@testable import KeylineCore

final class SafariHistoryTests: XCTestCase {
    typealias Visit = SafariHistorySource.Visit
    let history = SafariHistorySource()

    func testLatestVisitWinsAcrossProfilesWithoutRecordingCredentials() throws {
        var byURL = [String: SafariHistorySource.Record]()
        let url = "https://example.com/report"
        try history.merge([
            Visit(url: "HTTPS://EXAMPLE.com/report", title: "Earlier", lastVisitMicroseconds: 10),
            Visit(url: url, title: "Updated \n title", lastVisitMicroseconds: 42),
            Visit(url: "http://portal.example/agenda", title: nil, lastVisitMicroseconds: 21)
        ], into: &byURL)
        try history.merge([
            Visit(url: url, title: "Older", lastVisitMicroseconds: 17),
            Visit(url: "http://user:pass@example.com", title: "Private", lastVisitMicroseconds: 82)
        ], into: &byURL)
        let items = history.searchItems(from: history.mostRecent(byURL))
        XCTAssertEqual(items.map(\.title), ["Updated title", "portal.example/agenda"])
        XCTAssertEqual(items.first?.url?.absoluteString, url)
        XCTAssertEqual(items.first?.source, .safari)
    }

    func testRejectsNonWebOrMalformedVisits() throws {
        var byURL = [String: SafariHistorySource.Record]()
        let invalid = ["", "https:///missing", "https://a.example/\nb", "https://example.com/\\b",
                       "file:///test", "keyline://search", "javascript:alert(1)", "https://name@example.com",
                       "https://example.com/" + String(repeating: "a", count: 8192)]
        try history.merge(invalid.map { Visit(url: $0, title: "Tag", lastVisitMicroseconds: 1) }
            + [Visit(url: "https://site.example/", title: "Tag", lastVisitMicroseconds: -1)], into: &byURL)
        XCTAssertTrue(byURL.isEmpty)
    }

    func testProfileOrderDoesNotChangeTheWinningTitleOrIDs() throws {
        let urls = ["https://first.example/a", "https://second.example/b"]
        let visits = urls.flatMap { url in
            [Visit(url: url, title: nil, lastVisitMicroseconds: 17),
             Visit(url: url, title: "Title", lastVisitMicroseconds: 17)]
        }
        var left = [String: SafariHistorySource.Record]()
        var right = [String: SafariHistorySource.Record]()
        try history.merge(visits, into: &left)
        try history.merge(visits.reversed(), into: &right)
        let items = history.searchItems(from: history.mostRecent(left))
        XCTAssertEqual(items, history.searchItems(from: history.mostRecent(right)))
        XCTAssertEqual(items.map(\.title), ["Title", "Title"])
        XCTAssertEqual(items.map(\.url?.absoluteString), urls)
    }
}
