#if targetEnvironment(simulator) && os(iOS)
import Foundation
import os

// The same two timing boundaries are used in optimized and Debug simulator
// builds. Only durations are logged. No measurement code ships on a device.
@MainActor
enum SimulatorFocus {
    private static var start: TimeInterval?
    private static var attempt: TimeInterval?
    private(set) static var launchMilliseconds: Double?

    static func appStarted() { start = ProcessInfo.processInfo.systemUptime }

    static func willFocus() {
        if start != nil, attempt == nil { attempt = ProcessInfo.processInfo.systemUptime }
    }

    static func didFocus() {
        let now = ProcessInfo.processInfo.systemUptime
        if let start, let attempt {
            let elapsed = (now - start) * 1000
            launchMilliseconds = elapsed
            self.start = nil
            let log = Logger(subsystem: "org.pinney.keyline", category: "SearchFocus")
            let message = String(format: "First focus %.1f ms, field ready %.1f ms, responder %.1f ms",
                                 elapsed, (attempt - start) * 1000, (now - attempt) * 1000)
            log.notice("\(message, privacy: .public)")
        }
        #if DEBUG
        SimulatorSmoke.focused(at: now)
        #endif
    }
}
#endif

#if DEBUG && targetEnvironment(simulator) && os(iOS)
import AppIntents
import Contacts
import EventKit
import QuickLook
import UIKit

/// Invoked only on a disposable CI simulator. It exercises the real model,
/// bookmark storage, coordinated reads and UIKit's Quick Look file support.
@MainActor
enum SimulatorSmoke {
    private static var focusStart: TimeInterval?
    private static var readyMilliseconds: Double?

