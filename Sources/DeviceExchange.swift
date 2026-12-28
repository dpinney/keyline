/// A manual sync must re-read the shared index even if an automatic check
/// is already in flight. Coalesce later changes without weakening that request.
struct DeviceRefreshQueue: Sendable {
    enum Request: Sendable { case immediate, forced }
    private var next: Request?

    mutating func enqueue(immediate: Bool, force: Bool) {
        if force { next = .forced }
        else if immediate && next == nil { next = .immediate }
    }

    mutating func take() -> Request? {
        defer { next = nil }
        return next
    }
}

#if os(iOS) || os(macOS)
import Foundation
import CryptoKit

struct DeviceSyncOptions: Equatable, Codable, Sendable {
    var bookmarks = true
    var history = false
    var shortcuts = true
    var learning = true

    func includes(_ id: String) -> Bool {
        if id.hasPrefix("bookmark:") { return bookmarks }
        if id.hasPrefix("safari:") { return history }
        if id.hasPrefix("shortcut:") { return shortcuts }
        return true
    }
}

// Only capability flags travel with encrypted learning, never account
// names, grant identifiers or contents. Older peers ignore this field.
enum SharedSource: String, CaseIterable, Codable, Sendable {
    case files = "Files", drive = "Google Drive", fastmail = "Fastmail", mail = "iCloud Mail"
    case calendar = "Calendar", people = "Contacts", reminders = "Reminders"
}

struct DeviceOffer: Sendable {
    var revision: Int
    var bookmarks: [SearchItem]
    var history: [SearchItem]
    var shortcuts: [ShortcutCatalog.Entry]
}

/// A restricted interchange format. Never transfer an arbitrary command,
/// launch URL, file grant, app object or account credential to the phone.
struct DeviceCatalog: Codable, Sendable {
    struct Page: Codable, Sendable {
        let id: String
        let title: String
        let address: String
        let detail: String
        let folder: String?

        init?(_ item: SearchItem) {
            guard let url = item.url else { return nil }
            id = item.id
            title = item.title
            address = url.absoluteString
            detail = item.detail
            folder = item.source == .bookmark ? item.keywords?.last : nil
        }

        func row(_ source: SearchSource) throws -> SearchItem {
            let bookmark = source == .bookmark
            let prefix = bookmark ? "bookmark:" : "safari:"
            guard address.utf8.count <= 24_576, title.utf8.count <= 8192,
                  detail.utf8.count <= 16_384, (folder?.utf8.count ?? 0) <= 8192,
                  !address.contains("\\"), let url = URL(string: address, encodingInvalidCharacters: false),
                  let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
                  url.scheme == "https" || url.scheme == "http",
                  id == prefix + SafariExport.stableID(for: address) ||
                    (bookmark && id == prefix + SafariExport.stableID(for: address + "\0" + title))
            else { throw DeviceExchange.Failure.invalid }
            return SearchItem(id: id, title: title, detail: detail, url: url,
                              source: source, icon: bookmark ? "bookmark.fill" : "safari",
                              keywords: bookmark ? [address, folder ?? ""] : [host, address])
        }
    }

    let version: Int
    let updated: Date
    let options: DeviceSyncOptions
    let bookmarks: [Page]
    let history: [Page]
    let shortcuts: [ShortcutCatalog.Entry]

    init(_ offer: DeviceOffer, options: DeviceSyncOptions) {
        version = 1
        updated = Date()
        self.options = options
        bookmarks = options.bookmarks ? offer.bookmarks.compactMap(Page.init) : []
        history = options.history ? offer.history.compactMap(Page.init) : []
        shortcuts = options.shortcuts ? offer.shortcuts : []
    }

    func validatedIndex() throws -> ReceivedIndex {
        guard version == 1, bookmarks.count <= 50_000, history.count <= SafariHistorySource.maxRows,
              shortcuts.count <= 20_000, options.bookmarks || bookmarks.isEmpty,
              options.history || history.isEmpty, options.shortcuts || shortcuts.isEmpty else {
            throw DeviceExchange.Failure.invalid
        }
        let rows = try bookmarks.map { try $0.row(.bookmark) } + history.map { try $0.row(.safari) }
        var ids = Set<UUID>()
        for entry in shortcuts {
            guard ids.insert(entry.id).inserted, !entry.name.isEmpty, entry.name.utf8.count <= 1024,
                  !entry.name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  ApplicationSource.shortcutURL(named: entry.name) != nil else {
                throw DeviceExchange.Failure.invalid
            }
        }
        return ReceivedIndex(index: rows.isEmpty ? nil : SearchIndex(items: rows), shortcuts: shortcuts,
                             bookmarkCount: bookmarks.count, historyCount: history.count,
                             updated: updated, options: options)
    }
}

