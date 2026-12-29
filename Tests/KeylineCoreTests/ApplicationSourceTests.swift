import Foundation
import XCTest
@testable import KeylineCore

final class ApplicationSourceTests: XCTestCase {
    func testLegacyNamesMustBeDiscoveredLocallyBeforeTheyCanRun() throws {
        let suite = "Keyline.tests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = Data("""
        {"saved":[{"id":"\(UUID())","name":"Manual name"}],"automatic":true,
         "library":[{"id":"\(UUID())","name":"Yesterday"}],"inputs":{"Live name":"text"}}
        """.utf8)
        let key = "keyline.shortcutCatalog.v1"
        defaults.set(old, forKey: key)
        var settings = ShortcutCatalog.liveSettings(from: defaults)
        XCTAssertTrue(settings.items.isEmpty)
        XCTAssertEqual(settings.input(for: "Live name"), .text)
        XCTAssertThrowsError(try settings.setInput(.text, for: "Manual name"))
        settings.replaceLibrary(with: [.init(id: UUID(), name: "Live name")])
        XCTAssertEqual(settings.items.map(\.title), ["Live name"])
        try settings.saveSettings(to: defaults)
        XCTAssertTrue(ShortcutCatalog.liveSettings(from: defaults).items.isEmpty)
        settings.clearLibrary()
        XCTAssertTrue(settings.items.isEmpty)
        XCTAssertEqual(defaults.data(forKey: key), old)
    }
}
