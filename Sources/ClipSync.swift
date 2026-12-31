import Combine
import SwiftUI
import CryptoKit
import UniformTypeIdentifiers

/// Each device retains only a bookmark and the content hashes at its last
/// successful exchange. Concurrent text edits keep both versions.
private struct PinBoard: Codable {
    let format: Int
    let library: UUID
    var items: [HistoryClip]

    struct Receipt: Codable {
        let library: UUID
        let hashes: [UUID: Data]
    }

    enum Issue: Error { case unavailable, wrongFolder, invalid, overCapacity }

    static func fingerprint(_ item: HistoryClip) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Data(SHA256.hash(data: try encoder.encode(item)))
    }

    func receipt() throws -> Receipt {
        Receipt(library: library, hashes: try Dictionary(uniqueKeysWithValues: items.map { ($0.id, try Self.fingerprint($0)) }))
    }

    static func eligible(_ item: HistoryClip) -> Bool { item.protected && item.kind != .file }

    mutating func merge(_ local: [HistoryClip], after receipt: Receipt?) throws {
        guard format == 1, receipt == nil || receipt?.library == library else { throw Issue.wrongFolder }
        guard items.count <= 500, Set(items.map(\.id)).count == items.count,
              items.allSatisfy({ $0.valid && Self.eligible($0) }) else { throw Issue.invalid }
        let before = receipt?.hashes ?? [:]
        var remote = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        let present = Set(local.map(\.id))
        for (id, prior) in before where !present.contains(id) {
            if let other = remote[id], try Self.fingerprint(other) == prior { remote[id] = nil }
        }
        for item in local {
            let current = try Self.fingerprint(item)
            let prior = before[item.id]
            if prior == current { continue }
            if let other = remote[item.id] {
                let incoming = try Self.fingerprint(other)
                if incoming != current && incoming != prior {
                    var copy = other
                    copy.id = UUID()
                    remote[copy.id] = copy
                }
            }
            remote[item.id] = item
        }
        guard remote.count <= 500, remote.values.reduce(0, { $0 + $1.byteCount }) <= 64_000_000 else {
            throw Issue.overCapacity
        }
        items = remote.values.sorted { a,b in a.created == b.created ? a.id.uuidString < b.id.uuidString : a.created > b.created }
    }

    static func exchange(in directory: URL, local: [HistoryClip], prior: Receipt?) throws -> (PinBoard, Receipt) {
        let file = directory.appendingPathComponent("Keyline Pins.plist")
        var failure: NSError?
        var result: Result<(PinBoard, Receipt), Error>?
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forMerging, error: &failure) { url in
            result = Result {
                var board: PinBoard
                do {
                    guard NSFileVersion.unresolvedConflictVersionsOfItem(at: url)?.isEmpty != false else {
                        throw SyncReplica.Issue.conflict
                    }
                    let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                    guard info.isRegularFile == true, info.isSymbolicLink != true,
                          let size = info.fileSize, size <= 68_000_000 else { throw Issue.invalid }
                    let data = try Data(contentsOf: url)
                    board = try PropertyListDecoder().decode(PinBoard.self, from: data)
                } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
                    guard prior == nil else { throw Issue.wrongFolder }
                    board = PinBoard(format: 1, library: UUID(), items: [])
                }
                let old = board.items
                try board.merge(local, after: prior)
                if old != board.items || !FileManager.default.fileExists(atPath: url.path) {
                    let encoder = PropertyListEncoder()
                    encoder.outputFormat = .binary
                    try encoder.encode(board).write(to: url, options: .atomic)
                }
                return (board, try board.receipt())
            }
        }
        if let failure { throw failure }
        guard let result else { throw Issue.unavailable }
        return try result.get()
    }
}

private struct SyncBatch {
    let device: UUID
    let clips: [HistoryClip]
    let days: Int?
    let snippets: [Item]?
    let preferences: SharedLauncher?
    let stamp: Data?

    struct Imported {
        let board: PinBoard
        let stamp: Data
        var history: [HistoryClip]?
        var snippets: [Item]?
        var preferences: SharedLauncher?
        var receipts = [URL: SyncReplica.State]()
        var conflicts = 0

        mutating func accept(_ changes: SyncReplica.Output, from prior: SyncReplica.State?, at url: URL) {
            if prior != changes.state { receipts[url] = changes.state }
            conflicts += changes.collisions
        }
    }