    static func focused(at now: TimeInterval) {
        guard let focusStart else { return }
        readyMilliseconds = (now - focusStart) * 1000
        self.focusStart = nil
    }

    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // The smoke script creates and later deletes this named simulator. Never
    // add fixtures to a developer's regular simulator or a signed phone build.
    static func preparePlanning(_ model: LauncherModel) async {
        let environment = ProcessInfo.processInfo.environment
        guard environment["SIMULATOR_DEVICE_NAME"]?.hasPrefix("Keyline-large-Debug-") == true,
              CNContactStore.authorizationStatus(for: .contacts) == .authorized,
              EKEventStore.authorizationStatus(for: .event) == .fullAccess,
              EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
            model.smokeStatus = "Disposable simulator grants missing"
            return
        }
        do {
            let contact = CNMutableContact()
            contact.givenName = "Alpine Wren"
            contact.emailAddresses = [
                CNLabeledValue(label: CNLabelWork, value: "work@example.invalid" as NSString),
                CNLabeledValue(label: CNLabelHome, value: "home@example.invalid" as NSString)
            ]
            let request = CNSaveRequest()
            request.add(contact, toContainerWithIdentifier: nil)
            try CNContactStore().execute(request)
            await model.reloadContacts()
            let username = "fixture@example.invalid"
            let header = IMAPHeader(Data("Subject: Review solar proofs\r\nMessage-ID: <solar@example.invalid>\r\n\r\n".utf8))
            let mail = header.searchItem(accountID: MailSource.accountID(for: username), uidValidity: 7, uid: 2)
            await model.applyMail(MailSnapshot(username: username, items: [mail], updatedAt: Date(),
                                               credentialsPersisted: false))
            model.launchSearch("alpine wren")
            try await waitUntil { model.selected?.source == .contacts }
            model.smokeStatus = "Planning"
        } catch {
            model.smokeStatus = error.localizedDescription
        }
    }

    static func run(_ model: LauncherModel) async {
        do {
            try await waitUntil { SimulatorFocus.launchMilliseconds != nil }
            // Exercise the iPhone action and both scopes without opening any shortcut.
            let importer = AddKeylineShortcutNames()
            importer.names = ["Quasar Planner ☀️", "Quasar Planner ☀️"]
            _ = try await importer.perform()
            await model.reloadShortcutNames()
            model.source = .shortcuts
            model.query = "qp"
            try await waitUntil { model.selected?.title == "Quasar Planner ☀️" }
            guard let shortcut = model.selected, shortcut.url?.host == "run-shortcut",
                  model.results.count == 1,
                  let added = model.shortcutCatalog.saved.first(where: { $0.name == shortcut.title }) else {
                throw Failure(message: "Shortcut import")
            }
            model.source = nil
            model.query = "quasar"
            guard model.results.contains(shortcut) else { throw Failure(message: "Shortcut in All") }
            await model.forgetShortcut(added.id)
            model.reset()

            try await verifySafariBookmarks(model)
            try await verifyDevicePairing(model)
            try await verifyMailRemoval(model)

            let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Project files", isDirectory: true)
            let nested = root.appendingPathComponent("Planning", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            let url = nested.appendingPathComponent("Aster Report.txt")
            let bytes = Data("quartzindigo".utf8)
            try bytes.write(to: url)
            await model.addFolder(root)
            if let error = model.actionError ?? model.folderWarning { throw Failure(message: error) }
            model.source = .files
            let listTime = try await model.measureEdits(["a", "as", "ast", "aste", "aster", "a", "ar"])
            model.query = "quartzindigo"
            guard model.results.isEmpty else { throw Failure(message: "Title mode searched a body") }
            model.toggleFullText()
            try await waitUntil { !model.fullTextSearching }
            guard let body = model.selected, body.title == "Aster Report.txt" else {
                throw Failure(message: "Local full text")
            }
            try Data("changed text".utf8).write(to: url)
            await model.refreshFiles()
            try await waitUntil { !model.fullTextSearching }
            guard model.results.isEmpty else { throw Failure(message: "Refresh kept a stale body match") }
            try bytes.write(to: url)
            let titled = nested.appendingPathComponent("Quartzindigo.txt")
            try Data().write(to: titled)
            await model.refreshFiles()
            try await waitUntil { !model.fullTextSearching }
            guard model.results.map(\.title) == [titled.lastPathComponent, body.title] else {
                throw Failure(message: "Expected title and body matches")
            }
            if model.selected == body { model.move(-1) }
            guard model.beginSend() else { throw Failure(message: "Send To on title hit") }
            model.move(1)
            guard !model.navigationLoading, model.selected == body else {
                throw Failure(message: "Pending Send To ignored the new selection")
            }
            guard model.beginSend(), model.cancelSend(), !model.navigationLoading,
                  model.selected == body, model.beginSend() else { throw Failure(message: "Cancel pending Send To") }
            try await waitUntil { !model.navigationLoading }
            guard model.cancelSend(), model.fullTextSearching, model.missingSelection, model.selected == nil,
                  model.results.first?.title == titled.lastPathComponent else {
                throw Failure(message: "Restoring a body hit armed the wrong file")
            }
            try await waitUntil { !model.fullTextSearching }
            guard model.selected == body else { throw Failure(message: "Body hit lost after Send To") }
            model.toggleFullText()
            try FileManager.default.removeItem(at: titled)
            // A slow first coordinated read can consume the bounded text
            // search budget in an arbitrary enumeration order. Check the one
            // known text file first, then exercise discovery of new siblings.
            for name in ["Meeting notes", "Roadmap", "Work orders"] {
                try Data(name.utf8).write(to: nested.appendingPathComponent(name + ".txt"))
            }
            await model.refreshFiles()
            model.query = "roadmap"
            guard model.selected?.title == "Roadmap.txt" else { throw Failure(message: "File refresh") }
            model.query = "ar"
            guard let row = model.selected, row.title == "Aster Report.txt" else {
                throw Failure(message: "Initials did not find nested file")
            }
            let restored = AppleFolderSource()
            let fresh = try await restored.resolve(row.id).preparedForAccess()
            guard QLPreviewController.canPreview(fresh.fileURL as NSURL), try Data(contentsOf: fresh.fileURL) == bytes
            else { throw Failure(message: "Quick Look preparation") }
            let grants = await restored.rootSnapshot()
            let cached = await FolderTitleCache().load(grants: Set(grants.paths.keys))
            guard cached.contains(row) else { throw Failure(message: "Restored title cache") }
            // Type again before the folder provider has even started. The
            // late page must not swallow a newer query or its Return target.
            model.query = "planning"
            guard model.enterFolder() else { throw Failure(message: "Folder lookup did not start") }
            model.query = "ar"
            guard !model.navigationLoading, model.isGlobalSearch, model.selected?.id == row.id else {
                throw Failure(message: "Stale folder load won a race against typing")
            }
            for query in ["a", "ar", "aste", "a", "ar"] { model.query = query }
            guard model.selected?.id == row.id else { throw Failure(message: "Rapid typing changed winner") }
            guard await model.addShortcutNames("1THT") == 1 else { throw Failure(message: "1THT setup") }
            // Use the real action selection path. The callback stops before
            // leaving the test app for an external document handler.
            guard model.beginSend(row) else { throw Failure(message: "File actions") }
            model.editorText = "open"
            try await waitUntil { !model.navigationLoading }
            var opened: SearchItem?
            guard let open = model.selected, open.id == "send:open",
                  model.activateNavigationItem(open, onSubject: { action, item in
                      if action == .open { opened = item }
                  }) else { throw Failure(message: "Open action") }
            try await waitUntil { !model.navigationLoading }
            guard opened == row, model.query == "ar", model.selected == row, model.isGlobalSearch else {
                throw Failure(message: "Open targeted a different result")
            }
            // Check the real Send To menu without running the user's shortcut.
            guard model.beginSend() else { throw Failure(message: "Send To unavailable") }
            model.editorText = "1tht"
            try await waitUntil { !model.navigationLoading }
            guard model.query == "1tht" else { throw Failure(message: "Tab swallowed early typing") }
            guard model.sendTitle == row.title, model.selected?.id == "send:1tht",
                  model.cancelSend(), model.query == "ar", model.selected?.id == row.id else {
                throw Failure(message: "1THT selection or cancellation")
            }
            model.query = "planning"
            guard model.enterFolder() else { throw Failure(message: "Could not browse") }
            try await waitUntil { !model.navigationLoading }
            guard model.beginSend(row), model.goBack(), model.browsing,
                  !model.navigationLoading, model.results.contains(row) else {
                throw Failure(message: "Cancelling Send To also left the folder")
            }
            guard model.results.contains(row), model.goBack(), model.query == "planning" else {
                throw Failure(message: "Folder navigation did not restore the query")
            }
            // Exercise the same App Intent Shortcuts invokes from the Action button.
            // A second press while browsing must start a clean, title-only search.
            model.toggleFullText()
            guard model.enterFolder() else { throw Failure(message: "Browse before App Intent") }
            try await waitUntil { !model.navigationLoading }
            let previousLaunch = model.launchRequest
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                            to: nil, from: nil, for: nil)
            readyMilliseconds = nil
            focusStart = ProcessInfo.processInfo.systemUptime
            _ = try await SearchKeyline().perform()
            try await waitUntil { model.launchRequest > previousLaunch && readyMilliseconds != nil }
            model.smokeTiming = String(format: "app init %.1f ms, warm App Intent %.1f ms",
                                       SimulatorFocus.launchMilliseconds ?? -1, readyMilliseconds ?? -1) + ", " + listTime
            guard model.isGlobalSearch, !model.canGoBack, model.source == nil, model.query.isEmpty,
                  !model.searchesFullText, !model.fullTextSearching else {
                throw Failure(message: "Open Keyline Search left the previous scope active")
            }
            model.source = .files
            try await verifyCopy(model, row: row, documents: root.deletingLastPathComponent(), bytes: bytes)
            await model.addFiles([url, url])
            let pins = PinnedFiles()
            let rows = await pins.items()
            guard rows.count == 1, let pin = rows.first else { throw Failure(message: "Duplicate pin") }
            model.query = row.title
            guard model.results.filter({ $0.id == row.id || $0.id == pin.id }).count == 1 else {
                throw Failure(message: "A pinned folder result appeared twice")
            }
            _ = try await pins.resolve(pin.id)
            await model.forget(pin)
            guard model.pinnedFiles.isEmpty, model.results.contains(row), FileManager.default.fileExists(atPath: url.path) else {
                throw Failure(message: "Forgetting a pin must leave the original intact")
            }
            // A pin outside the folder catalog must keep its identity on
            // re-selection after a rename, even if a bookmark was path-only.
            let documents = root.deletingLastPathComponent()
            let original = documents.appendingPathComponent("Original pin.txt")
            let renamed = documents.appendingPathComponent("Renamed pin.txt")
            try bytes.write(to: original)
            await model.addFiles([original])
            model.query = "original"
            guard let first = model.selected, first.id.hasPrefix("pin:") else {
                throw Failure(message: "Original pin missing")
            }
            model.prefer(first, abbreviation: "klp")
            try FileManager.default.moveItem(at: original, to: renamed)
            await model.addFiles([renamed])
            await model.refreshFiles()
            let persisted = await PinnedFiles().items()
            guard persisted.count == 1, persisted.first?.id == first.id,
                  let updated = model.selected, updated.id == first.id, updated.title == renamed.lastPathComponent,
                  model.query == "klp", model.isReturnTarget else {
                throw Failure(message: "Renamed pin lost identity or abbreviation")
            }
            // Leave this missing target on disk. The UI test will relaunch,
            // forget the assignment, then preview the remaining match.
            model.prefer(updated, abbreviation: "ar")
            guard model.selected?.id == first.id else { throw Failure(message: "Explicit assignment") }
            await model.forget(updated)
            guard model.missingLearnedTarget, model.selected == nil, model.results.first?.id == row.id else {
                throw Failure(message: "Missing shortcut fell through to a different file")
            }
            model.move(1)
            guard model.selected?.id == row.id else { throw Failure(message: "Explicit arrow selection") }
            model.launchSearch()
            model.source = .files
            model.smokeStatus = "PASS"
        } catch {
            // The diagnostic lives in the launcher header, which is hidden
            // inside a destination. Unwind before reporting a failed step.
            model.launchSearch()
            model.smokeStatus = error.localizedDescription
        }
    }

    // Pair with a synthetic Mac in a disposable simulator. Exercise the
    // Keychain, folder bookmark, encrypted exchange, index and local ranking.
    private static func verifyDevicePairing(_ model: LauncherModel) async throws {
        guard !model.pairing.connected, try SyncFolder.restore() == nil else {
            throw Failure(message: "Expected an unpaired simulator")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = try SyncFolder.makeKey()
        let storage = try SyncFolder.ephemeral(url: root, key: key, cacheDirectory: root.appendingPathComponent("Cache"))
        let desktop = DeviceExchange(folder: storage, mac: true)
        let bookmarks = try SafariBookmarkSource.items([
            .init(title: "Boston Atlas", url: "https://atlas.example/map", folders: ["Favorites"])
        ])
        let offer = DeviceOffer(revision: 1, bookmarks: bookmarks, history: [],
                                shortcuts: [.init(id: UUID(), name: "Harbor Planner", tabInput: ShortcutInput.text.rawValue)])
        var learning = SearchUsage()
        learning.setPreferred(bookmarks[0], for: "geog")
        learning.setFavorite(true, for: bookmarks[0])
        let published = await desktop.refresh(offer: offer, options: .init(), usage: learning, sources: [.drive, .people])
        guard published.notice == nil else { throw Failure(message: "Publishing shared index") }
        try await desktop.sendHandoff(bookmarks[0], options: .init())
        await model.pairDevices(folder: root, code: key)
        guard model.pairing.peerSources == [.drive, .people], model.pairing.bookmarks == 1, model.pairing.shortcuts == 1,
              let restored = try SyncFolder.restore(), try restored.readCache("index") != nil
        else { throw Failure(message: model.pairing.notice ?? "Pairing device") }
        try await waitUntil { model.incomingItem?.id == bookmarks[0].id }
        guard model.isFavorite(bookmarks[0]) else { throw Failure(message: "Shared favorite") }
        model.revealHandoff()
        guard model.incomingItem == nil, model.selected?.id == bookmarks[0].id,
              model.source == .bookmark, model.query == bookmarks[0].title else {
            throw Failure(message: "Receiving a handoff")
        }
        model.reset()
        model.query = "geog"
        guard model.selected?.id == bookmarks[0].id else { throw Failure(message: "Shared abbreviation") }
        guard model.beginSend() else { throw Failure(message: "Bookmark destinations") }
        try await waitUntil { !model.navigationLoading }
        model.query = "harbor"
        guard model.selected?.title == "Harbor Planner" else { throw Failure(message: "Direct Shortcut destination") }
        model.query = "shortcuts"
        guard let group = model.selected, group.id == "send:shortcuts", model.advanceDestination(group) else {
            throw Failure(message: "Nested Shortcuts")
        }
        model.editorText = "hp"
        try await waitUntil { !model.navigationLoading }
        guard let shortcut = model.selected, shortcut.title == "Harbor Planner", model.hasNextStep(shortcut),
              model.advanceDestination(shortcut) else { throw Failure(message: "Shortcut input formats") }
        model.editorText = "link only"
        try await waitUntil { !model.navigationLoading }
        guard model.selected?.id == "send:link", model.goBack(), model.query == "hp",
              model.selected == shortcut, model.goBack(), model.query == "shortcuts",
              model.selected == group else { throw Failure(message: "Nested destination state") }
        model.query = "continue"
        guard let target = model.selected, target.id == "send:peer", model.activateNavigationItem(target)
        else { throw Failure(message: "Continue on Mac") }
        try await waitUntil { !model.navigationLoading }
        guard model.query == "geog", model.selected?.id == bookmarks[0].id,
              model.actionError == nil else { throw Failure(message: "Restoring the source after a handoff") }
        model.prefer(bookmarks[0], abbreviation: "myatlas")
        await model.refreshPairing(immediate: true)
        try await waitUntil { !model.pairing.busy }
        let synced = await desktop.refresh(offer: offer, options: .init(), usage: learning, sources: [.drive, .people])
        let desktopIndex = SearchIndex(items: bookmarks)
        guard synced.handoff?.resolve(in: desktopIndex, options: .init())?.id == bookmarks[0].id,
              synced.learning?.preferredID(for: "myatlas") == bookmarks[0].id else {
            throw Failure(message: "Publishing iPhone abbreviation")
        }
        model.source = .shortcuts
        model.query = "harbor"
        guard model.selected?.shortcutName == "Harbor Planner" else { throw Failure(message: "Shared shortcut") }
        await model.disconnectPairing()
        guard !model.pairing.connected else { throw Failure(message: model.pairing.notice ?? "Pairing remained active") }
        guard model.results.isEmpty else { throw Failure(message: "Stale shared results") }
        guard try SyncFolder.restore() == nil else { throw Failure(message: "Removing pairing from Keychain") }
        guard try restored.readCache("index") == nil else { throw Failure(message: "Clearing shared index") }
        model.reset()
    }

    private static func verifySafariBookmarks(_ model: LauncherModel) async throws {
        guard model.bookmarkCount == 0 else { throw Failure(message: "Expected a clean bookmark index") }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).html")
        defer { try? FileManager.default.removeItem(at: file) }
        let html = """
            <!DOCTYPE NETSCAPE-Bookmark-file-1>
            <DL><p><DT><H3>Favorites</H3><DL><p>
            <DT><A HREF="https://sundial.example/plan">Meridian Forecast</A>
            </DL><p></DL><p>
            """
        try Data(html.utf8).write(to: file)
        await model.importSafariBookmarks(file)
        model.source = .bookmark
        model.query = "mf"
        let item = model.selected
        let indexed = model.bookmarkCount == 1 && item?.source == .bookmark &&
            item?.title == "Meridian Forecast" && item?.url?.absoluteString == "https://sundial.example/plan"
        model.source = nil
        model.query = "meridian"
        let inAll = model.selected == item
        model.source = .safari
        let separateFromHistory = model.results.isEmpty
        model.source = .bookmark
        model.query = "sundial"
        let titlesOnly = model.results.isEmpty
        model.toggleFullText()
        let urlMatch = model.selected == item
        model.toggleFullText()
        model.query = "meridian"
        await model.clearSafariBookmarks()
        let cleared = model.bookmarkCount == 0 && model.results.isEmpty
        model.reset()
        guard indexed, inAll, separateFromHistory else { throw Failure(message: "Safari bookmark filters") }
        guard titlesOnly, urlMatch else { throw Failure(message: "Safari bookmark search modes") }
        guard cleared else { throw Failure(message: "Clearing Safari bookmarks") }
    }

    private static func verifyMailRemoval(_ model: LauncherModel) async throws {
        let username = "fixture@example.invalid"
        let header = IMAPHeader(Data("Subject: Old account\r\n\r\n".utf8))
        let item = header.searchItem(accountID: MailSource.accountID(for: username), uidValidity: 7, uid: 1)
        model.source = .mail
        model.query = "old account"
        await model.applyMail(MailSnapshot(username: username, items: [item], updatedAt: Date(), credentialsPersisted: false))
        guard model.selected == item, model.mailAvailable(item) else { throw Failure(message: "Mail fixture") }
        guard model.beginSend() else { throw Failure(message: "Mail destinations") }
        try await waitUntil { !model.navigationLoading }
        model.query = "task"
        guard model.selected?.id == "send:reminder", model.cancelSend(),
              model.selected == item, model.query == "old account" else { throw Failure(message: "Mail to reminder") }
        // No account is saved on this disposable simulator.
        await model.refreshMail(force: true)
        guard model.mailUsername == nil, model.mailCount == 0, model.results.isEmpty, !model.mailAvailable(item) else {
            throw Failure(message: "Removed account still searchable")
        }
        model.reset()
    }

    private static func verifyCopy(_ model: LauncherModel, row: SearchItem, documents: URL, bytes: Data) async throws {
        let target = documents.appendingPathComponent("Copy destination", isDirectory: true)
        let child = target.appendingPathComponent("Nested", isDirectory: true)
        let output = child.appendingPathComponent(row.title)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        await model.addFolder(target, writable: true)
        guard let grant = model.folderRoots.first(where: { $0.title == target.lastPathComponent }) else {
            throw Failure(message: "Writable folder missing")
        }
        model.query = "aster"
        for cancel in [true, false] {
            guard model.beginSend(row) else { throw Failure(message: "Send To copy did not start") }
            try await waitUntil { !model.navigationLoading }
            guard model.results.contains(grant), model.enterFolder(grant) else { throw Failure(message: "Copy root") }
            model.editorText = "nest"
            try await waitUntil { !model.navigationLoading }
            guard model.query == "nest", let folder = model.results.first(where: { $0.title == child.lastPathComponent }),
                  model.enterFolder(folder) else { throw Failure(message: "Copy folder") }
            try await waitUntil { !model.navigationLoading }
            guard let copy = model.selected, copy.title == "Copy here", model.activateNavigationItem(copy) else {
                throw Failure(message: "Copy here missing")
            }
            if cancel {
                guard model.cancelSend() else { throw Failure(message: "Cancel copy") }
                await Task.yield()
                guard !FileManager.default.fileExists(atPath: output.path) else { throw Failure(message: "Cancelled copy ran") }
            } else {
                try await waitUntil { !model.navigationLoading && !model.folderBusy }
                guard try Data(contentsOf: output) == bytes else { throw Failure(message: "Copied contents") }
            }
            guard model.isGlobalSearch, model.query == "aster", model.selected == row else {
                throw Failure(message: "Nested copy lost original search")
            }
        }
        try await waitUntil { model.results.contains { $0.id != row.id && $0.title == row.title } }
        guard let copy = model.results.first(where: { $0.id != row.id && $0.title == row.title }),
              model.beginSend(row, batch: [row, copy]) else { throw Failure(message: "Select two files") }
        try await waitUntil { !model.navigationLoading }
        guard model.sendTitle == "2 files", model.results.contains(where: { $0.id == "send:share" }),
              !model.results.contains(where: { ["send:open", "send:quick-look", "send:clipboard"].contains($0.id) }),
              model.cancelSend(),
              model.beginSend(copy) else { throw Failure(message: "Multi-file destinations") }
        try await waitUntil { !model.navigationLoading }
        guard model.enterFolder(grant) else { throw Failure(message: "Move folder") }
        try await waitUntil { !model.navigationLoading }
        guard let move = model.results.first(where: { $0.id == SendChoice.moveHere.id }),
              model.activateNavigationItem(move), let request = model.moveRequest,
              FileManager.default.fileExists(atPath: output.path) else { throw Failure(message: "Move confirmation") }
        model.moveRequest = nil
        model.confirmMove(request)
        try await waitUntil { !model.navigationLoading && !model.folderBusy }
        let moved = target.appendingPathComponent(row.title)
        guard try Data(contentsOf: moved) == bytes, !FileManager.default.fileExists(atPath: output.path) else {
            throw Failure(message: "Move contents")
        }
        await model.forget(grant)
        try FileManager.default.removeItem(at: target)
    }

    private static func waitUntil(_ ready: () -> Bool) async throws {
        for _ in 0..<300 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure(message: "Timed out waiting for search or navigation")
    }
}