struct ReceivedIndex: Sendable {
    let index: SearchIndex?
    let shortcuts: [ShortcutCatalog.Entry]
    let bookmarkCount: Int
    let historyCount: Int
    let updated: Date
    let options: DeviceSyncOptions

    func shortcutAliases(local: [ShortcutCatalog.Entry]) -> [String: String] {
        guard !local.isEmpty else { return [:] }
        var shared: [String: String] = [:]
        for entry in shortcuts where shared[entry.name] == nil {
            shared[entry.name] = "shortcut:\(entry.id.uuidString)"
        }
        var aliases: [String: String] = [:]
        for entry in local {
            if let stable = shared[entry.name] { aliases["shortcut:\(entry.id.uuidString)"] = stable }
        }
        return aliases
    }

    func shortcutItems(excluding local: [SearchItem]) -> [SearchItem] {
        var known = Set(local.compactMap(\.shortcutName))
        return shortcuts.compactMap { entry in
            guard known.insert(entry.name).inserted, let url = ApplicationSource.shortcutURL(named: entry.name)
            else { return nil }
            return SearchItem(id: "shortcut:\(entry.id.uuidString)", title: entry.name,
                              detail: "Apple Shortcut · From Mac", url: url, source: .shortcuts,
                              icon: "square.stack.3d.up")
        }
    }
}

