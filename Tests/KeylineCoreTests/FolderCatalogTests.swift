import Foundation
#if canImport(FileProvider)
import FileProvider
#endif
import XCTest
@testable import KeylineCore

final class FolderCatalogTests: XCTestCase {
    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testNestedTitlesIgnoreHiddenTreesAndLinks() throws {
        let sandbox = try temporaryFolder()
        let root = sandbox.appendingPathComponent("Selected", isDirectory: true)
        let folder = root.appendingPathComponent("Café #maybee", isDirectory: true)
        let hidden = root.appendingPathComponent(".hidden", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try manager.createDirectory(at: hidden, withIntermediateDirectories: true)
        try Data("body only".utf8).write(to: folder.appendingPathComponent("Notes #1.txt"))
        try Data().write(to: hidden.appendingPathComponent("Hidden.txt"))
        try Data().write(to: sandbox.appendingPathComponent("Outside.txt"))
        try manager.createSymbolicLink(at: root.appendingPathComponent("Escape"), withDestinationURL: sandbox)

        let grant = UUID()
        let scan = try FolderCatalog.enumerate(in: root)
        XCTAssertFalse(scan.truncated)
        XCTAssertFalse(scan.partial)
        let items = scan.entries.map { $0.item(grant: grant, rootName: "Selected") }
        XCTAssertEqual(Set(items.map(\.title)), ["Café #maybee", "Notes #1.txt"])
        let item = try XCTUnwrap(items.first { !$0.isFolder })
        XCTAssertEqual(item.detail, "Selected / Café #maybee")
        XCTAssertEqual(FolderCatalog.location(item.id)?.relativePath, "Café #maybee/Notes #1.txt")
        XCTAssertEqual(FolderCatalog.grantID(for: item), grant)
        XCTAssertNil(item.url)
        XCTAssertNil(item.keywords)
        XCTAssertTrue(SearchIndex(items: items).search("body only").isEmpty)
        let browse = try FolderCatalog.enumerate(in: root, directoriesOnly: true)
        XCTAssertEqual(browse.entries.map(\.pathComponents), [["Café #maybee"]])
    }

    func testGrantRemountPreservesAbbreviationAndLiteralFileName() throws {
        let root = UUID()
        let path = ["2026", "Notes: 75% #maybee.pdf"]
        let old = FolderCatalog.Entry(path: "/old/2026/Notes: 75% #maybee.pdf", pathComponents: path, isFolder: false)
        let new = FolderCatalog.Entry(path: "/new/2026/Notes: 75% #maybee.pdf", pathComponents: path, isFolder: false)
        let before = old.item(grant: root, rootName: "Old")
        let after = new.item(grant: root, rootName: "New")
        XCTAssertEqual(before.id, after.id)
        XCTAssertEqual(FolderCatalog.location(after.id)?.relativePath, path.joined(separator: "/"))
        XCTAssertNotEqual(before.detail, after.detail)
        var usage = SearchUsage()
        usage.recordOpen(before, query: "nt")
        XCTAssertEqual(usage.openCount(for: after), 1)
        XCTAssertEqual(usage.preferredID(for: "nt"), after.id)
    }

    func testRejectPathsOutsideTheGrant() {
        let root = UUID()
        let prefix = "file:\(root.uuidString):"
        XCTAssertEqual(FolderCatalog.location(prefix)?.grant, root)
        for path in ["/tmp/file.txt", "../file", "./a", "a/../b", "a//b", "a/", "a\0b"] {
            XCTAssertNil(FolderCatalog.location(prefix + path))
        }
        XCTAssertNil(FolderCatalog.location("file:invalid:relative"))
        XCTAssertNil(FolderCatalog.location("drive:\(root.uuidString):file"))
    }

    func testCacheKeepsOnlyOfflineGrantsWithoutResurrectingDeletedFiles() {
        let active = UUID(), offline = UUID(), revoked = UUID()
        func row(_ id: UUID, _ path: String) -> SearchItem {
            FolderCatalog.Entry(path: path, pathComponents: [path], isFolder: false)
                .item(grant: id, rootName: "Root")
        }
        let old = row(active, "Removed.txt")
        let fresh = row(active, "Replacement.txt")
        let other = row(offline, "Offline.txt")
        let cached = [old, other, other, row(revoked, "Revoked.txt")]
        XCTAssertEqual(FolderCatalog.merging([fresh], cached: cached, unavailablePaths: [offline: .entireGrant]), [fresh, other])
        XCTAssertEqual(FolderCatalog.merging([], cached: cached, unavailablePaths: [:]), [])
        XCTAssertEqual(FolderCatalog.merging([other], cached: cached, unavailablePaths: [offline: .entireGrant]), [other])
    }

    func testPartialScanRetainsOnlyUnavailableSubtreesAndIndividualFiles() throws {
        let grant = UUID()
        func row(_ path: String) -> SearchItem {
            FolderCatalog.Entry(path: path, pathComponents: path.components(separatedBy: "/"), isFolder: false)
                .item(grant: grant, rootName: "Root")
        }
        var unavailable = FolderCatalog.UnavailablePaths()
        unavailable.record("Offline", subtree: true)
        unavailable.record("Waiting", subtree: false)
        let fresh = row("Updated.txt")
        let offline = row("Offline/Projects/Proposal.pdf")
        let exact = row("Waiting")
        let cached = [row("Deleted.txt"), offline, offline, row("Offline-old/File.pdf"), row("Waiting/Removed.txt"),
                      row("Offline/../Escape.txt"), exact]
        XCTAssertEqual(FolderCatalog.merging([fresh], cached: cached, unavailablePaths: [grant: unavailable]),
                       [fresh, offline, exact])
        unavailable.excludeObservedParents(of: "Offline/Projects/Denied")
        XCTAssertFalse(unavailable.contains("Offline/Projects/Proposal.pdf"))
        XCTAssertTrue(unavailable.contains("Waiting"))

        let root = try temporaryFolder()
        XCTAssertEqual(FolderCatalog.relativePath(at: root.appendingPathComponent("a/b"), in: root), "a/b")
        XCTAssertNil(FolderCatalog.relativePath(at: root.deletingLastPathComponent(), in: root))
    }

    func testOutageClassificationExcludesMissingOrRevokedFiles() {
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        let cause = [NSUnderlyingErrorKey: offline]
        XCTAssertTrue(FolderCatalog.isTransient(offline))
        XCTAssertTrue(FolderCatalog.isTransient(NSError(domain: NSCocoaErrorDomain,
                                                       code: CocoaError.Code.fileReadUnknown.rawValue, userInfo: cause)))
        XCTAssertFalse(FolderCatalog.isTransient(CocoaError(.fileReadNoSuchFile)))
        XCTAssertFalse(FolderCatalog.isTransient(NSError(domain: NSCocoaErrorDomain,
                                                        code: CocoaError.Code.fileReadNoPermission.rawValue, userInfo: cause)))
        XCTAssertFalse(FolderCatalog.isTransient(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
        XCTAssertTrue(FolderCatalog.isTransient(NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))))
        #if canImport(FileProvider)
        func provider(_ code: NSFileProviderError.Code) -> NSError {
            NSError(domain: NSFileProviderErrorDomain, code: code.rawValue, userInfo: cause)
        }
        XCTAssertTrue(FolderCatalog.isTransient(provider(.serverUnreachable)))
        XCTAssertTrue(FolderCatalog.isTransient(provider(.cannotSynchronize)))
        XCTAssertFalse(FolderCatalog.isTransient(provider(.notAuthenticated)))
        XCTAssertFalse(FolderCatalog.isTransient(provider(.noSuchItem)))
        if #available(iOS 17.1, macOS 14.1, *) {
            XCTAssertTrue(FolderCatalog.isTransient(provider(.providerDomainTemporarilyUnavailable)))
        }
        #endif
    }

    func testScanLimitIsReportedOnlyWhenEntriesRemain() throws {
        let root = try temporaryFolder()
        for number in 1...3 { try Data().write(to: root.appendingPathComponent("File \(number).txt")) }
        let truncated = try FolderCatalog.enumerate(in: root, limit: 2)
        XCTAssertEqual(truncated.entries.count, 2)
        XCTAssertTrue(truncated.truncated)
        XCTAssertFalse(try FolderCatalog.enumerate(in: root, limit: 3).truncated)
    }

    func testCancelledScanNeverPublishesAnEmptyCatalog() async throws {
        let root = try temporaryFolder()
        let work = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return try FolderCatalog.enumerate(in: root)
        }
        do {
            _ = try await work.value
            XCTFail("The cancelled scan returned results.")
        } catch is CancellationError {}
    }
}