/// Only intercept the dedicated test session. Reject unexpected requests
/// instead of sending anything to Google. The real sync and disk cache run.
final class SimulatorDrive: URLProtocol, @unchecked Sendable {
    private static let firstRequest = OSAllocatedUnfairLock(initialState: true)
    private static let scenario = ProcessInfo.processInfo.environment["KEYLINE_UI_DRIVE"]

    private static func failOnce() -> Bool {
        firstRequest.withLock { first in
            defer { first = false }
            return first
        }
    }

    @MainActor
    static func clients() -> (GoogleAuth, DriveSync)? {
        guard let scenario, ["unindexed", "online", "offline", "other"].contains(scenario) else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SimulatorDrive.self]
        let permission = scenario == "other" ? "second" : scenario == "unindexed" ? "fresh" : "sample"
        let auth = GoogleAuth.simulatedDrive(permissionID: permission) { request in
            guard request.url?.host == "oauth2.googleapis.com", request.httpMethod == "POST" else {
                throw URLError(.badServerResponse)
            }
            if scenario == "offline" && failOnce() { throw URLError(.notConnectedToInternet) }
            return (Data(#"{"access_token":"fixture","expires_in":3600,"token_type":"Bearer"}"#.utf8), 200)
        }
        return (auth, DriveSync(session: URLSession(configuration: config)))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let retryQuery = Self.scenario == "unindexed" &&
            request.url?.query?.contains("crossing") == true && Self.failOnce()
        guard Self.scenario != "other", !retryQuery else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        guard let url = request.url, url.host == "www.googleapis.com",
              request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture",
              let body = responseBody(url),
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private func responseBody(_ url: URL) -> String? {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        if Self.scenario == "unindexed" {
            // The index cannot start, but an authenticated files.list query
            // can still find a document. No shared fixture cache can help.
            switch url.path {
            case "/drive/v3/about": return #"{"user":{"permissionId":"fresh"}}"#
            case "/drive/v3/files/root": return #"{"id":"root"}"#
            case "/drive/v3/files" where value("q")?.contains("name contains 'compass'") == true:
                return #"{"files":[{"id":"cold","name":"Annual Compass Plan","mimeType":"application/pdf"}]}"#
            case "/drive/v3/files" where value("q")?.contains("name contains 'crossing'") == true:
                return #"{"files":[{"id":"retry","name":"Crossing Survey","mimeType":"application/pdf"}]}"#
            default: return nil
            }
        }
        let file = #"{"id":"doc","name":"Juniper Budget","mimeType":"application/vnd.google-apps.spreadsheet","parents":["root"]}"#
        switch url.path {
        case "/drive/v3/about": return #"{"user":{"permissionId":"sample"}}"#
        case "/drive/v3/files/root": return #"{"id":"root"}"#
        case "/drive/v3/changes/startPageToken": return #"{"startPageToken":"initial"}"#
        case "/drive/v3/files":
            guard value("q") == "trashed = false" || value("q") == "trashed = false and fullText contains 'nebulamint'" else {
                return #"{"files":[]}"#
            }
            return #"{"files":[\#(file)]}"#
        case "/drive/v3/changes" where value("pageToken") == "initial":
            return #"{"newStartPageToken":"next","changes":[]}"#
        case "/drive/v3/changes" where value("pageToken") == "next":
            let renamed = file.replacingOccurrences(of: "Budget", with: "Forecast")
            return #"{"newStartPageToken":"end","changes":[{"fileId":"doc","file":\#(renamed)}]}"#
        default: return nil
        }
    }
}
#endif
