#if os(macOS) || os(iOS)
import Foundation
import XCTest
@testable import KeylineCore

final class SyncFolderTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var shared: URL { root.appendingPathComponent("Shared") }
    private var files: URL { shared.appendingPathComponent("Keyline Sync") }
    private var cache: URL { root.appendingPathComponent("Cache") }
    private let payload = Data("Example personal title https://example.org/a".utf8)

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root)
    }

    private func pair(_ code: String, create: Bool = true) throws -> SyncFolder {
        try SyncFolder.ephemeral(url: shared, key: code, cacheDirectory: cache, createIfMissing: create)
    }

    func testPairingRequiresMatchingCodeAndExistingMarkerOnReader() throws {
        let code = try SyncFolder.makeKey()
        XCTAssertEqual(code.count, 43)
        XCTAssertTrue(SyncFolder.isPairingCode(" \(code)\n"))
        XCTAssertFalse(SyncFolder.isPairingCode(String(repeating: "!", count: 43)))
        XCTAssertFalse(SyncFolder.isPairingCode(String(code.dropLast())))
        XCTAssertThrowsError(try pair(code, create: false))
        XCTAssertThrowsError(try pair("short"))
        XCTAssertThrowsError(try pair(code + "="))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.path))

        let mac = try pair(code)
        XCTAssertEqual(mac.name, "Shared")
        let phone = try pair(" \(code)\n", create: false)
        XCTAssertEqual(mac.key, phone.key)
        XCTAssertNil(try phone.read("safari"))
        try mac.write(payload, named: "safari")
        XCTAssertThrowsError(try pair(SyncFolder.makeKey()))
        XCTAssertEqual(try phone.read("safari"), payload)
        try phone.write(Data("iPhone".utf8), named: "learning-iphone")
        XCTAssertEqual(try mac.read("learning-iphone"), Data("iPhone".utf8))

        try FileManager.default.removeItem(at: files.appendingPathComponent("pairing.keyline"))
        XCTAssertThrowsError(try mac.write(Data(), named: "safari"))
        XCTAssertThrowsError(try phone.read("safari"))
        XCTAssertThrowsError(try pair(code))
    }

    func testIndexReadSkipsUnchangedVersionsAndManualRefreshAlwaysReads() throws {
        let folder = try pair(SyncFolder.makeKey())
        guard case .missing = try folder.readIndex(ifChangedSince: nil) else { return XCTFail("Missing index") }
        try folder.write(payload, named: "index")
        guard case .updated(let data, let revision) = try folder.readIndex(ifChangedSince: nil) else {
            return XCTFail("Expected the first index")
        }
        XCTAssertEqual(data, payload)
        let first = try XCTUnwrap(revision)
        guard case .unchanged = try folder.readIndex(ifChangedSince: first) else { return XCTFail("Unnecessary read") }
        guard case .updated = try folder.readIndex(ifChangedSince: nil) else { return XCTFail("Forced refresh skipped") }
        let replacement = Data(repeating: 97, count: payload.count)
        try folder.write(replacement, named: "index")
        guard case .updated(let next, _) = try folder.readIndex(ifChangedSince: first) else {
            return XCTFail("Missed a same-size replacement")
        }
        XCTAssertEqual(next, replacement)
        XCTAssertThrowsError(try folder.read("index", maximum: replacement.count - 1))
        XCTAssertEqual(try folder.read("index", maximum: replacement.count), replacement)
    }

    func testFailedCredentialSaveRollsBackOnlyItsOwnNewPairing() throws {
        let code = try SyncFolder.makeKey()
        func denied() throws -> SyncFolder {
            try SyncFolder.ephemeral(url: shared, key: code, cacheDirectory: cache) {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
        XCTAssertThrowsError(try denied())
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.path))

        let folder = try pair(code)
        try folder.write(payload, named: "index")
        XCTAssertThrowsError(try denied())
        XCTAssertEqual(try folder.read("index"), payload)
    }

    func testCiphertextIsRandomizedAndBoundToFilename() throws {
        let folder = try pair(SyncFolder.makeKey())
        let file = files.appendingPathComponent("safari.keyline")
        try folder.write(payload, named: "safari")
        let first = try Data(contentsOf: file)
        XCTAssertNil(first.range(of: payload))
        try folder.write(payload, named: "safari")
        var next = try Data(contentsOf: file)
        XCTAssertNotEqual(first, next)
        XCTAssertEqual(try folder.read("safari"), payload)
        try next.write(to: files.appendingPathComponent("learning-mac.keyline"))
        XCTAssertThrowsError(try folder.read("learning-mac"))
        next[0] ^= 1
        try next.write(to: file)
        XCTAssertThrowsError(try folder.read("safari"))
        try Data([0, 1, 2]).write(to: file)
        XCTAssertThrowsError(try folder.read("safari"))
        try folder.write(Data(), named: "safari")
        XCTAssertEqual(try folder.read("safari"), Data())
    }

    func testOfflineCacheIsEncryptedAndScopedToPair() throws {
        let code = try SyncFolder.makeKey()
        let first = try pair(code)
        try first.writeCache(payload, named: "safari")
        XCTAssertNil(try first.read("safari"))
        let peer = try SyncFolder.ephemeral(url: shared, key: code, cacheDirectory: root.appendingPathComponent("Peer"))
        XCTAssertNil(try peer.readCache("safari"))
        let id = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil).first)
        let file = id.appendingPathComponent("safari.keyline")
        let encrypted = try Data(contentsOf: file)
        XCTAssertNil(encrypted.range(of: payload))
        try encrypted.write(to: files.appendingPathComponent("safari.keyline"))
        XCTAssertThrowsError(try first.read("safari"))

        try FileManager.default.removeItem(at: shared)
        XCTAssertEqual(try first.readCache("safari"), payload)
        XCTAssertThrowsError(try first.read("safari"))
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let second = try pair(code)
        XCTAssertNil(try second.readCache("safari"))
        XCTAssertThrowsError(try first.write(payload, named: "safari"))
        try first.clearCache("safari")
        try first.clearCache("safari")
        XCTAssertNil(try first.readCache("safari"))
    }

    func testRefusesUnsafeNamesAndSymlinks() throws {
        let folder = try pair(SyncFolder.makeKey())
        for name in ["", "..", "../path", "folder/name", "/absolute", "pairing", "Pairing", "foo\0bar"] {
            XCTAssertThrowsError(try folder.write(payload, named: name))
            XCTAssertThrowsError(try folder.read(name))
            XCTAssertThrowsError(try folder.clearCache(name))
        }
        let outside = root.appendingPathComponent("Other")
        try payload.write(to: outside)
        let manager = FileManager.default
        try manager.createSymbolicLink(at: files.appendingPathComponent("safari.keyline"), withDestinationURL: outside)
        XCTAssertThrowsError(try folder.read("safari"))
        XCTAssertThrowsError(try folder.write(Data(), named: "safari"))
        XCTAssertEqual(try Data(contentsOf: outside), payload)

        let moved = root.appendingPathComponent("Moved")
        try manager.moveItem(at: files, to: moved)
        try manager.createSymbolicLink(at: files, withDestinationURL: moved)
        XCTAssertThrowsError(try folder.write(payload, named: "learning-mac"))
        XCTAssertThrowsError(try pair(folder.key))
        XCTAssertFalse(manager.fileExists(atPath: moved.appendingPathComponent("learning-mac.keyline").path))
    }

    func testRejectsOversizedFileBeforeLoading() throws {
        let folder = try pair(SyncFolder.makeKey())
        let url = files.appendingPathComponent("safari.keyline")
        try Data().write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        try handle.truncate(atOffset: UInt64(SyncFolder.maximumBytes + 29))
        try handle.close()
        XCTAssertThrowsError(try folder.read("safari"))
    }
}
#endif
