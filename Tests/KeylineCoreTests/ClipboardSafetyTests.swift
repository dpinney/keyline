import Foundation
import XCTest
@testable import KeylineCore

// The test suite never touches the user's pasteboard, App Group or saved history.
final class ClipboardSafetyTests: XCTestCase {
    private let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    func testDedupPreservesIdentityAndBoardWithoutNormalizingPayload() throws {
        let original = HistoryClip(text: "Café\n", name: "Greeting", kind: .text, created: now,
                                   source: "Notes", pinned: true, board: "Replies")
        let other = HistoryClip(text: "Other", kind: .text)
        let duplicate = HistoryClip(text: original.text, kind: .text, created: now.addingTimeInterval(25))
        let updated = ClipboardRules.upserting(duplicate, into: [other, original])
        XCTAssertEqual(updated.map(\.id), [original.id, other.id])
        XCTAssertEqual(updated[0].created, duplicate.created)
        XCTAssertEqual(updated[0].name, "Greeting")
        XCTAssertEqual(updated[0].source, "Notes")
        XCTAssertTrue(updated[0].pinned)
        XCTAssertEqual(updated[0].board, "Replies")
        let decomposed = HistoryClip(text: "Cafe\u{301}\n", kind: .text)
        XCTAssertEqual(ClipboardRules.upserting(decomposed, into: updated).count, 3)
        XCTAssertTrue(updated[0].matches(["CAFE", "NOTES", "replies", "greeting"]))
        XCTAssertFalse(updated[0].matches(["cafe", "missing"]))
    }

    func testBoundedEvictionNeverDropsBoardPinOrProposedItem() {
        let new = HistoryClip(text: "new", kind: .text)
        let old = HistoryClip(text: "old", kind: .text)
        let board = HistoryClip(text: "A", kind: .text, board: "Keep")
        let pin = HistoryClip(text: "B", kind: .text, pinned: true)
        let all = [new, old, board, pin]
        XCTAssertEqual(ClipboardRules.bounded(all, keeping: new.id, limit: 3), [new, board, pin])
        XCTAssertEqual(ClipboardRules.bounded(all, keeping: new.id, bytes: 5), [new, board, pin])
        XCTAssertNil(ClipboardRules.bounded(all, keeping: new.id, bytes: 4))
        XCTAssertNil(ClipboardRules.bounded(all, keeping: new.id, limit: 2))
    }

    func testKeyboardExpiryAndTextLimitsApplyBeforeTruncating() {
        let cutoff = now.addingTimeInterval(-86_400)
        let excluded = [
            HistoryClip(text: "expired", kind: .text, created: cutoff),
            HistoryClip(text: "file:///tmp/title", kind: .file, created: now, pinned: true),
            HistoryClip(text: "private caption", kind: .image, imageData: Data([1]), created: now),
            HistoryClip(text: String(repeating: "☀", count: 683), kind: .text, created: now),
            HistoryClip(text: " \t\n", kind: .text, created: now)
        ]
        let pin = HistoryClip(text: "keep", kind: .text, created: cutoff, pinned: true)
        let board = HistoryClip(text: "board", kind: .text, created: cutoff, board: "Keep")
        let recent = (0..<120).map { HistoryClip(text: "Item \($0)", kind: .text, created: now) }
        let result = ClipboardRules.keyboard(excluded + [pin, board] + recent, days: 1, now: now)
        XCTAssertEqual(result, [pin, board] + recent.prefix(98))
        XCTAssertEqual(ClipboardRules.keyboard(excluded, days: 0, now: now), [excluded[0]])
    }

    func testPrivateMarkersOverridePlainTextFallbackAndExclusionsAreExact() {
        XCTAssertTrue(ClipboardRules.isPrivate(types: ["public.text", "org.nspasteboard.ConcealedType"]))
        XCTAssertTrue(ClipboardRules.isPrivate(types: ["org.nspasteboard.TransientType"]))
        XCTAssertFalse(ClipboardRules.isPrivate(types: ["public.utf8-plain-text"]))
        XCTAssertTrue(ClipboardRules.excluded(name: nil, bundle: "com.1password.1password", exclusions: ""))
        let list = " Safari, Notes\n org.example.editor "
        XCTAssertTrue(ClipboardRules.excluded(name: "NOTES", bundle: nil, exclusions: list))
        XCTAssertTrue(ClipboardRules.excluded(name: nil, bundle: "org.example.Editor", exclusions: list))
        XCTAssertFalse(ClipboardRules.excluded(name: "Notes Pro", bundle: nil, exclusions: list))
    }

