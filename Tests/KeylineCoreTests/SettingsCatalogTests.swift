import XCTest
@testable import KeylineCore

final class SettingsCatalogTests: XCTestCase {
    func testCloudSourcesAndPreferencesStaySeparateFromLiveMacReaders() {
        XCTAssertEqual(SettingsGroup.cloud.panes, [.files, .drive, .mail, .personal])
        XCTAssertEqual(SettingsGroup.cloud.filters, [.files, .drive, .calendar, .contacts, .mail, .reminders])
        #if os(macOS)
        XCTAssertEqual(SettingsGroup.visible.map(\.title), ["Cloud", "Local", "Keyline"])
        XCTAssertEqual(SettingsGroup.local.panes, [.device])
        XCTAssertEqual(SettingsGroup.local.filters, [.bookmark, .safari, .apps, .shortcuts])
        XCTAssertEqual(SettingsGroup.preferences.panes, [.sync, .general, .updates])
        #else
        XCTAssertEqual(SettingsGroup.visible.map(\.title), ["Cloud", "Keyline"])
        XCTAssertTrue(SettingsGroup.local.panes.isEmpty)
        XCTAssertTrue(SettingsGroup.local.filters.isEmpty)
        XCTAssertEqual(SettingsGroup.preferences.panes, [.sync, .general])
        #endif
        let pages = SettingsGroup.visible.flatMap(\.panes)
        XCTAssertEqual(pages.count, Set(pages).count)
        XCTAssertEqual(Set(pages), Set(SettingsPane.allCases))
        XCTAssertEqual(Set(pages.map(\.title)).count, pages.count)
        XCTAssertTrue(Set(pages.map(\.rawValue)).isDisjoint(with: ["apps", "safari", "shortcuts"]))
    }

    func testFiltersOnlyLinkToVisibleSettings() throws {
        let filters = SettingsGroup.visible.flatMap(\.filters)
        XCTAssertEqual(filters.count, Set(filters).count)
        XCTAssertNil(SettingsPane(source: nil))
        for group in SettingsGroup.visible {
            for source in group.filters {
                let pane = try XCTUnwrap(SettingsPane(source: source))
                XCTAssertTrue(group.panes.contains(pane))
            }
        }
        for source in SearchSource.allCases where source != .sample && !filters.contains(source) {
            XCTAssertNil(SettingsPane(source: source))
        }
        XCTAssertEqual(SettingsPane(source: .sample), .general)
    }
}
