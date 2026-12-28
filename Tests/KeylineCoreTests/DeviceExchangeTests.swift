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

    private func sample() throws -> DeviceOffer {
        let bookmarks = try SafariBookmarkSource.items([
            .init(title: "Field Notes", url: "https://field.example/?a=1&b=2", folders: ["Projects"])
        ])
        let history = SafariHistorySource().searchItems(from: [
            .init(url: try XCTUnwrap(URL(string: "https://history.example/")), title: "Weather", lastVisitMicroseconds: 1)
        ])
        return DeviceOffer(revision: 1, bookmarks: bookmarks, history: history,
                           shortcuts: [.init(id: UUID(), name: "Plan & Save")])
    }

    func testContinuityRequiresLocalDataAndNeverRunsRemoteCommands() async throws {
        let (mac, phone, _) = try pair()
        let catalog = try sample()
        let page = catalog.bookmarks[0]
        let usage = SearchUsage()
        _ = await mac.refresh(offer: catalog, options: defaults, usage: usage)
        try await mac.sendHandoff(page, options: defaults)
        let remote = await phone.refresh(offer: nil, options: defaults, usage: usage)
        let offer = try XCTUnwrap(remote.handoff)
        let index = try XCTUnwrap(remote.received?.index)
        XCTAssertEqual(offer.resolve(in: index, options: defaults)?.id, page.id)
        XCTAssertNil(offer.resolve(in: SearchIndex(items: []), options: defaults))
        XCTAssertNil(offer.resolve(in: index, options: defaults, now: .now.addingTimeInterval(86401)))
        var disabled = defaults
        disabled.bookmarks = false
        XCTAssertNil(offer.resolve(in: index, options: disabled))
        XCTAssertNil(DeviceHandoff(page, options: disabled))
        XCTAssertNil(DeviceHandoff(catalog.history[0], options: defaults))
        XCTAssertNil(DeviceHandoff(ApplicationSource.sharedApps[0], options: defaults))
        try await phone.sendHandoff(page, options: defaults)
        let reverse = await mac.refresh(offer: catalog, options: defaults, usage: usage)
        XCTAssertNotEqual(offer.id, reverse.handoff?.id)
        XCTAssertEqual(reverse.handoff?.resolve(in: index, options: defaults)?.id, page.id)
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
        let catalog = try sample()
        let usage = SearchUsage()
        _ = await mac.refresh(offer: catalog, options: defaults, usage: usage)
        let initial = await phone.refresh(offer: nil, options: defaults, usage: usage)
        XCTAssertNotNil(initial.received)
        try await mac.sendHandoff(try XCTUnwrap(catalog.bookmarks.first), options: defaults)
        try folder.write(Data("invalid learning".utf8), named: "learning-mac")
        let damaged = await phone.refresh(offer: nil, options: defaults, usage: usage)
        XCTAssertNotNil(damaged.notice)
        XCTAssertTrue(damaged.checkedHandoff)
        XCTAssertEqual(damaged.handoff?.source, .bookmark)
        try folder.write(Data("invalid catalog".utf8), named: "index")
        let invalid = await phone.refresh(offer: nil, options: defaults, usage: usage, force: true)
        XCTAssertNotNil(invalid.notice)
        XCTAssertFalse(invalid.checkedHandoff)
        _ = await mac.refresh(offer: catalog, options: defaults, usage: usage, force: true)
        let repaired = await phone.refresh(offer: nil, options: defaults, usage: usage, force: true)
        XCTAssertNil(repaired.notice)
        XCTAssertEqual(repaired.handoff, damaged.handoff)
    }

    func testFavoriteOnlyChangeRefreshesPairedLearning() async throws {
        let (mac, phone, _) = try pair()
        let catalog = try sample()
        let page = catalog.bookmarks[0]
        var learning = SearchUsage()
        _ = await mac.refresh(offer: catalog, options: defaults, usage: learning)
        learning.setFavorite(true, for: page)
        try await mac.sendLearning(learning, options: defaults)
        let received = await phone.refresh(offer: nil, options: defaults, usage: SearchUsage())
        XCTAssertTrue(received.learning?.isFavorite(page.id) == true)
        learning.setFavorite(false, for: page)
        try await mac.sendLearning(learning, options: defaults)
        let removal = await phone.refresh(offer: nil, options: defaults, usage: SearchUsage())
        XCTAssertTrue(removal.learning?.isFavorite(page.id) == false)
    }

    func testPhoneSearchNoOpRefreshAndMacSourceSwitches() async throws {
        let (mac, phone, storage) = try pair()
        let offer = try sample()
        var usage = SearchUsage()
        usage.recordOpen(offer.history[0], query: "wx")
        let publish = await mac.refresh(offer: offer, options: defaults, usage: usage)
        XCTAssertNil(publish.notice)
        let first = await phone.refresh(offer: nil, options: defaults, usage: SearchUsage())
        XCTAssertNil(first.notice)
        let received = try XCTUnwrap(first.received)
        XCTAssertEqual(received.index?.search("fn", source: .bookmark), offer.bookmarks)
        XCTAssertEqual(received.index?.search("projects", fullText: true), offer.bookmarks)
        XCTAssertEqual(received.historyCount, 0)
        XCTAssertNil(first.learning?.preferredID(for: "wx"))
        let shortcut = try XCTUnwrap(received.shortcutItems(excluding: []).first)
        XCTAssertEqual(shortcut.shortcutName, offer.shortcuts[0].name)
        XCTAssertTrue(received.shortcutItems(excluding: [shortcut]).isEmpty)

        _ = await mac.refresh(offer: offer, options: defaults, usage: usage)
        let unchanged = await phone.refresh(offer: nil, options: defaults, usage: SearchUsage())
        XCTAssertNil(unchanged.notice)
        XCTAssertNil(unchanged.received)

        var options = defaults
        options.history = true
        options.bookmarks = false
        options.shortcuts = false
        _ = await mac.refresh(offer: offer, options: options, usage: usage)
        let changed = await phone.refresh(offer: nil, options: defaults, usage: SearchUsage())
        XCTAssertEqual(changed.received?.bookmarkCount, 0)
        XCTAssertEqual(changed.received?.shortcuts.count, 0)
        XCTAssertEqual(changed.learning?.preferredID(for: "wx"), offer.history[0].id)
        try FileManager.default.removeItem(at: shared)
        let offline = try await DeviceExchange(folder: storage, mac: false).cachedIndex()
        XCTAssertEqual(offline?.index?.search("weather", source: .safari), offer.history)
        XCTAssertEqual(offline?.bookmarkCount, 0)
    }

    func testPastedShortcutKeepsLocalIDWhenPaired() throws {
        let catalog = try DeviceCatalog(sample(), options: defaults).validatedIndex()
        let remote = try XCTUnwrap(catalog.shortcutItems(excluding: []).first)
        var pasted = ShortcutCatalog()
        try pasted.add([remote.title])
        let local = try XCTUnwrap(pasted.items(alongside: []).first)
        XCTAssertNotEqual(local.id, remote.id)
        let aliases = catalog.shortcutAliases(local: pasted.saved)
        var phone = SearchUsage()
        phone.recordOpen(local, query: "home")
        let exported = phone.translatingShortcuts(aliases)
        XCTAssertEqual(exported.preferredID(for: "home"), remote.id)
        XCTAssertEqual(exported.openCount(for: remote), 1)
        XCTAssertEqual(phone.preferredID(for: "home"), local.id)
        phone.forgetPreference(for: "home", source: nil, fullText: false)
        var mac = exported
        mac.mergePaired(phone.translatingShortcuts(aliases)) { _ in true }
        XCTAssertNil(mac.preferredID(for: "home"))
    }

    func testLearningRoundTripConflictResetAndOptOut() async throws {
        let (mac, phone, _) = try pair()
        let offer = try sample()
        let page = try XCTUnwrap(offer.bookmarks.first)
        let mail = SearchItem(id: "fastmail:hash:M1", title: "Trip", detail: "", url: nil, source: .mail, icon: "envelope")
        var desktop = SearchUsage()
        var mobile = SearchUsage()
        desktop.recordOpen(page, query: "go")
        _ = await mac.refresh(offer: offer, options: defaults, usage: desktop)
        let first = await phone.refresh(offer: nil, options: defaults, usage: mobile)
        mobile.mergePaired(try XCTUnwrap(first.learning)) { _ in true }
        XCTAssertEqual(mobile.preferredID(for: "go"), page.id)
        mobile.recordOpen(page, query: "go")
        mobile.setPreferred(mail, for: "go")
        _ = await phone.refresh(offer: nil, options: defaults, usage: mobile)
        let response = await mac.refresh(offer: offer, options: defaults, usage: desktop)
        let previous = try XCTUnwrap(response.learning)
        for _ in 0..<2 { desktop.mergePaired(previous) { _ in true } }
        XCTAssertEqual(desktop.openCount(for: page), 2)
        XCTAssertEqual(desktop.learnedID(for: "go", source: .mail, fullText: false), mail.id)
        desktop.forgetPreference(for: "go", source: nil, fullText: false)
        _ = await mac.refresh(offer: offer, options: defaults, usage: desktop)
        let reset = await phone.refresh(offer: nil, options: defaults, usage: mobile)
        mobile.mergePaired(try XCTUnwrap(reset.learning)) { _ in true }
        mobile.mergePaired(previous) { _ in true }
        XCTAssertNil(mobile.preferredID(for: "go"))
        XCTAssertEqual(mobile.openCount(for: page), 2)

        var paused = defaults
        paused.learning = false
        let stopped = await mac.refresh(offer: offer, options: paused, usage: desktop)
        let observed = await phone.refresh(offer: nil, options: defaults, usage: mobile)
        XCTAssertNil(stopped.learning)
        XCTAssertNil(observed.learning)
        XCTAssertEqual(observed.received?.bookmarkCount, 1)
    }

    func testPrivateResultsQueriesAndFilePathsStayLocal() throws {
        let item = SearchItem(id: "drive:account:doc", title: "Report", detail: "", url: nil, source: .drive, icon: "doc")
        var local = SearchUsage()
        for prefix in ["file:", "spotlight:", "pin:", "contact:", "mail:local:", "app:link:", "calendar:"] {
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

    func testUntrustedLinkCannotReplaceLastGoodPhoneCache() async throws {
        let (mac, phone, storage) = try pair()
        var offer = try sample()
        _ = await mac.refresh(offer: offer, options: defaults, usage: SearchUsage())
        let good = await phone.refresh(offer: nil, options: defaults, usage: SearchUsage())
        let previous = try XCTUnwrap(good.received?.updated)
        for link in ["shortcuts://run-shortcut?name=Test", "https://user:pass@example.org/", "file:///tmp/test"] {
            let item = SearchItem(id: "bookmark:" + SafariExport.stableID(for: link), title: "Test", detail: "",
                                  url: try XCTUnwrap(URL(string: link)), source: .bookmark, icon: "bookmark")
            offer.bookmarks = [item]
            let invalid = DeviceCatalog(offer, options: defaults)
            try storage.write(JSONEncoder().encode(invalid), named: "index")
            let rejected = await phone.refresh(offer: nil, options: defaults, usage: SearchUsage())
            XCTAssertNotNil(rejected.notice)
            XCTAssertNil(rejected.received)
        }
        let cached = try await DeviceExchange(folder: storage, mac: false).cachedIndex()
        XCTAssertEqual(cached?.updated, previous)
    }
}
#endif
