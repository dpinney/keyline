import Foundation
import XCTest
@testable import KeylineCore
#if canImport(Contacts) && canImport(EventKit)
import Contacts
import EventKit
#endif

final class SettingsCatalogTests: XCTestCase {
    func testSevenSearchSourcesOnlyFiveRequireSetup() {
        let expected: [SearchSource] = [.drive, .mail, .calendar, .contacts, .reminders]
        XCTAssertEqual(SearchSource.accounts, expected)
        XCTAssertEqual(SearchSource.allCases, expected + [.clipboard, .snippets])
        XCTAssertEqual(expected.map(\.title), ["Google Drive", "Fastmail", "Calendar", "Contacts", "Reminders"])
        XCTAssertEqual(SettingsGroup.accounts.panes, [.source(.drive), .source(.mail)])
        XCTAssertEqual(SettingsGroup.apple.panes, [.source(.calendar), .source(.contacts), .source(.reminders)])
        let panes = SettingsGroup.allCases.flatMap(\.panes)
        XCTAssertEqual(Set(panes).count, panes.count)
        XCTAssertEqual(panes.compactMap { pane -> SearchSource? in
            if case .source(let source) = pane { return source }
            return nil
        }, expected)
        XCTAssertEqual(OnlineAccount.allCases, [.drive, .fastmail])
        for removed in ["apps", "files", "bookmark", "safari", "shortcuts", "sample"] {
            XCTAssertNil(SearchSource(rawValue: removed))
        }
    }

    #if canImport(Contacts) && canImport(EventKit)
    func testOnlyAccountBackedAppleStoresQualify() {
        XCTAssertFalse(AccountStore.includes(CNContainerType.local))
        XCTAssertFalse(AccountStore.includes(CNContainerType.unassigned))
        XCTAssertTrue(AccountStore.includes(CNContainerType.exchange))
        XCTAssertTrue(AccountStore.includes(CNContainerType.cardDAV))
        XCTAssertFalse(AccountStore.includes(EKSourceType.local))
        XCTAssertFalse(AccountStore.includes(EKSourceType.birthdays))
        XCTAssertTrue(AccountStore.includes(EKSourceType.calDAV))
        XCTAssertTrue(AccountStore.includes(EKSourceType.exchange))
    }
    #endif
}
