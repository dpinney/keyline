#if canImport(CryptoKit)
import Foundation
import XCTest
@testable import KeylineCore

final class SyncEngineTests: XCTestCase {
    let a = UUID(), b = UUID(), c = UUID(), library = UUID()
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    private func sync(_ device: UUID, _ clips: [HistoryClip], after prior: SyncReplica.State? = nil,
                      at now: Date = Date()) throws -> (SyncReplica.Output, [HistoryClip]) {
        try SyncReplica.history(clips, days: 30, folder: folder, library: library, device: device,
                                prior: prior, now: now)
    }

    func testImageWithOCRTransfersOnceAndFilesAndPinsStayOutOfHistory() throws {
        let image = HistoryClip(text: "", kind: .image, imageData: Data([1,2,3]), recognizedText: "pencil")
        let pin = HistoryClip(text: "elsewhere", kind: .text, pinned: true)
        let board = HistoryClip(text: "elsewhere", kind: .text, board: "Work")
        let file = HistoryClip(text: "file:///private/secret", kind: .file)
        let (first, _) = try sync(a, [file, board, pin, image])
        XCTAssertTrue(first.changed)
        XCTAssertEqual(first.values.count, 1)
        let (second, received) = try sync(b, [])
        XCTAssertEqual(received, [image])
        let (repeatSync, _) = try sync(b, received, after: second.state)
        XCTAssertFalse(repeatSync.changed)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .filter { $0.hasSuffix(".data") }.count, 1)
        let receipt = try JSONEncoder().encode(repeatSync.state)
        XCTAssertFalse(String(decoding: receipt, as: UTF8.self).contains("pencil"))
    }

    func testUnobservedOfflineEditsKeepBothVersionsExactlyOnce() throws {
        let original = HistoryClip(text: "seed", kind: .text)
        let (first, _) = try sync(a, [original])
        let (second, _) = try sync(b, [])
        var left = original, right = original
        left.text = "first"
        right.text = "second"
        let (edited, _) = try sync(a, [left], after: first.state)
        let (reconciled, both) = try sync(b, [right], after: second.state)
        XCTAssertEqual(reconciled.collisions, 1)
        XCTAssertEqual(Set(both.map(\.text)), ["first", "second"])
        XCTAssertEqual(Set(both.map(\.id)).count, 2)
        let (next, received) = try sync(a, [left], after: edited.state)
        XCTAssertEqual(received.count, 2)
        XCTAssertEqual(Set(received.map(\.id)), Set(both.map(\.id)))
        XCTAssertFalse(try sync(a, received, after: next.state).0.changed)
        XCTAssertFalse(try sync(b, both, after: reconciled.state).0.changed)
    }

    func testDeleteSurvivesRestartAndStalePeersButDoesNotDiscardNewEdit() throws {
        let original = HistoryClip(text: "seed", kind: .text)
        let (first, _) = try sync(a, [original])
        let (second, _) = try sync(b, [])
        let (third, _) = try sync(c, [])
        let (deleted, _) = try sync(a, [], after: first.state)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .contains { $0.hasSuffix(".data") })
        let receipt = try PropertyListEncoder().encode(second.state)
        let restored = try PropertyListDecoder().decode(SyncReplica.State.self, from: receipt)
        XCTAssertTrue(try sync(b, [original], after: restored).1.isEmpty)
        var fresh = original
        fresh.text = "edited offline"
        XCTAssertEqual(try sync(c, [fresh], after: third.state).1, [fresh])
        XCTAssertEqual(try sync(a, [], after: deleted.state).1, [fresh])
    }

    func testExpiryWinsAndDoesNotRequireOriginalDeviceOnline() throws {
        let original = HistoryClip(text: "temporary", kind: .text)
        _ = try sync(a, [original])
        let (_, received) = try sync(b, [], at: original.expiration(days: 30))
        XCTAssertTrue(received.isEmpty)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .contains { $0.hasSuffix(".data") })
    }

    func testRefuseMissingManifestAndPartialPayload() throws {
        let (first, _) = try sync(a, [HistoryClip(text: "important", kind: .text)])
        let contents = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let data = try XCTUnwrap(contents.first { $0.pathExtension == "data" })
        let manifest = try XCTUnwrap(contents.first { $0.pathExtension == "plist" })
        try Data("truncated".utf8).write(to: data)
        XCTAssertThrowsError(try sync(b, []))
        try FileManager.default.removeItem(at: manifest)
        XCTAssertThrowsError(try sync(a, [], after: first.state))
    }

    func testInterruptedAfterUploadBeforeReceiptCanRetry() throws {
        let original = HistoryClip(text: "seed", kind: .text)
        let (first, _) = try sync(a, [original])
        let second = HistoryClip(text: "second", kind: .text)
        _ = try sync(a, [original,second], after: first.state)
        let retry = try sync(a, [original,second], after: first.state)
        XCTAssertEqual(retry.1.count, 2)
        XCTAssertEqual(retry.0.collisions, 0)
        XCTAssertEqual(try sync(b, []).1.count, 2)
    }

    func testExplicitLauncherChoicesOnlyAndNoImplicitReenable() throws {
        let item = SearchItem(id: "drive:123", title: "private title", detail: "detail", url: nil, source: .drive, icon: "doc")
        var source = SearchUsage()
        source.setFavorite(true, for: item)
        source.setPreferred(item, for: "ab", source: .drive)
        source.recordOpen(item, query: "personal", source: .drive)
        let (sent, _) = try SharedLauncher(usage: source, suggestions: false)
            .exchange(in: folder, library: library, device: a, prior: nil)
        let payload = sent.values.values.map { String(decoding: $0, as: UTF8.self) }.joined()
        XCTAssertFalse(payload.contains("personal"))
        XCTAssertFalse(payload.contains("private title"))
        let (received, merged) = try SharedLauncher(usage: SearchUsage(), suggestions: true)
            .exchange(in: folder, library: library, device: b, prior: nil)
        XCTAssertFalse(merged.suggestions)
        var destination = SearchUsage()
        destination.recordOpen(item, query: "local")
        destination.applyShared(assignments: merged.assignments, favorites: merged.favorites)
        XCTAssertTrue(destination.isFavorite(item.id))
        XCTAssertEqual(destination.preferredID(for: "ab", source: .drive), item.id)
        XCTAssertEqual(destination.preferredID(for: "local"), item.id)
        XCTAssertNil(destination.preferredID(for: "personal", source: .drive))
        destination.applyShared(assignments: [:], favorites: [])
        _ = try SharedLauncher(usage: destination, suggestions: true)
            .exchange(in: folder, library: library, device: b, prior: received.state)
        let (_, cleared) = try SharedLauncher(usage: source, suggestions: false)
            .exchange(in: folder, library: library, device: a, prior: sent.state)
        XCTAssertTrue(cleared.assignments.isEmpty)
        XCTAssertTrue(cleared.favorites.isEmpty)
        XCTAssertTrue(cleared.suggestions)
        XCTAssertFalse(SearchUsage.validSharedAssignment("drive:ab", id: "contact:123"))
    }
}
#endif