    private func receipt(_ scope: SyncReplica.Scope, library: UUID) throws -> (URL, SyncReplica.State?) {
        let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
            .appendingPathComponent("Keyline/Sync", isDirectory: true)
        let url = folder.appendingPathComponent("\(library.uuidString)-\(device.uuidString)-\(scope.rawValue).plist")
        do {
            let data = try Catalog.readLimited(url, limit: 15_000_000)
            return (url, try PropertyListDecoder().decode(SyncReplica.State.self, from: data))
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile { return (url, nil) }
    }

    private func mergeSnippets(_ items: [Item], in folder: URL,
                               library: UUID, prior: SyncReplica.State?) throws -> (SyncReplica.Output, [Item]) {
        let decoder = JSONDecoder()
        var local = [String: Data]()
        for item in items { local[SyncReplica.key(item.id)] = try SyncReplica.encode(item) }
        var merged = [Item]()
        let output = try SyncReplica.exchange(in: folder, library: library, scope: .snippets, device: device,
                                              local: local, prior: prior, validate: { key, data in
            let item = try decoder.decode(Item.self, from: data)
            guard item.kind != .history, item.kind != .clip, item.id.utf8.count <= 4096,
                  !item.id.hasPrefix("saved-"), !item.id.hasPrefix("history-"),
                  SyncReplica.key(item.id) == key else { throw SyncReplica.Issue.corrupted }
            _ = try item.validatedBody()
        }, clone: { id, data in
            let item = try decoder.decode(Item.self, from: data)
            return try SyncReplica.encode(Item(id: id.uuidString, kind: item.kind, title: item.title,
                                               alias: item.alias, value: item.value, pinned: item.pinned))
        }, preflight: { values in
            var result = try values.mapValues { try decoder.decode(Item.self, from: $0) }
            let existing = items.compactMap { result.removeValue(forKey: SyncReplica.key($0.id)) }
            merged = result.values.sorted { $0.id < $1.id } + existing
            guard try JSONEncoder().encode(merged).count <= Catalog.byteLimit else { throw SyncReplica.Issue.capacity }
        })
        return (output, merged)
    }

    func exchange(bookmark: Data) throws -> Imported {
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = [.withoutUI]
        #endif
        let directory = try URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil,
                                bookmarkDataIsStale: &stale)
        guard !stale, directory.startAccessingSecurityScopedResource() else { throw PinBoard.Issue.unavailable }
        defer { directory.stopAccessingSecurityScopedResource() }
        try SyncReplica.requireFolder(directory)
        let prior = try stamp.map { try PropertyListDecoder().decode(PinBoard.Receipt.self, from: $0) }
        let (board, receipt) = try PinBoard.exchange(in: directory, local: clips.filter(PinBoard.eligible), prior: prior)
        var result = Imported(board: board, stamp: try PropertyListEncoder().encode(receipt))
        guard days != nil || snippets != nil || preferences != nil else { return result }

        let folder = directory.appendingPathComponent("Keyline Sync", isDirectory: true)
        let files = FileManager.default
        if !files.fileExists(atPath: folder.path) {
            try files.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        try SyncReplica.requireFolder(folder)
        var failure: NSError?
        var response: Result<Imported, Error>?
        NSFileCoordinator().coordinate(writingItemAt: folder, options: .forMerging, error: &failure) { url in
            response = Result {
                let library = board.library
                if let days {
                    let (file, state) = try self.receipt(.history, library: library)
                    let (changes, items) = try SyncReplica.history(clips, days: days, folder: url, library: library,
                                                                  device: device, prior: state)
                    result.history = items
                    result.accept(changes, from: state, at: file)
                }
                if let snippets {
                    let (file, state) = try self.receipt(.snippets, library: library)
                    let (changes, items) = try mergeSnippets(snippets, in: url, library: library, prior: state)
                    result.snippets = items
                    result.accept(changes, from: state, at: file)
                }
                if let preferences {
                    let (file, state) = try self.receipt(.launcher, library: library)
                    let (changes, choices) = try preferences.exchange(in: url, library: library,
                                                                    device: device, prior: state)
                    result.preferences = choices
                    result.accept(changes, from: state, at: file)
                }
                return result
            }
        }
        if let failure { throw failure }
        guard let response else { throw PinBoard.Issue.unavailable }
        return try response.get()
    }
}

@MainActor
final class ClipSync: ObservableObject {
    static let shared = ClipSync()
    private static let folderKey = "clipboard.pins.folder"
    private static let stampKey = "clipboard.pins.stamp"
    private static let deviceKey = "clipboard.sync.device"
    private static let scopesKey = "clipboard.sync.scopes"
    @Published private(set) var enabled = UserDefaults.standard.data(forKey: folderKey) != nil
    @Published private(set) var busy = false
    @Published var status = ""
    @Published private var selections = Set(UserDefaults.standard.stringArray(forKey: scopesKey) ?? [])
    private var subscriptions = Set<AnyCancellable>()
    private var timer: Timer?
    private var debounce: Task<Void, Never>?
    private var generation = UUID()
    private var pending = false
    private var lastPreferences: SharedLauncher?
    private weak var launcher: LauncherModel?

