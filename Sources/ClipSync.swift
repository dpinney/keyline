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

    static func exchange(bookmark: Data, local: [HistoryClip], prior: Receipt?) throws -> (PinBoard, Receipt) {
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI]
        #else
        let options: URL.BookmarkResolutionOptions = [.withoutUI]
        #endif
        let directory = try URL(resolvingBookmarkData: bookmark, options: options, relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale, directory.startAccessingSecurityScopedResource() else { throw Issue.unavailable }
        defer { directory.stopAccessingSecurityScopedResource() }
        let file = directory.appendingPathComponent("Keyline Pins.plist")
        var failure: NSError?
        var result: Result<(PinBoard, Receipt), Error>?
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forMerging, error: &failure) { url in
            result = Result {
                var board: PinBoard
                do {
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

@MainActor
final class ClipSync: ObservableObject {
    static let shared = ClipSync()
    private static let folderKey = "clipboard.pins.folder"
    private static let stampKey = "clipboard.pins.stamp"
    @Published private(set) var enabled = UserDefaults.standard.data(forKey: folderKey) != nil
    @Published private(set) var busy = false
    @Published var status = ""
    private var subscription: AnyCancellable?
    private var timer: Timer?
    private var generation = UUID()
    private var pending = false

    func start() {
        guard enabled else { return }
        if subscription == nil {
            subscription = ClipStore.shared.$clips.dropFirst()
                .map { $0.filter(PinBoard.eligible) }.removeDuplicates()
                .debounce(for: .seconds(2), scheduler: RunLoop.main)
                .sink { [weak self] _ in self?.sync() }
            timer = Timer.scheduledTimer(withTimeInterval: 90, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.sync() }
            }
        }
        sync()
    }

    func connect(_ folder: URL) throws {
        guard folder.startAccessingSecurityScopedResource() else { throw PinBoard.Issue.unavailable }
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
        subscription = nil
        pending = false
        enabled = false
        status = ""
        UserDefaults.standard.removeObject(forKey: Self.folderKey)
        UserDefaults.standard.removeObject(forKey: Self.stampKey)
    }

    func sync() {
        guard enabled, let bookmark = UserDefaults.standard.data(forKey: Self.folderKey) else { return }
        guard !busy else { pending = true; return }
        let store = ClipStore.shared
        guard store.storageAvailable else { status = "Unlock your device and open Keyline to retry."; return }
        let prior = UserDefaults.standard.data(forKey: Self.stampKey)
            .flatMap { try? PropertyListDecoder().decode(PinBoard.Receipt.self, from: $0) }
        let local = store.clips.filter(PinBoard.eligible)
        let version = generation
        status = "Syncing…"
        busy = true
        Task {
            defer {
                busy = false
                if pending { pending = false; sync() }
            }
            do {
                let (board, stamp) = try await Task.detached(priority: .utility) {
                    try PinBoard.exchange(bookmark: bookmark, local: local, prior: prior)
                }.value
                guard version == generation else { return }
                let now = store.clips.filter(PinBoard.eligible)
                let changed = Set(local.filter { !now.contains($0) }.map(\.id))
                let removed = Set(local.map(\.id)).subtracting(board.items.map(\.id)).subtracting(changed)
                let available = board.items.filter { !changed.contains($0.id) }
                guard store.applySync(available, removingPins: removed) else {
                    status = "Couldn’t import the collection. Check available space."
                    return
                }
                UserDefaults.standard.set(try PropertyListEncoder().encode(stamp), forKey: Self.stampKey)
                status = "Synced \(board.items.count) items at \(Date().formatted(date: .omitted, time: .shortened))"
            } catch {
                if version == generation {
                    status = "Sync paused. Check the folder and its available space, then try again. Your local items are still here."
                }
            }
        }
    }
}

struct ClipSyncSettings: View {
    @ObservedObject private var sync = ClipSync.shared
    @State private var pick = false
    var body: some View {
        Text("Choose the same private folder on both devices. Pinned items and boards go into Keyline Pins.plist, except local file references. Anyone with access to the folder can read them.")
            .font(.caption).foregroundStyle(.secondary)
        if sync.enabled {
            Button("Sync Now") { sync.sync() }.disabled(sync.busy)
            Button("Disconnect Folder", role: .destructive) { sync.stop() }.disabled(sync.busy)
            Text("Disconnecting leaves existing copies in place. Removing a pin leaves it in the other device’s local history.")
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
