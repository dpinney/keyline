import Foundation
import XCTest
@testable import KeylineCore

final class DeviceRefreshQueueTests: XCTestCase {
    func testAutomaticChecksCoalesceAndForcedRefreshWinsInEitherOrder() {
        var pending = DeviceRefreshQueue()
        pending.enqueue(immediate: false, force: false)
        XCTAssertNil(pending.take())
        for force in [[true, false, false], [false, true, false], [false, false, true]] {
            for manual in force { pending.enqueue(immediate: true, force: manual) }
            XCTAssertEqual(pending.take(), .forced)
            XCTAssertNil(pending.take())
        }
        pending.enqueue(immediate: true, force: false)
        pending.enqueue(immediate: true, force: false)
        XCTAssertEqual(pending.take(), .immediate)
        XCTAssertNil(pending.take())
    }
}

#if os(macOS) || os(iOS)
final class DeviceExchangeTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var shared: URL { root.appendingPathComponent("Shared", isDirectory: true) }
    private let defaults = DeviceSyncOptions()

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        super.tearDown()
    }

    private func pair() throws -> (mac: DeviceExchange, phone: DeviceExchange, storage: SyncFolder) {
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let key = try SyncFolder.makeKey()
        let mac = try SyncFolder.ephemeral(url: shared, key: key, cacheDirectory: root.appendingPathComponent("Mac"))
        let phone = try SyncFolder.ephemeral(url: shared, key: key, cacheDirectory: root.appendingPathComponent("Phone"),
                                             createIfMissing: false)
        return (DeviceExchange(folder: mac, mac: true), DeviceExchange(folder: phone, mac: false), phone)
    }

    private let page = SearchItem(id: "drive:account:doc", title: "Shared project", detail: "",
                                  url: nil, source: .drive, icon: "doc")

    func testContinuityRequiresLocalDataAndNeverRunsRemoteCommands() async throws {
        let (mac, phone, _) = try pair()
        _ = await mac.refresh(options: defaults, usage: SearchUsage())
        try await mac.sendHandoff(page, options: defaults)
        let remote = await phone.refresh(options: defaults, usage: SearchUsage())
        let offer = try XCTUnwrap(remote.handoff)
        XCTAssertNil(offer.resolve(in: SearchIndex(items: []), options: defaults))
        let index = SearchIndex(items: [page])
        XCTAssertEqual(offer.resolve(in: index, options: defaults), page)
        XCTAssertFalse(offer.isCurrent(at: offer.created.addingTimeInterval(86_400)))
        for source: SearchSource in [.apps, .shortcuts, .safari, .bookmark, .sample] {
            let row = SearchItem(id: source.rawValue + ":old", title: "Unshared", detail: "",
                                 url: URL(string: "https://example.org"), source: source, icon: "doc")
            XCTAssertNil(DeviceHandoff(row, options: defaults))
        }
        try await phone.sendHandoff(page, options: defaults)
        let reverse = await mac.refresh(options: defaults, usage: SearchUsage())
        XCTAssertEqual(reverse.handoff?.resolve(in: index, options: defaults), page)
    }

    func testFileOfferRequiresUniqueMatchingLocalBreadcrumbAndOmitsPaths() throws {
        func file(_ path: String, root: String = "Shared") -> SearchItem {
            FolderCatalog.Entry(path: path, pathComponents: ["Meeting", "confidential.txt"], isFolder: false)
                .item(grant: UUID(), rootName: root)
        }
        let source = file("/Phone/")
        let local = file("/Mac/")
        let other = file("/Mac/Other/", root: "Other")
        let offer = try XCTUnwrap(DeviceHandoff(source, options: defaults))
        let data = try JSONEncoder().encode(offer)
        for word in ["confidential", "Phone", "Meeting", "Shared", "file:"] {
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(word))
        }
        let index = SearchIndex(items: [local, other])
        XCTAssertEqual(offer.resolve(in: index, options: defaults), local)
        XCTAssertNil(offer.resolve(in: SearchIndex(items: [other]), options: defaults))
        XCTAssertNil(offer.resolve(in: SearchIndex(items: [local, file("/Mac/Another/")]), options: defaults))
    }

    func testManualSyncRepairsDamagedIndexAndBadLearningDoesNotHideHandoff() async throws {
        let (mac, phone, folder) = try pair()
        let usage = SearchUsage()
        _ = await mac.refresh(options: defaults, usage: usage)
        let initial = await phone.refresh(options: defaults, usage: usage)
        XCTAssertNotNil(initial.received)
        try await mac.sendHandoff(page, options: defaults)
        try folder.write(Data("invalid learning".utf8), named: "learning-mac")
        let damaged = await phone.refresh(options: defaults, usage: usage)
        XCTAssertNotNil(damaged.notice)
        XCTAssertTrue(damaged.checkedHandoff)
        XCTAssertEqual(damaged.handoff?.source, .drive)
        try folder.write(Data("invalid catalog".utf8), named: "index")
        let invalid = await phone.refresh(options: defaults, usage: usage, force: true)
        XCTAssertNotNil(invalid.notice)
        XCTAssertFalse(invalid.checkedHandoff)
        _ = await mac.refresh(options: defaults, usage: usage, force: true)
        let repaired = await phone.refresh(options: defaults, usage: usage, force: true)
        XCTAssertNil(repaired.notice)
        XCTAssertEqual(repaired.handoff, damaged.handoff)
    }

    func testFavoriteOnlyChangeRefreshesPairedLearning() async throws {
        let (mac, phone, _) = try pair()
        var learning = SearchUsage()
        _ = await mac.refresh(options: defaults, usage: learning)
        learning.setFavorite(true, for: page)
        try await mac.sendLearning(learning, options: defaults)
        let received = await phone.refresh(options: defaults, usage: SearchUsage())
        XCTAssertTrue(received.learning?.isFavorite(page.id) == true)
        learning.setFavorite(false, for: page)
        try await mac.sendLearning(learning, options: defaults)
        let removal = await phone.refresh(options: defaults, usage: SearchUsage())
        XCTAssertTrue(removal.learning?.isFavorite(page.id) == false)
    }

    func testOldPeersCannotInjectBookmarksHistoryOrShortcuts() async throws {
        let (mac, phone, storage) = try pair()
        _ = await mac.refresh(options: defaults, usage: SearchUsage())
        let raw = try XCTUnwrap(storage.read("index"))
        var old = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        var settings = try XCTUnwrap(old["options"] as? [String: Bool])
        for key in ["bookmarks", "history", "shortcuts"] {
            XCTAssertEqual(settings[key], false)
            XCTAssertEqual(old[key] as? [String], [])
            old[key] = [["name": "Private legacy row", "address": "shortcuts://run-shortcut?name=Test"]]
            settings[key] = true
        }
        old["options"] = settings
        try storage.write(JSONSerialization.data(withJSONObject: old), named: "index")
        let first = await phone.refresh(options: defaults, usage: SearchUsage())
        XCTAssertNil(first.notice)
        XCTAssertTrue(first.received?.options.learning == true)
        let cache = try XCTUnwrap(storage.readCache("index"))
        XCTAssertFalse(String(decoding: cache, as: UTF8.self).contains("Private legacy row"))
        XCTAssertFalse(String(decoding: cache, as: UTF8.self).contains("run-shortcut"))
        let unchanged = await phone.refresh(options: defaults, usage: SearchUsage())
        XCTAssertNil(unchanged.received)
        let restored = try await DeviceExchange(folder: storage, mac: false).cachedIndex()
        XCTAssertEqual(restored?.updated, first.received?.updated)
    }

    func testLearningRoundTripConflictResetAndOptOut() async throws {
        let (mac, phone, _) = try pair()
        let mail = SearchItem(id: "fastmail:hash:M1", title: "Trip", detail: "", url: nil, source: .mail, icon: "envelope")
        var desktop = SearchUsage()
        var mobile = SearchUsage()
        desktop.recordOpen(page, query: "go")
        _ = await mac.refresh(options: defaults, usage: desktop)
        let first = await phone.refresh(options: defaults, usage: mobile)
        mobile.mergePaired(try XCTUnwrap(first.learning)) { _ in true }
        XCTAssertEqual(mobile.preferredID(for: "go"), page.id)
        mobile.recordOpen(page, query: "go")
        mobile.setPreferred(mail, for: "go")
        _ = await phone.refresh(options: defaults, usage: mobile)
        let response = await mac.refresh(options: defaults, usage: desktop)
        let previous = try XCTUnwrap(response.learning)
        for _ in 0..<2 { desktop.mergePaired(previous) { _ in true } }
        XCTAssertEqual(desktop.openCount(for: page), 2)
        XCTAssertEqual(desktop.learnedID(for: "go", source: .mail, fullText: false), mail.id)
        desktop.forgetPreference(for: "go", source: nil, fullText: false)
        _ = await mac.refresh(options: defaults, usage: desktop)
        let reset = await phone.refresh(options: defaults, usage: mobile)
        mobile.mergePaired(try XCTUnwrap(reset.learning)) { _ in true }
        mobile.mergePaired(previous) { _ in true }
        XCTAssertNil(mobile.preferredID(for: "go"))
        XCTAssertEqual(mobile.openCount(for: page), 2)

        var paused = defaults
        paused.learning = false
        let stopped = await mac.refresh(options: paused, usage: desktop)
        let observed = await phone.refresh(options: defaults, usage: mobile)
        XCTAssertNil(stopped.learning)
        XCTAssertNil(observed.learning)
        XCTAssertEqual(observed.received?.options.learning, false)
    }

    func testPrivateResultsQueriesAndFilePathsStayLocal() throws {
        let item = SearchItem(id: "drive:account:doc", title: "Report", detail: "", url: nil, source: .drive, icon: "doc")
        var local = SearchUsage()
        for prefix in ["file:", "spotlight:", "pin:", "contact:", "mail:local:", "app:", "calendar:", "shortcut:", "safari:", "bookmark:"] {
            let row = SearchItem(id: prefix + "private", title: "Private", detail: "",
                                 url: URL(fileURLWithPath: "/private/document"), source: .files, icon: "doc")
            local.recordOpen(row, query: "localonly")
        }
        local.recordOpen(item, query: "bodyquery", fullText: true)
        let share = local.pairedLearning { _ in true }
        let json = String(decoding: try JSONEncoder().encode(share), as: UTF8.self)
        for word in ["private", "localonly", "bodyquery"] { XCTAssertFalse(json.contains(word)) }
        XCTAssertEqual(share.openCount(for: item), 1)
        var remote = SearchUsage()
        remote.setPreferred(item, for: "localonly")
        local.mergePaired(remote) { _ in true }
        XCTAssertEqual(local.preferredID(for: "localonly"), "file:private")
    }

    func testInvalidEnvelopeCannotReplaceLastGoodPhoneCache() async throws {
        let (mac, phone, storage) = try pair()
        _ = await mac.refresh(options: defaults, usage: SearchUsage())
        let good = await phone.refresh(options: defaults, usage: SearchUsage())
        let previous = try XCTUnwrap(good.received?.updated)
        try storage.write(Data(#"{"version":2}"#.utf8), named: "index")
        let rejected = await phone.refresh(options: defaults, usage: SearchUsage(), force: true)
        XCTAssertNotNil(rejected.notice)
        XCTAssertNil(rejected.received)
        let cached = try await DeviceExchange(folder: storage, mac: false).cachedIndex()
        XCTAssertEqual(cached?.updated, previous)
    }
}
#endif
