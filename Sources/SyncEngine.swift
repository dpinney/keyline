// A device only writes its own manifest. Folder providers may deliver these in
// any order. The observed clock retains deletion knowledge even after every
// value has been removed. Nothing depends on device clocks being synchronized.
#if canImport(CryptoKit)
import CryptoKit
import Foundation

struct SyncReplica {
    enum Scope: String, Codable, Sendable {
        case history, snippets, launcher

        var maxRows: Int {
            switch self { case .history: 500; case .snippets: 5000; case .launcher: 10000 }
        }
        var maxBytes: Int {
            switch self { case .history: 90_000_000; case .snippets, .launcher: 8_000_000 }
        }
    }

    enum Issue: Error { case capacity, corrupted, incomplete, conflict, unrecognized, changed }

    struct Revision: Codable, Equatable, Hashable, Sendable {
        let author: UUID
        let counter: Int
    }

    struct Row: Codable, Equatable, Sendable {
        let revision: Revision
        let digest: String
        let expiry: Date?
    }

    struct State: Codable, Equatable, Sendable {
        let library: UUID
        let scope: Scope
        var clock = [String: Int]()
        var rows = [String: Row]()

        mutating func write(_ digest: String, for key: String, by author: UUID, expiry: Date? = nil) throws {
            let counter = clock[author.uuidString, default: 0]
            guard counter < Int.max - 1 else { throw Issue.corrupted }
            clock[author.uuidString] = counter + 1
            rows[key] = Row(revision: Revision(author: author, counter: counter + 1), digest: digest, expiry: expiry)
        }

        func observed(_ revision: Revision) -> Bool {
            clock[revision.author.uuidString, default: 0] >= revision.counter
        }

        func validate(library: UUID, scope: Scope) throws {
            guard self.library == library, self.scope == scope, clock.count <= 128,
                  clock.allSatisfy({ UUID(uuidString: $0.key)?.uuidString == $0.key && $0.value > 0 && $0.value < Int.max }),
                  rows.count <= scope.maxRows,
                  Set(rows.values.map(\.revision)).count == rows.count,
                  rows.allSatisfy({ key, row in
                      SyncReplica.isDigest(key) && SyncReplica.isDigest(row.digest)
                        && row.revision.counter > 0 && observed(row.revision)
                        && (row.expiry == nil || (scope == .history && row.expiry?.timeIntervalSince1970.isFinite == true))
                  }) else { throw Issue.corrupted }
        }
    }

    private struct Document: Codable {
        let format: Int
        let author: UUID
        let state: State
        // History can be 64 MB. Its payloads are written separately, once per
        // distinct value. Small catalogs stay in a single coordinated file.
        let inline: [String: Data]
    }

    struct Output: Sendable {
        let state: State
        let values: [String: Data]
        let collisions: Int
        let changed: Bool
    }

    private static let hex = Array("0123456789abcdef".utf8)

    static func digest(_ data: Data) -> String {
        var output = [UInt8]()
        output.reserveCapacity(64)
        for byte in SHA256.hash(data: data) {
            output.append(hex[Int(byte >> 4)])
            output.append(hex[Int(byte & 15)])
        }
        return String(decoding: output, as: UTF8.self)
    }

    static func key(_ name: String) -> String { digest(Data(name.utf8)) }

