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

    #if os(macOS)
    private func directory(_ path: String, in parent: URL) throws -> URL {
        let url = parent.appendingPathComponent(path, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testSharedModeNeverExpandsBroadDiscoveryGrants() {
        let home = URL(fileURLWithPath: "/Users/Example", isDirectory: true)
        for path in ["/", "/Users", "/Users/Other", home.path, home.path + "/Library",
                     home.path + "/Library/CloudStorage"] {
            XCTAssertFalse(FolderCatalog.supportsSharedScan(in: URL(fileURLWithPath: path), home: home), path)
        }
        XCTAssertTrue(FolderCatalog.supportsSharedScan(in: home.appendingPathComponent("Documents"), home: home))
        XCTAssertTrue(FolderCatalog.supportsSharedScan(in: home.appendingPathComponent("Library/CloudStorage/Drive"), home: home))
    }

    func testMacBroadGrantsIndexBothDrivesThroughHiddenLibraryOnlyOnce() throws {
        let disk = try temporaryFolder().resolvingSymlinksInPath().standardizedFileURL
        let home = try directory("Users/Example", in: disk)
        var library = try directory("Library", in: home)
        var hidden = URLResourceValues()
        hidden.isHidden = true
        try library.setResourceValues(hidden)
        let storage = try directory("CloudStorage", in: library)
        let work = try directory("GoogleDrive-work@example.org", in: storage)
        let personal = try directory("Google Drive-personal@example.org", in: storage)
        let filename = "Café: 50% #maybee.gdoc"
        for account in [work, personal] {
            let nested = try directory("My Drive/Plans & Notes", in: account)
            try Data().write(to: nested.appendingPathComponent(filename))
        }
        let other = try directory("OtherProvider", in: storage)
        try Data().write(to: other.appendingPathComponent("Unrelated.txt"))
        _ = try directory("Users/SomeoneElse/Library/CloudStorage/GoogleDrive-other", in: disk)
        try FileManager.default.createSymbolicLink(at: storage.appendingPathComponent("GoogleDrive-symlink"),
                                                   withDestinationURL: other)
        try Data().write(to: storage.appendingPathComponent("GoogleDrive-file"))

        let targets: Set<String> = [work.path, personal.path]
        let explicit = try FolderCatalog.macTargets(in: storage, home: home)
        XCTAssertEqual(Set(explicit.map { $0.standardizedFileURL.path }), targets.union([other.path]))
        var visited: [String] = []
        let scan = try FolderCatalog.macScan(in: disk, home: home, excluding: []) { url, limit in
            visited.append(url.standardizedFileURL.path)
            XCTAssertEqual(limit, FolderCatalog.macScanLimit)
            return try FolderCatalog.enumerate(in: url, limit: limit)
        }
        XCTAssertEqual(Set(visited), targets)
        XCTAssertEqual(visited.count, 2)
        XCTAssertEqual(scan.coveredRoots, targets)
        XCTAssertFalse(scan.partial)
        XCTAssertFalse(scan.truncated)
        XCTAssertEqual(scan.entries.filter { $0.desktopDrive }.count, 8) // Account, My Drive, Plans & Notes and file x2.
        let grant = UUID()
        let rows = scan.entries.filter { !$0.isFolder }.map { $0.item(grant: grant, rootName: "/") }
        XCTAssertEqual(rows.count, 2)
        let suffix = "My Drive/Plans & Notes/" + filename
        let ids = [work, personal].map {
            "file:\(grant.uuidString):Users/Example/Library/CloudStorage/\($0.lastPathComponent)/\(suffix)"
        }
        XCTAssertEqual(Set(rows.map(\.id)), Set(ids))
        let index = SearchIndex(items: rows)
        for scope in [nil, SearchSource.drive, .files] {
            XCTAssertEqual(index.search("cafe", source: scope).count, 2)
        }
        XCTAssertEqual(index.search("bodyOnly", fullText: false).count, 0)
        for row in rows {
            let location = try XCTUnwrap(FolderCatalog.location(row.id))
            XCTAssertEqual(location.grant, grant)
            XCTAssertTrue(FileManager.default.fileExists(atPath: disk.appendingPathComponent(location.relativePath).path))
        }

        for root in [home, work, personal, work.appendingPathComponent("My Drive")] {
            let overlap = try FolderCatalog.macScan(in: root, home: home, excluding: scan.coveredRoots) { _, _ in
                XCTFail("A completed provider scan was repeated")
                return FolderCatalog.Scan()
            }
            XCTAssertTrue(overlap.entries.isEmpty)
        }
        // When selected independently, each grant must use its own relative path.
        for (root, path) in [(home, "Library/CloudStorage/\(work.lastPathComponent)/" + suffix), (work, suffix)] {
            let direct = try FolderCatalog.macScan(in: root, home: home, excluding: [personal.path]) { url, limit in
                try FolderCatalog.enumerate(in: url, limit: limit)
            }
            let file = try XCTUnwrap(direct.entries.first { !$0.isFolder })
            XCTAssertEqual(file.pathComponents.joined(separator: "/"), path)
        }
    }

    func testMacProviderDiscoveryRejectsRedirectedStorage() throws {
        let disk = try temporaryFolder().resolvingSymlinksInPath()
        let home = try directory("Users/Example", in: disk)
        let library = try directory("Library", in: home)
        XCTAssertTrue(try FolderCatalog.macTargets(in: home, home: home).isEmpty)
        let outside = try directory("Private", in: disk)
        _ = try directory("GoogleDrive-example", in: outside)
        try FileManager.default.createSymbolicLink(at: library.appendingPathComponent("CloudStorage"),
                                                   withDestinationURL: outside)
        XCTAssertThrowsError(try FolderCatalog.macTargets(in: home, home: home)) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileReadNoPermission)
        }
    }

    func testMacDriveOutageDoesNotHideOtherAccountOrRestoreRevokedFiles() throws {
        let home = try temporaryFolder().resolvingSymlinksInPath()
        let storage = try directory("Library/CloudStorage", in: home)
        let offline = try directory("GoogleDrive-a", in: storage)
        let online = try directory("GoogleDrive-b", in: storage)
        let denied = try directory("GoogleDrive-c", in: storage)
        try Data().write(to: online.appendingPathComponent("Live.xlsx"))
        let scan = try FolderCatalog.macScan(in: home, home: home, excluding: []) { url, limit in
            if url.standardizedFileURL.path == offline.standardizedFileURL.path { throw URLError(.notConnectedToInternet) }
            if url.standardizedFileURL.path == denied.standardizedFileURL.path { throw CocoaError(.fileReadNoPermission) }
            return try FolderCatalog.enumerate(in: url, limit: limit)
        }
        XCTAssertTrue(scan.partial)
        XCTAssertEqual(scan.coveredRoots, [online.path])
        XCTAssertEqual(scan.entries.filter { !$0.isFolder }.map(\.pathComponents),
                       [["Library", "CloudStorage", online.lastPathComponent, "Live.xlsx"]])
        let grant = UUID()
        let cached = [offline, online, denied].map { account in
            FolderCatalog.Entry(path: account.path + "/Old.xlsx",
                                pathComponents: ["Library", "CloudStorage", account.lastPathComponent, "Old.xlsx"],
                                isFolder: false).item(grant: grant, rootName: "Home")
        }
        let rows = scan.entries.map { $0.item(grant: grant, rootName: "Home") }
        let merged = FolderCatalog.merging(rows, cached: cached, unavailablePaths: [grant: scan.unavailable])
        XCTAssertEqual(merged, rows + [cached[0]])
    }

    func testMacIncompleteAccountCanRetryAndCancellationIsNotAnOutage() throws {
        let home = try temporaryFolder().resolvingSymlinksInPath()
        let drive = try directory("Library/CloudStorage/GoogleDrive-example", in: home)
        let first = try FolderCatalog.macScan(in: home, home: home, excluding: []) { _, _ in
            var result = FolderCatalog.Scan()
            result.partial = true
            result.unavailable.record("My Drive/Offline", subtree: true)
            return result
        }
        XCTAssertTrue(first.coveredRoots.isEmpty)
        XCTAssertTrue(first.unavailable.contains("Library/CloudStorage/GoogleDrive-example/My Drive/Offline/File"))
        XCTAssertFalse(first.unavailable.contains("My Drive/Offline/File"))
        XCTAssertThrowsError(try FolderCatalog.macScan(in: drive, home: home, excluding: first.coveredRoots) { _, _ in
            throw CancellationError()
        }) { error in
            XCTAssertTrue(error is CancellationError)
        }
    }
    #endif
}