    private var device: UUID {
        let defaults = UserDefaults.standard
        if let saved = defaults.string(forKey: Self.deviceKey), let id = UUID(uuidString: saved) { return id }
        let id = UUID()
        defaults.set(id.uuidString, forKey: Self.deviceKey)
        return id
    }

    private var preferences: SharedLauncher? {
        guard selected(.launcher), let launcher, let usage = launcher.syncUsage else { return nil }
        return SharedLauncher(usage: usage, suggestions: launcher.suggestsDestinations)
    }

    func selected(_ scope: SyncReplica.Scope) -> Bool { selections.contains(scope.rawValue) }

    func set(_ scope: SyncReplica.Scope, to enabled: Bool) {
        guard self.enabled, !busy else { return }
        if enabled { selections.insert(scope.rawValue) } else { selections.remove(scope.rawValue) }
        UserDefaults.standard.set(Array(selections), forKey: Self.scopesKey)
        sync()
    }

    func attach(_ model: LauncherModel) {
        launcher = model
        changed()
    }

    func changed() {
        guard selected(.launcher), preferences != lastPreferences else { return }
        schedule()
    }

    private func schedule() {
        guard enabled else { return }
        debounce?.cancel()
        debounce = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self?.sync()
        }
    }

    func start() {
        guard enabled else { return }
        if subscriptions.isEmpty {
            ClipStore.shared.$clips
                .map { [weak self] clips in self?.selected(.history) == true ? clips : clips.filter(PinBoard.eligible) }
                .removeDuplicates().dropFirst()
                .sink { [weak self] _ in self?.schedule() }.store(in: &subscriptions)
            NotificationCenter.default.publisher(for: .keylineSnippetsChanged)
                .sink { [weak self] _ in
                    if self?.selected(.snippets) == true { self?.schedule() }
                }.store(in: &subscriptions)
            timer = Timer.scheduledTimer(withTimeInterval: 90, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.sync() }
            }
        }
        sync()
    }

    func connect(_ folder: URL) throws {
        guard !busy, !enabled, folder.startAccessingSecurityScopedResource() else { throw PinBoard.Issue.unavailable }
        defer { folder.stopAccessingSecurityScopedResource() }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = .withSecurityScope
        #else
        let options: URL.BookmarkCreationOptions = .minimalBookmark
        #endif
        let bookmark = try folder.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(bookmark, forKey: Self.folderKey)
        enabled = true
        start()
    }

    func stop() {
        generation = UUID()
        timer?.invalidate()
        timer = nil
        debounce?.cancel()
        subscriptions.removeAll()
        selections.removeAll()
        lastPreferences = nil
        pending = false
        enabled = false
        status = ""
        UserDefaults.standard.removeObject(forKey: Self.folderKey)
        UserDefaults.standard.removeObject(forKey: Self.stampKey)
        UserDefaults.standard.removeObject(forKey: Self.scopesKey)
    }

    func sync() {
        guard enabled, let bookmark = UserDefaults.standard.data(forKey: Self.folderKey) else { return }
        guard !busy else { pending = true; return }
        let store = ClipStore.shared
        guard store.storageAvailable else { status = "Unlock your device and open Keyline to retry."; return }
        let version = generation
        status = "Syncing…"
        busy = true
        Task {
            defer {
                busy = false
                if pending { pending = false; sync() }
            }
            do {
                let snippets = selected(.snippets) ? try await KeyboardBridge.syncItems() : nil
                guard version == generation else { return }
                let batch = SyncBatch(device: device, clips: store.clips, days: selected(.history) ? store.retentionDays : nil,
                                      snippets: snippets, preferences: preferences,
                                      stamp: UserDefaults.standard.data(forKey: Self.stampKey))
                let result = try await Task.detached(priority: .utility) { try batch.exchange(bookmark: bookmark) }.value
                guard version == generation else { return }
                if let snippets, let incoming = result.snippets {
                    try await KeyboardBridge.replaceItems(incoming, ifUnchanged: snippets)
                }
                guard version == generation else { return }
                if let incoming = result.preferences, incoming != batch.preferences {
                    guard preferences == batch.preferences, let launcher, var usage = launcher.syncUsage else {
                        throw SyncReplica.Issue.changed
                    }
                    usage.applyShared(assignments: incoming.assignments, favorites: incoming.favorites)
                    try launcher.applySyncUsage(usage)
                    launcher.setSuggestsDestinations(incoming.suggestions)
                }
                try apply(result, to: store, after: batch)
                UserDefaults.standard.set(result.stamp, forKey: Self.stampKey)
                try await Task.detached(priority: .utility) {
                    for (url, receipt) in result.receipts {
                        try Catalog.writeProtected(PropertyListEncoder().encode(receipt), to: url)
                    }
                }.value
                lastPreferences = result.preferences
                let suffix = result.conflicts > 0 ? " • \(result.conflicts) conflicts resolved" : ""
                status = "Synced at \(Date().formatted(date: .omitted, time: .shortened))\(suffix)"
            } catch SyncReplica.Issue.changed, Catalog.EditError.missing {
                pending = true
            } catch SyncReplica.Issue.conflict {
                status = "Resolve the conflicting copies in your sync folder, then retry."
            } catch SyncReplica.Issue.capacity, PinBoard.Issue.overCapacity {
                status = "The shared library is full. Remove older items and sync again."
            } catch {
                if version == generation {
                    status = "Sync paused. Check folder access, downloads and available space. Keyline will retry automatically."
                }
            }
        }
    }

    private func apply(_ result: SyncBatch.Imported, to store: ClipStore, after batch: SyncBatch) throws {
        let pins = Set(result.board.items.map(\.id))
        let all = result.board.items + (result.history ?? []).filter { !pins.contains($0.id) }
        let incoming = Set(all.map(\.id))
        let includeHistory = result.history != nil
        func participating(_ item: HistoryClip) -> Bool {
            item.kind != .file && (includeHistory || item.protected || incoming.contains(item.id))
        }
        // A receipt acknowledges everything in this pull. If an edit, paste or
        // OCR result arrived mid-flight, merge it against the previous receipt.
        let baseline = batch.clips.filter(participating)
        guard baseline == store.clips.filter(participating),
              batch.days == nil || batch.days == store.retentionDays else { throw SyncReplica.Issue.changed }
        guard !store.clips.contains(where: { $0.kind == .file && incoming.contains($0.id) })
            else { throw SyncReplica.Issue.conflict }
        let absent = Set(baseline.map(\.id)).subtracting(incoming)
        guard store.applySync(all, removingPins: includeHistory ? [] : absent,
                              removingHistory: includeHistory ? absent : [], includeHistory: includeHistory)
        else { throw SyncReplica.Issue.capacity }
    }
}