    private static func isDigest(_ name: String) -> Bool {
        name.utf8.count == 64 && name.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    // Deterministically name the second copy so two disconnected peers keep
    // only one conflict copy when they independently reconcile the same edits.
    static func copyID(key: String, digest: String) -> UUID {
        let bytes = Array(SHA256.hash(data: Data((key + digest).utf8)))
        return UUID(uuid: (bytes[0],bytes[1],bytes[2],bytes[3],bytes[4],bytes[5],(bytes[6] & 15) | 64,bytes[7],
                           (bytes[8] & 63) | 128,bytes[9],bytes[10],bytes[11],bytes[12],bytes[13],bytes[14],bytes[15]))
    }

    /// A row is deleted if a peer has seen that revision and no longer has it.
    /// A concurrent edit carries a new revision unseen by the deleting peer.
    /// Only explicit competing edits need conflict copies. Identical edits converge.
    static func reconcile(_ states: [State], now: Date) throws -> (State, [(String, Row)]) {
        guard let first = states.first else { throw Issue.corrupted }
        var result = State(library: first.library, scope: first.scope)
        var live = [String: [String: Row]]()
        var known = [Revision: (String, Row)]()
        for state in states {
            try state.validate(library: first.library, scope: first.scope)
            for (author, n) in state.clock { result.clock[author] = max(result.clock[author, default: 0], n) }
            for (key, row) in state.rows {
                if let other = known[row.revision] {
                    guard other.0 == key && other.1 == row else { throw Issue.conflict }
                    continue
                }
                known[row.revision] = (key, row)
                guard row.expiry.map({ $0 > now }) ?? true else { continue }
                guard !states.contains(where: {
                    $0.observed(row.revision) && $0.rows[key]?.revision != row.revision
                }) else { continue }
                if let duplicate = live[key]?[row.digest],
                   duplicate.revision.author.uuidString < row.revision.author.uuidString { continue }
                live[key, default: [:]][row.digest] = row
            }
        }
        var copies = [(String, Row)]()
        for key in live.keys.sorted() {
            let matches = live[key, default: [:]].values.sorted { $0.digest < $1.digest }
            result.rows[key] = matches.first
            copies.append(contentsOf: matches.dropFirst().map { (key, $0) })
        }
        guard result.rows.count <= first.scope.maxRows, result.clock.count <= 128 else { throw Issue.capacity }
        return (result, copies)
    }

    private static func readFile(_ url: URL, limit: Int) throws -> Data {
        guard NSFileVersion.unresolvedConflictVersionsOfItem(at: url)?.isEmpty != false else { throw Issue.conflict }
        let flags = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard flags.isRegularFile == true, flags.isSymbolicLink != true,
              let count = flags.fileSize, count > 0, count <= limit else { throw Issue.corrupted }
        let data = try Data(contentsOf: url)
        guard data.count == count else { throw Issue.incomplete }
        return data
    }

    static func requireFolder(_ folder: URL) throws {
        let flags = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard flags.isDirectory == true, flags.isSymbolicLink != true else { throw Issue.unrecognized }
    }

    // Called inside a coordinated write to the shared directory. Never regard
    // an unreadable, unmaterialized or incomplete collection as an empty one.
    static func exchange(in folder: URL, library: UUID, scope: Scope, device: UUID,
                         local: [String: Data], prior: State?, now: Date = Date(),
                         expiry: (Data) throws -> Date? = { _ in nil },
                         validate: (String, Data) throws -> Void,
                         clone: (UUID, Data) throws -> Data? = { _,_ in nil },
                         preflight: ([String: Data]) throws -> Void = { _ in }) throws -> Output {
        try requireFolder(folder)
        let files = FileManager.default
        let prefix = "Keyline " + scope.rawValue + " "
        let suffix = ".plist"
        let own = folder.appendingPathComponent(prefix + device.uuidString + suffix)
        let contents = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let urls = contents.filter { $0.lastPathComponent.hasPrefix(prefix) && $0.lastPathComponent.hasSuffix(suffix) }
        guard urls.count < 32 || (urls.count == 32 && urls.contains(where: { $0.lastPathComponent == own.lastPathComponent }))
        else { throw Issue.capacity }
        var peers = [State]()
        var previous: State?
        var payloads = [String: Data]()
        var bytes = 0
        let decoder = PropertyListDecoder()
        for url in urls {
            let name = url.lastPathComponent
            guard let id = UUID(uuidString: String(name.dropFirst(prefix.count).dropLast(suffix.count))),
                  name == prefix + id.uuidString + suffix else { throw Issue.conflict }
            let data = try readFile(url, limit: 15_000_000)
            bytes += data.count
            guard bytes <= 80_000_000 else { throw Issue.capacity }
            let other = try decoder.decode(Document.self, from: data)
            guard other.format == 1, other.author == id else { throw Issue.unrecognized }
            try other.state.validate(library: library, scope: scope)
            let expected = scope == .history ? [] : Set(other.state.rows.values.map(\.digest))
            guard Set(other.inline.keys) == expected else { throw Issue.corrupted }
            for (hash, value) in other.inline {
                if let existing = payloads[hash] {
                    guard existing == value else { throw Issue.corrupted }
                } else {
                    guard digest(value) == hash else { throw Issue.corrupted }
                    payloads[hash] = value
                }
            }
            if id == device { previous = other.state }
            peers.append(other.state)
        }
        if let prior {
            try prior.validate(library: library, scope: scope)
            guard let previous, prior.clock.allSatisfy({ previous.clock[$0.key, default: 0] >= $0.value }) else {
                throw Issue.incomplete
            }
        }
        var next = prior ?? State(library: library, scope: scope)
        next.rows = next.rows.filter { local[$0.key] != nil }
        var hashes = [String: String]()
        for (key,value) in local {
            let hash = digest(value)
            hashes[key] = hash
            payloads[hash] = value
        }
        // Do not reuse a counter after a crash between upload and local apply.
        // A larger clock must not acknowledge unrelated rows until merged.
        var counter = peers.map { $0.clock[device.uuidString, default: 0] }.max() ?? 0
        counter = max(counter, next.clock[device.uuidString, default: 0])
        for key in local.keys.sorted() {
            guard let hash = hashes[key], let payload = local[key], next.rows[key]?.digest != hash else { continue }
            try validate(key, payload)
            next.clock[device.uuidString] = counter
            try next.write(hash, for: key, by: device, expiry: expiry(payload))
            counter += 1
        }
        // A previous interrupted write may already contain rows by this device.
        // Keep those unrelated revisions in contention even when the counter advances.
        if let previous, next.clock[device.uuidString, default: 0] >= previous.clock[device.uuidString, default: 0] {
            for (key,row) in previous.rows where row.revision.author == device && next.rows[key] == nil &&
                prior?.observed(row.revision) != true {
                next.rows[key] = row
            }
        }
        let (reconciled, conflicts) = try reconcile(peers + [next], now: now)
        var merged = reconciled
        let known = Set(peers.flatMap { $0.rows.values.map(\.digest) })
        func blob(_ hash: String) -> URL { folder.appendingPathComponent("Clip " + hash + ".data") }
        func resolve(_ row: Row) throws -> Data {
            if let value = payloads[row.digest] { return value }
            guard scope == .history else { throw Issue.incomplete }
            let value = try readFile(blob(row.digest), limit: 18_000_000)
            guard digest(value) == row.digest else { throw Issue.corrupted }
            return value
        }
        var result = [String: Data]()
        var total = 0
        for (key,row) in merged.rows {
            let value = try resolve(row)
            try validate(key,value)
            total += value.count
            guard total <= scope.maxBytes else { throw Issue.capacity }
            result[key] = value
        }
        for (key,row) in conflicts {
            let original = try resolve(row)
            try validate(key,original)
            let id = copyID(key: key, digest: row.digest)
            guard let copy = try clone(id, original) else { continue }
            let target = Self.key(id.uuidString)
            if let existing = result[target] {
                guard existing == copy else { throw Issue.conflict }
                continue
            }
            try validate(target,copy)
            total += copy.count
            guard total <= scope.maxBytes, merged.rows.count < scope.maxRows else { throw Issue.capacity }
            result[target] = copy
            try merged.write(digest(copy), for: target, by: device, expiry: row.expiry)
        }
        try merged.validate(library: library, scope: scope)
        try preflight(result)
        let changed = merged != previous
        if changed {
            var inline = [String: Data]()
            for (key,row) in merged.rows {
                guard let content = result[key] else { throw Issue.corrupted }
                if scope == .history {
                    let url = blob(row.digest)
                    if !files.fileExists(atPath: url.path) {
                        try content.write(to: url, options: .atomic)
                    } else if !known.contains(row.digest) {
                        // A provider may have delivered a payload ahead of its
                        // manifest. Never overwrite an unrelated file or symlink.
                        guard try readFile(url, limit: 18_000_000) == content else { throw Issue.conflict }
                    }
                } else { inline[row.digest] = content }
            }
            let document = Document(format: 1, author: device, state: merged, inline: inline)
            let encoded = try PropertyListEncoder().encode(document)
            guard encoded.count <= 15_000_000 else { throw Issue.capacity }
            try encoded.write(to: own, options: .atomic)
        }
        if scope == .history {
            // Remove only recognized, previously indexed payloads. No directory
            // sweep. A file from another device may have arrived before its index.
            let remaining = Set(merged.rows.values.map(\.digest))
            for hash in known.subtracting(remaining) where files.fileExists(atPath: blob(hash).path) {
                let url = blob(hash)
                if let data = try? readFile(url, limit: 18_000_000), digest(data) == hash {
                    try files.removeItem(at: url)
                }
            }
        }
        return Output(state: merged, values: result, collisions: conflicts.count, changed: changed)
    }
}

extension SyncReplica {
    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func history(_ clips: [HistoryClip], days: Int, folder: URL, library: UUID,
                        device: UUID, prior: State?, now: Date = Date()) throws -> (Output, [HistoryClip]) {
        let decoder = JSONDecoder()
        var local = [String: Data]()
        for clip in clips where !clip.protected && clip.kind != .file && clip.expiration(days: days) > now {
            local[key(clip.id.uuidString)] = try encode(clip)
        }
        let output = try exchange(in: folder, library: library, scope: .history, device: device, local: local,
                                  prior: prior, now: now, expiry: {
            try decoder.decode(HistoryClip.self, from: $0).expiration(days: days)
        }, validate: { name, data in
            let item = try decoder.decode(HistoryClip.self, from: data)
            guard !item.protected, item.kind != .file, item.valid, key(item.id.uuidString) == name else {
                throw Issue.corrupted
            }
        }, clone: { id, data in
            var copy = try decoder.decode(HistoryClip.self, from: data)
            copy.id = id
            return try encode(copy)
        })
        let clips = try output.values.values.map { try decoder.decode(HistoryClip.self, from: $0) }
        return (output, clips.filter { $0.expiration(days: days) > now })
    }
}

// Synchronize explicit choices. An unset suggestion preference uses the default
// on a new device, so joining the library cannot re-enable a disabled setting.
struct SharedLauncher: Equatable, Sendable {
    var assignments = [String: String]()
    var favorites = Set<String>()
    var suggestions = true

