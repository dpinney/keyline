import XCTest
@testable import KeylineCore

final class SettingsCatalogTests: XCTestCase {
    func testSharedSetupComesFirstAndCustomSourcesAreSeparate() {
        XCTAssertEqual(SettingsGroup.allCases, [.shared, .custom, .device])
        XCTAssertEqual(SettingsGroup.shared.panes, [.files, .mail, .personal, .sync])
        XCTAssertEqual(SettingsGroup.custom.panes, [.drive, .safari, .shortcuts, .apps])
        #if os(macOS)
        XCTAssertEqual(SettingsGroup.device.panes, [.device, .general, .updates])
        #else
        XCTAssertEqual(SettingsGroup.device.panes, [.device, .general])
        #endif
        let pages = SettingsGroup.allCases.flatMap(\.panes)
        XCTAssertEqual(pages.count, Set(pages).count)
        XCTAssertEqual(Set(pages), Set(SettingsPane.allCases))
        XCTAssertEqual(Set(pages.map(\.title)).count, pages.count)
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
