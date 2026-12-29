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
    var learning = true

    // Older peers expect these fields, including when no local data is shared.
    private enum CodingKeys: String, CodingKey { case learning, bookmarks, history, shortcuts }

    init(learning: Bool = true) { self.learning = learning }

    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        learning = try data.decode(Bool.self, forKey: .learning)
    }

    func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: CodingKeys.self)
        try data.encode(learning, forKey: .learning)
        for key in [CodingKeys.bookmarks, .history, .shortcuts] { try data.encode(false, forKey: key) }
    }
}

// Only capability flags travel with encrypted learning, never account
// names, grant identifiers or contents. Older peers ignore this field.
enum SharedSource: String, CaseIterable, Codable, Sendable {
    case files = "Files", drive = "Google Drive", fastmail = "Fastmail", mail = "iCloud Mail"
    case calendar = "Calendar", people = "Contacts", reminders = "Reminders"
}

/// Retain the v1 sync envelope for interoperability. Even when an older Mac
/// supplies a catalog, decode and cache only its timestamp and preferences.
struct ReceivedIndex: Codable, Sendable {
    let version: Int
    let updated: Date
    let options: DeviceSyncOptions

    private enum CodingKeys: String, CodingKey { case version, updated, options, bookmarks, history, shortcuts }

    init(options: DeviceSyncOptions) {
        version = 1
        updated = .now
        self.options = options
    }

    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        version = try data.decode(Int.self, forKey: .version)
        guard version == 1 else { throw DeviceExchange.Failure.invalid }
        updated = try data.decode(Date.self, forKey: .updated)
        options = try data.decode(DeviceSyncOptions.self, forKey: .options)
    }

    func encode(to encoder: Encoder) throws {
        var data = encoder.container(keyedBy: CodingKeys.self)
        try data.encode(version, forKey: .version)
        try data.encode(updated, forKey: .updated)
        try data.encode(options, forKey: .options)
        for key in [CodingKeys.bookmarks, .history, .shortcuts] { try data.encode([String](), forKey: key) }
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
            case .oversized: "The shared preferences are too large to sync."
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
        let index = try JSONDecoder().decode(ReceivedIndex.self, from: data)
        if !fromCache { try folder.writeCache(JSONEncoder().encode(index), named: "index") }
        receivedOptions = index.options
        receivedDigest = digest
        return index
    }

    private func publish(_ options: DeviceSyncOptions, force: Bool) throws {
        guard force || publishedOptions != options else { return }
        try folder.write(JSONEncoder().encode(ReceivedIndex(options: options)), named: "index")
        publishedOptions = options
    }

    private func exchangeLearning(_ local: SearchUsage, options: DeviceSyncOptions,
                                  force: Bool, sendOnly: Bool = false) throws -> SearchUsage? {
        let owner = mac ? "learning-mac" : "learning-iphone"
        let peer = mac ? "learning-iphone" : "learning-mac"
        // Both sides must opt into learning.
        let allowed = mac ? options : receivedOptions
        guard let allowed else { return nil }
        let enabled = options.learning && allowed.learning
        let share = enabled ? local.pairedLearning { _ in true } : SearchUsage()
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
        return packet.records.pairedLearning { _ in true }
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
        return offer.isCurrent() && ![.bookmark, .safari, .apps, .shortcuts].contains(offer.source) ? offer : nil
    }

    func refresh(options: DeviceSyncOptions, usage: SearchUsage,
                 force: Bool = false, sources: Set<SharedSource>? = nil) -> Update {
        localSources = sources
        var update = Update()
        do {
            if mac {
                try publish(options, force: force)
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
