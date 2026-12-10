import Foundation
import XCTest
@testable import KeylineCore

final class ApplicationSourceTests: XCTestCase {
    func testNamedShortcutEncodesTheExactNameAndKeepsAnExistingID() throws {
        let id = UUID()
        let item = try ApplicationSource.makeShortcut(name: "Launch Maps", destination: "Maps + café & dinner", id: id)
        let components = try XCTUnwrap(URLComponents(url: item.url, resolvingAgainstBaseURL: false))

        XCTAssertEqual(item.id, id)
        XCTAssertEqual(components.scheme, "shortcuts")
        XCTAssertEqual(components.host, "run-shortcut")
        XCTAssertEqual(components.queryItems, [URLQueryItem(name: "name", value: "Maps + café & dinner")])
        XCTAssertTrue(item.url.absoluteString.contains("%2B"))
        XCTAssertThrowsError(try ApplicationSource.makeShortcut(name: "file", destination: "file:///tmp/test.app"))
    }
}