/// One writer per file. Each side keeps a complete, mergeable set of counters
/// and preferences. An iCloud conflict can never overwrite the other writer.
actor DeviceExchange {
    enum Failure: LocalizedError {
        case invalid, oversized, waiting, offline
        var errorDescription: String? {
            switch self {
            case .invalid: "The shared index could not be verified. Refresh it on the Mac."
            case .oversized: "The shared data is too large. Try turning off Safari history."
            case .waiting: "Waiting for the Mac index. Keep Keyline open on your Mac until it finishes syncing."
            case .offline: "Sync is unavailable. Check the shared folder and try again."
            }
        }
    }

    private struct Learning: Codable {
        let version: Int
        let records: SearchUsage
        var sources: Set<SharedSource>? = nil
    }

    struct Update: Sendable {
        var received: ReceivedIndex?
        var learning: SearchUsage?
        var peerSources: Set<SharedSource>?
        var handoff: DeviceHandoff?
        var checkedHandoff = false
        var notice: String?
    }

    private let folder: SyncFolder
    private let mac: Bool
    private var publishedRevision: Int?
    private var publishedOptions: DeviceSyncOptions?
    private var receivedRevision: SyncFolder.IndexRevision?
    private var receivedDigest: SHA256.Digest?
    private var receivedOptions: DeviceSyncOptions?
    private var lastSent: SearchUsage?
    private var localSources: Set<SharedSource>?
    private var sentSources: Set<SharedSource>?
    private var peerSources: Set<SharedSource>?

    init(folder: SyncFolder, mac: Bool) {
        self.folder = folder
        self.mac = mac
    }

    func cachedIndex() throws -> ReceivedIndex? {
        guard !mac, let data = try folder.readCache("index") else { return nil }
        return try accept(data, fromCache: true)
    }

    private func accept(_ data: Data, fromCache: Bool) throws -> ReceivedIndex? {
        let digest = SHA256.hash(data: data)
        if receivedDigest == digest { return nil }
        let catalog = try JSONDecoder().decode(DeviceCatalog.self, from: data)
        let index = try catalog.validatedIndex()
        if !fromCache { try folder.writeCache(data, named: "index") }
        receivedOptions = catalog.options
        receivedDigest = digest
        return index
    }

    private func publish(_ offer: DeviceOffer, options: DeviceSyncOptions, force: Bool) throws {
        guard force || publishedRevision != offer.revision || publishedOptions != options else { return }
        let catalog = DeviceCatalog(offer, options: options)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let bytes = try encoder.encode(catalog)
        guard bytes.count <= 60 * 1024 * 1024 else { throw Failure.oversized }
        try folder.write(bytes, named: "index")
        publishedOptions = options
        publishedRevision = offer.revision
    }

    private func exchangeLearning(_ local: SearchUsage, options: DeviceSyncOptions,
                                  force: Bool, sendOnly: Bool = false) throws -> SearchUsage? {
        let owner = mac ? "learning-mac" : "learning-iphone"
        let peer = mac ? "learning-iphone" : "learning-mac"
        // The Mac authorizes what leaves its index. The phone observes that
        // choice even when matching a separately imported copy of the same page.
        let allowed = mac ? options : receivedOptions
        guard let allowed else { return nil }
        let enabled = options.learning && allowed.learning
        let share = enabled ? local.pairedLearning(include: allowed.includes) : SearchUsage()
        let flags = enabled ? localSources : nil
        if force || flags != sentSources || lastSent?.hasSamePairedRecords(as: share) != true {
            let bytes = try JSONEncoder().encode(Learning(version: 1, records: share, sources: flags))
            guard bytes.count <= 8 * 1024 * 1024 else { throw Failure.oversized }
            try folder.write(bytes, named: owner)
            sentSources = flags
            lastSent = share
        }
        if !sendOnly { peerSources = nil }
        guard enabled, !sendOnly, let bytes = try folder.read(peer, maximum: 8 * 1024 * 1024) else { return nil }
        guard bytes.count <= 8 * 1024 * 1024 else { throw Failure.oversized }
        let packet = try JSONDecoder().decode(Learning.self, from: bytes)
        guard packet.version == 1 else { throw Failure.invalid }
        peerSources = packet.sources
        return packet.records.pairedLearning(include: allowed.includes)
    }

    // A successful open should only upload the small learning packet.
    // Do not download and decrypt the entire catalog every time the user
    // opens a result or invokes an abbreviation.
    func sendLearning(_ usage: SearchUsage, options: DeviceSyncOptions) throws {
        _ = try exchangeLearning(usage, options: options, force: false, sendOnly: true)
    }

    func sendHandoff(_ item: SearchItem, options: DeviceSyncOptions) throws {
        guard let allowed = mac ? options : receivedOptions,
              let offer = DeviceHandoff(item, options: allowed) else { throw Failure.invalid }
        try Task.checkCancellation()
        try folder.write(JSONEncoder().encode(offer), named: mac ? "offer-mac" : "offer-iphone")
    }

    private func receiveHandoff() throws -> DeviceHandoff? {
        guard let data = try folder.read(mac ? "offer-iphone" : "offer-mac", maximum: 8192) else { return nil }
        let offer = try JSONDecoder().decode(DeviceHandoff.self, from: data)
        return offer.isCurrent() ? offer : nil
    }

    func refresh(offer: DeviceOffer?, options: DeviceSyncOptions, usage: SearchUsage,
                 force: Bool = false, sources: Set<SharedSource>? = nil) -> Update {
        localSources = sources
        var update = Update()
        do {
            if mac {
                guard let offer else { throw Failure.invalid }
                try publish(offer, options: options, force: force)
            } else {
                switch try folder.readIndex(ifChangedSince: force ? nil : receivedRevision) {
                case .unchanged: break
                case .missing:
                    receivedRevision = nil
                    throw Failure.waiting
                case .updated(let bytes, let stamp):
                    update.received = try accept(bytes, fromCache: false)
                    receivedRevision = stamp
                }
            }
            // A damaged learning file must not stall a valid one-off offer,
            // and a missing or damaged offer must not block learning.
            update.handoff = try? receiveHandoff()
            update.checkedHandoff = true
            update.learning = try exchangeLearning(usage, options: options, force: force)
            update.peerSources = peerSources
        } catch {
            update.notice = (error as? LocalizedError)?.errorDescription ?? Failure.offline.localizedDescription
        }
        return update
    }

    func disconnect() throws {
        try SyncFolder.disconnect()
        if !mac { try? folder.clearCache("index") }
    }
}
#endif