struct ClipSyncSettings: View {
    @ObservedObject private var sync = ClipSync.shared
    @State private var pick = false

    private func option(_ title: String, _ scope: SyncReplica.Scope) -> some View {
        Toggle(title, isOn: Binding(get: { sync.selected(scope) }, set: { sync.set(scope, to: $0) }))
            .disabled(sync.busy)
    }

    var body: some View {
        Text("Choose the same private folder on each device to sync pins and boards. Anyone with folder access can read shared items. Local file references stay on this device.")
            .font(.caption).foregroundStyle(.secondary)
        if sync.enabled {
            option("Recent clipboard history", .history)
            Text("Includes images and recognized text. Deletions and expiration can remove history on other connected devices.")
                .font(.caption).foregroundStyle(.secondary)
            option("Saved snippets and links", .snippets)
            option("Favorites, abbreviations and Tab suggestions", .launcher)
            Text("Permissions, accounts, learned searches and temporary keyboard clips stay local. Changes sync while Keyline is open.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Sync Now") { sync.sync() }.disabled(sync.busy)
            Button("Disconnect Folder", role: .destructive) { sync.stop() }.disabled(sync.busy)
            Text("Turning off sync leaves existing copies in place. With history sync off, removing a pin keeps it in the other device’s local history.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Button("Choose Folder and Sync…") { pick = true }
                .fileImporter(isPresented: $pick, allowedContentTypes: [.folder]) { result in
                    do { try sync.connect(result.get()) }
                    catch { sync.status = "Couldn’t open that folder. Choose a writable private folder." }
                }
        }
        if !sync.status.isEmpty { Text(sync.status).font(.caption).foregroundStyle(.secondary) }
    }
}