    init(usage: SearchUsage, suggestions: Bool) {
        assignments = usage.sharedAssignments
        favorites = usage.sharedFavorites
        self.suggestions = suggestions
    }

    private enum Entry: Codable {
        case assignment(String, String)
        case favorite(String)
        case disableSuggestions

        func key() throws -> String {
            switch self {
            case .favorite(let id):
                guard id.utf8.count <= 4096, SearchSource.recognizes(id),
                      SearchInput.allowsExplicitText(id) else { throw SyncReplica.Issue.corrupted }
                return SyncReplica.key("favorite/" + id)
            case .assignment(let abbreviation, let id):
                guard SearchUsage.validSharedAssignment(abbreviation, id: id) else { throw SyncReplica.Issue.corrupted }
                return SyncReplica.key("assignment/" + abbreviation)
            case .disableSuggestions: return SyncReplica.key("disableSuggestions")
            }
        }
    }

    func exchange(in folder: URL, library: UUID, device: UUID, prior: SyncReplica.State?) throws
        -> (SyncReplica.Output, SharedLauncher) {
        let decoder = JSONDecoder()
        var entries = assignments.map { Entry.assignment($0.key, $0.value) } + favorites.map(Entry.favorite)
        if !suggestions { entries.append(.disableSuggestions) }
        var local = [String: Data]()
        for entry in entries { local[try entry.key()] = try SyncReplica.encode(entry) }
        let output = try SyncReplica.exchange(in: folder, library: library, scope: .launcher, device: device,
                                              local: local, prior: prior, validate: { name, data in
            guard try decoder.decode(Entry.self, from: data).key() == name else { throw SyncReplica.Issue.corrupted }
        })
        var merged = SharedLauncher(usage: SearchUsage(), suggestions: true)
        for data in output.values.values {
            switch try decoder.decode(Entry.self, from: data) {
            case .assignment(let name, let id): merged.assignments[name] = id
            case .favorite(let id): merged.favorites.insert(id)
            case .disableSuggestions: merged.suggestions = false
            }
        }
        return (output, merged)
    }
}
#endif
