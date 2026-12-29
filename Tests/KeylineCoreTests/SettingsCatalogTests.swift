import XCTest
@testable import KeylineCore

final class SettingsCatalogTests: XCTestCase {
    func testCloudAccountsAreSeparateFromLocalSourcesAndPreferences() {
        XCTAssertEqual(SettingsGroup.allCases.map(\.title), ["Cloud", "Local", "Keyline"])
        XCTAssertEqual(SettingsGroup.cloud.panes, [.files, .mail, .personal, .drive])
        #if os(macOS)
        XCTAssertEqual(SettingsGroup.local.panes, [.device, .safari, .apps, .shortcuts])
        XCTAssertEqual(SettingsGroup.preferences.panes, [.sync, .general, .updates])
        #else
        XCTAssertEqual(SettingsGroup.local.panes, [.safari, .apps, .shortcuts])
        XCTAssertEqual(SettingsGroup.preferences.panes, [.sync, .general])
        #endif
        let pages = SettingsGroup.allCases.flatMap(\.panes)
        XCTAssertEqual(pages.count, Set(pages).count)
        XCTAssertEqual(Set(pages), Set(SettingsPane.allCases))
        XCTAssertEqual(Set(pages.map(\.title)).count, pages.count)
    }

    func testFiltersMatchSettingsAndSelectedLocalFiltersStayVisible() throws {
        let filters = SettingsGroup.allCases.flatMap(\.filters)
        XCTAssertEqual(Set(filters), Set(SearchSource.allCases).subtracting([.sample]))
        XCTAssertEqual(filters.count, Set(filters).count)
        XCTAssertEqual(SettingsGroup.tabs(selected: nil), SettingsGroup.cloud.filters)
        for group in [SettingsGroup.cloud, .local] {
            for source in group.filters {
                let pane = try XCTUnwrap(SettingsPane(source: source))
                XCTAssertTrue(group.panes.contains(pane))
                let tabs = SettingsGroup.tabs(selected: source)
                XCTAssertEqual(tabs.filter { $0 == source }.count, 1)
                XCTAssertEqual(tabs.filter(SettingsGroup.local.filters.contains), group == .local ? [source] : [])
            }
        }
    }

    func testSourceGearLinksToTheRightSetupWithoutEnablingDeviceExtras() {
        let expected: [SearchSource: SettingsPane] = [
            .files: .files, .mail: .mail, .calendar: .personal, .contacts: .personal, .reminders: .personal,
            .drive: .drive, .bookmark: .safari, .safari: .safari, .shortcuts: .shortcuts, .apps: .apps,
            .sample: .general
        ]
        XCTAssertNil(SettingsPane(source: nil))
        for source in SearchSource.allCases {
            XCTAssertEqual(SettingsPane(source: source), expected[source])
        }
    }
}
