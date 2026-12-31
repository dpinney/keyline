import Foundation
import XCTest
@testable import KeylineCore

final class PastePolicyTests: XCTestCase {
    private func allowed(_ destination: Int32? = 2, current: Int32? = 2, running: Bool = true,
                         granted: Bool = true, secure: Bool = false, excluded: Bool = false,
                         change: Int = 55) -> Bool {
        let policy = DirectPastePolicy(destination: destination, owner: 1, changeCount: 55)
        return policy.permits(frontmost: current, stillRunning: running, permitted: granted, secure: secure,
                              excluded: excluded, currentChangeCount: change)
    }

    func testOnlyPasteToTheOriginalLiveDestination() {
        XCTAssertTrue(allowed())
        XCTAssertFalse(allowed(nil, current: nil))
        XCTAssertFalse(allowed(0, current: 0))
        XCTAssertFalse(allowed(1, current: 1))
        XCTAssertFalse(allowed(current: nil))
        XCTAssertFalse(allowed(current: 3))
        XCTAssertFalse(allowed(running: false))
        XCTAssertFalse(allowed(change: 56))
    }

    func testBlockedInputsFallBackToTheClipboard() {
        XCTAssertFalse(allowed(granted: false))
        XCTAssertFalse(allowed(secure: true))
        XCTAssertFalse(allowed(excluded: true))
    }

    func testOnlyEligibleQueueMembersInSelectedOrder() {
        let now = Date()
        let link = HistoryClip(text: "https://example.org/", kind: .link)
        let rich = HistoryClip(text: "  Text\n", kind: .richText, rtf: Data([1, 2]))
        let unselected = HistoryClip(text: "Unselected", kind: .text)
        let old = HistoryClip(text: "Expired", kind: .text, created: now.addingTimeInterval(-86_400))
        let file = HistoryClip(text: "file:///private", kind: .file)
        let image = HistoryClip(text: "Recognized text", kind: .image)
        let clips = [link, rich, old, file, image, unselected]
        let order = [image.id, UUID(), rich.id, file.id, old.id, link.id]
        func selected(limit: Int, days: Int = 1) -> [HistoryClip] {
            PasteQueuePolicy.textEntries(ids: order, clips: clips, days: days, now: now, limit: limit)
        }
        XCTAssertEqual(selected(limit: 10), [rich, link])
        XCTAssertEqual(selected(limit: 1), [rich])
        XCTAssertEqual(selected(limit: 0), [])
        XCTAssertEqual(selected(limit: 10, days: 0), [rich, old, link])
        XCTAssertEqual(selected(limit: 10).first?.text, "  Text\n")
    }

    func testByteLimitNeverTruncatesQueuedText() {
        let max = String(repeating: "é", count: 1024)
        let clips = [max + "x", " ", "null\0byte", max].map { HistoryClip(text: $0, kind: .text) }
        let eligible = PasteQueuePolicy.textEntries(ids: clips.map(\.id), clips: clips, days: 0, now: Date(), limit: 100)
        XCTAssertEqual(eligible.map(\.text), [max])
    }
}
