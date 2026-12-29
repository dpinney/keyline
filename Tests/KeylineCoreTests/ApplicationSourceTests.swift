import Foundation
import XCTest
@testable import KeylineCore

final class ApplicationSourceTests: XCTestCase {
    func testLegacyNamesMustBeDiscoveredLocallyBeforeTheyCanRun() throws {
        let suite = "Keyline.tests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var old = ShortcutCatalog()
        try old.add(["Manual name"])
        try old.setInput(.text, for: "Live name")
        #if os(macOS)
        old.replaceLibrary(with: [.init(id: UUID(), name: "Yesterday")])
        #endif
        try old.save(to: defaults)
        var settings = ShortcutCatalog.liveSettings(from: defaults)
        XCTAssertTrue(settings.items(alongside: []).isEmpty)
        XCTAssertEqual(settings.input(for: "Live name"), .text)
        #if os(macOS)
        settings.replaceLibrary(with: [.init(id: UUID(), name: "Live name")])
        XCTAssertEqual(settings.items(alongside: []).map(\.title), ["Live name"])
        try settings.saveSettings(to: defaults)
        XCTAssertTrue(ShortcutCatalog.liveSettings(from: defaults).items(alongside: []).isEmpty)
        settings.clearLibrary()
        XCTAssertTrue(settings.items(alongside: []).isEmpty)
        #endif
        XCTAssertEqual(ShortcutCatalog.load(from: defaults), old)
    }
}