    func testMalformedRecordsAreRejected() {
        XCTAssertFalse(HistoryClip(text: "https://example.org", kind: .file).valid)
        XCTAssertFalse(HistoryClip(text: "missing bytes", kind: .image).valid)
        XCTAssertFalse(HistoryClip(text: "missing formatting", kind: .richText).valid)
        XCTAssertFalse(HistoryClip(text: "abc", kind: .text, imageData: Data([0])).valid)
        XCTAssertFalse(HistoryClip(text: "abc", kind: .text, board: String(repeating: "a", count: 81)).valid)
        XCTAssertFalse(HistoryClip(text: String(repeating: "x", count: 1_000_001), kind: .text).valid)
        XCTAssertEqual(ClipKind.classify("https://example.com/a"), .link)
        XCTAssertEqual(ClipKind.classify("javascript:alert(1)"), .text)
    }

    #if canImport(SQLite3)
    func testAtomicRollbackAfterTentativeRemovalAndInsert() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = try ClipboardDisk(directory: directory)
        let original = HistoryClip(text: "original", kind: .text, created: now, pinned: true)
        try database.write([original], replacing: [])
        let fresh = HistoryClip(text: "fresh", kind: .text, created: now.addingTimeInterval(1))
        let invalid = HistoryClip(text: "", kind: .text)
        XCTAssertThrowsError(try database.write([fresh, invalid], replacing: [original]))
        XCTAssertEqual(try ClipboardDisk(directory: directory).read(), [original])
        try database.write([fresh, original], replacing: [original])
        XCTAssertEqual(try ClipboardDisk(directory: directory).read(), [fresh, original])
    }
    #endif

    #if os(macOS) || os(iOS)
    @MainActor
    func testLocalOptInReloadExpiryAndQueueCleanup() async throws {
        let suite = "ClipboardTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = ClipStore(directory: directory, defaults: defaults)
        XCTAssertFalse(store.monitoring)
        XCTAssertFalse(store.shareWithKeyboard)
        XCTAssertEqual(store.retentionDays, 30)
        store.shareWithKeyboard = true
        store.retentionDays = 0
        let old = Date().addingTimeInterval(-2 * 86_400)
        XCTAssertTrue(store.add(HistoryClip(text: "Old", kind: .text, created: old)))
        let expired = try XCTUnwrap(store.clips.first)
        store.toggleQueued(expired)
        XCTAssertTrue(store.add(HistoryClip(text: "Keep", kind: .text, created: old, board: "Pinned")))
        store.retentionDays = 1
        XCTAssertTrue(store.queue.isEmpty)
        XCTAssertEqual(store.clips.map(\.text), ["Keep"])
        XCTAssertTrue(store.addText("New"))
        XCTAssertTrue(store.clear())
        let restored = ClipStore(directory: directory, defaults: defaults)
        XCTAssertTrue(restored.shareWithKeyboard)
        XCTAssertEqual(restored.retentionDays, 1)
        XCTAssertEqual(restored.clips.map(\.text), ["Keep"])
        XCTAssertEqual(restored.boards, ["Pinned"])
        XCTAssertTrue(restored.clear(includingPinned: true))
        XCTAssertTrue(ClipStore(directory: directory, defaults: defaults).clips.isEmpty)
    }

    @MainActor
    func testSyncRejectsUnprotectedConflictingAndOverCapacityBatches() async throws {
        let suite = "ClipboardTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = ClipStore(directory: directory, defaults: defaults)
        XCTAssertTrue(store.addText("Local only"))
        let local = store.clips
        let remote = HistoryClip(text: "Remote", kind: .text, board: "Saved")
        XCTAssertFalse(store.applySync(local, removingPins: []))
        XCTAssertFalse(store.applySync([remote, remote], removingPins: []))
        XCTAssertFalse(store.applySync([remote], removingPins: [remote.id]))
        let full = (0..<500).map { HistoryClip(text: "\($0)", kind: .text, pinned: true) }
        XCTAssertFalse(store.applySync(full, removingPins: []))
        XCTAssertEqual(store.clips, local)
        XCTAssertTrue(store.applySync([remote], removingPins: []))
        XCTAssertTrue(store.applySync([remote], removingPins: []))
        XCTAssertEqual(store.clips.count, 2)
        XCTAssertTrue(store.applySync([], removingPins: [remote.id]))
        XCTAssertFalse(try XCTUnwrap(store.clips.first(where: { $0.id == remote.id })).protected)
        XCTAssertTrue(store.clips.contains(local[0]))
    }
    #endif
}
