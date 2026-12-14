#if os(macOS)
import CryptoKit
import Foundation
import SQLite3

/// Read only the user's local Mail metadata. Each query owns a short-lived,
/// read-only connection so it never holds a snapshot between keystrokes.
struct AppleMailSource: Sendable {
    static let indexLimit = 25_000
    private let root: URL
    private let limit: Int

    init(homeDirectory: URL = FolderCatalog.accountHome, limit: Int = indexLimit) {
        self.root = homeDirectory.appendingPathComponent("Library/Mail", isDirectory: true)
        self.limit = max(1, min(limit, Self.indexLimit))
    }

    enum Failure: LocalizedError {
        case permission, unavailable, incompatible, busy, interrupted, unreadable, noLink

        var errorDescription: String? {
            switch self {
            case .permission: "Allow Keyline to read Apple Mail in System Settings, then quit and reopen Keyline."
            case .unavailable: "No local Mail index yet. Open Mail, let your accounts sync, then refresh."
            case .incompatible: "Keyline doesn’t recognize this version of Apple Mail’s index."
            case .busy: "Mail is updating its index. Keyline will retry."
            case .interrupted: "Mail search took too long. Try a more specific query."
            case .unreadable: "Couldn’t read Apple Mail. Check access and refresh."
            case .noLink: "Mail hasn’t provided a usable message link. Download this message in Mail and refresh."
            }
        }
    }

    struct Snapshot: Sendable {
        let items: [SearchItem]
        let hasOlder: Bool
        let stamp: Stamp
    }

    struct Stamp: Equatable, Sendable {
        struct File: Equatable, Sendable {
            let inode: UInt64
            let size: UInt64
            let modified: Date
        }
        let path: URL
        let main: File
        let wal: File?
        let journal: File?
    }

    func load() throws -> Snapshot {
        try load(stamp: currentStamp())
    }

    func load(stamp: Stamp) throws -> Snapshot {
        let rows = try read(stamp, request: .recent(limit + 1))
        return Snapshot(items: Array(rows.items.prefix(limit)), hasOlder: rows.count > limit, stamp: stamp)
    }

    /// Search the entire local index for a literal substring, including
    /// messages older than the in-memory set. Don't fetch preview text.
    func matches(_ query: String, fullText: Bool) throws -> [SearchItem] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 1024, !text.utf8.contains(0) else { return [] }
        return try read(currentStamp(), request: .find(text, fullText)).items
    }

    func savedItem(rowID: Int64, id: String) throws -> SearchItem? {
        let row = try read(currentStamp(), request: .row(rowID)).items.first
        return row?.id == id ? row : nil
    }

    // Older versions don't store the RFC Message-ID in SQLite. Resolve only
    // the selected row's header, after checking Mail hasn't reused its row ID.
    func link(for item: SearchItem) throws -> URL {
        guard item.id.hasPrefix("mail:local:"), let rowID = item.mailRowID else { throw Failure.noLink }
        if let link = item.url, MailMessageLink.isValid(link) { return link }
        let stamp = try currentStamp()
        let row = try read(stamp, request: .row(rowID))
        guard row.items.first?.id == item.id, let mailbox = row.mailbox,
              let link = try AppleMailMessage.link(
                versionFolder: stamp.path.deletingLastPathComponent().deletingLastPathComponent(),
                mailbox: mailbox, rowID: rowID, subject: item.title
              ) else { throw Failure.noLink }
        return link
    }

    func currentStamp() throws -> Stamp {
        do {
            let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            let versions = folders.compactMap { folder -> Int? in
                let name = folder.lastPathComponent
                guard let n = Int(name.dropFirst()), n > 0, name == "V\(n)" else { return nil }
                return n
            }
            for version in versions.sorted(by: >) {
                let url = root.appendingPathComponent("V\(version)/MailData/Envelope Index")
                guard let main = try statFile(url) else { continue }
                guard url.resolvingSymlinksInPath() == root.resolvingSymlinksInPath()
                    .appendingPathComponent("V\(version)/MailData/Envelope Index") else { throw Failure.unreadable }
                return Stamp(path: url, main: main, wal: try statFile(URL(fileURLWithPath: url.path + "-wal")),
                             journal: try statFile(URL(fileURLWithPath: url.path + "-journal")))
            }
            throw Failure.unavailable
        } catch let error as Failure { throw error }
        catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
            throw Failure.unavailable
        } catch let error as CocoaError where error.code == .fileReadNoPermission {
            throw Failure.permission
        } catch {
            let code = ((error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError)?.code
            if code == Int(EACCES) || code == Int(EPERM) { throw Failure.permission }
            throw Failure.unreadable
        }
    }

    private func statFile(_ path: URL) throws -> Stamp.File? {
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: path.path)
            guard attrs[.type] as? FileAttributeType == .typeRegular,
                  let inode = attrs[.systemFileNumber] as? NSNumber,
                  let size = attrs[.size] as? NSNumber,
                  let modified = attrs[.modificationDate] as? Date else { throw Failure.unreadable }
            return Stamp.File(inode: inode.uint64Value, size: size.uint64Value, modified: modified)
        } catch let error as CocoaError where [.fileNoSuchFile, .fileReadNoSuchFile].contains(error.code) {
            return nil
        }
    }

    private enum Request {
        case recent(Int), find(String, Bool), row(Int64)
    }

    private struct Rows {
        var count = 0
        var items: [SearchItem] = []
        var mailbox: String?
    }

    private func read(_ stamp: Stamp, request: Request) throws -> Rows {
        do {
            return try query(stamp.path, request: request, standalone: false)
        } catch let failure as Failure where failure == .unreadable || failure == .permission {
            // WAL-mode databases may be closed without sidecars. Only retry
            // as immutable if there are no outstanding writes or shared state.
            guard stamp.wal == nil, stamp.journal == nil,
                  try statFile(URL(fileURLWithPath: stamp.path.path + "-shm")) == nil,
                  try currentStamp() == stamp else { throw failure }
            let result = try query(stamp.path, request: request, standalone: true)
            guard try currentStamp() == stamp else { throw Failure.busy }
            return result
        }
    }

    private func query(_ file: URL, request: Request, standalone: Bool) throws -> Rows {
        try Task.checkCancellation()
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        let path = standalone ? file.absoluteString + "?immutable=1" : file.path
        let opened = sqlite3_open_v2(path, &db, standalone ? flags | SQLITE_OPEN_URI : flags, nil)
        defer { sqlite3_close(db) }
        func check(_ status: Int32) throws {
            guard status != SQLITE_OK else { return }
            try Task.checkCancellation()
            if let db, [EACCES, EPERM].contains(sqlite3_system_errno(db)) { throw Failure.permission }
            switch status & 255 {
            case SQLITE_AUTH, SQLITE_PERM: throw Failure.permission
            case SQLITE_LOCKED, SQLITE_BUSY: throw Failure.busy
            case SQLITE_INTERRUPT: throw Failure.interrupted
            case SQLITE_ERROR, SQLITE_SCHEMA, SQLITE_NOTADB, SQLITE_CORRUPT: throw Failure.incompatible
            default: throw Failure.unreadable
            }
        }
        try check(opened)
        sqlite3_busy_timeout(db, 250)
        try check(sqlite3_exec(db, "PRAGMA query_only=ON; PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY;", nil, nil, nil))
        let deadline = DispatchTime.now().uptimeNanoseconds + 8_000_000_000
        return try withUnsafePointer(to: deadline) { pointer in
            sqlite3_progress_handler(db, 4096, { raw in
                guard let raw else { return 1 }
                let end = raw.assumingMemoryBound(to: UInt64.self).pointee
                return Task.isCancelled || DispatchTime.now().uptimeNanoseconds > end ? 1 : 0
            }, UnsafeMutableRawPointer(mutating: pointer))
            defer { sqlite3_progress_handler(db, 0, nil, nil) }
            // Mail's schema is private. Only use known column names, never
            // interpret an integer message_id as an RFC header or a URL.
            func has(_ table: String, _ column: String) -> Bool {
                sqlite3_table_column_metadata(db, nil, table, column, nil, nil, nil, nil, nil) == SQLITE_OK
            }
            guard has("messages", "subject"), has("messages", "deleted"), has("subjects", "subject"),
                  has("messages", "date_received") else { throw Failure.incompatible }
            let prefix = has("messages", "subject_prefix") ? "m.subject_prefix" : "NULL"
            let sender = has("messages", "sender") && has("addresses", "address")
            let box = has("messages", "mailbox") && has("mailboxes", "url")
            let address = sender ? "a.address" : "NULL"
            let name = sender && has("addresses", "comment") ? "a.comment" : "NULL"
            let boxURL = box ? "b.url" : "NULL"
            var joins = " JOIN subjects s ON s.ROWID=m.subject"
            if sender { joins += " LEFT JOIN addresses a ON a.ROWID=m.sender" }
            if box { joins += " LEFT JOIN mailboxes b ON b.ROWID=m.mailbox" }
            var headers: [String] = []
            if has("messages", "global_message_id"), has("message_global_data", "message_id_header") {
                joins += " LEFT JOIN message_global_data g ON g.ROWID=m.global_message_id"
                headers.append("g.message_id_header")
            }
            if has("messages", "message_id_header") { headers.append("m.message_id_header") }
            if has("messages", "message_id") { headers.append("CASE WHEN typeof(m.message_id)='text' THEN m.message_id END") }
            let header = headers.isEmpty ? "NULL" : "coalesce(" + (headers + ["NULL"]).joined(separator: ",") + ")"
            var condition = "m.deleted=0"
            let count: Int
            switch request {
            case .recent(let cap): count = cap
            case .row: condition += " AND m.ROWID=?1"; count = 1
            case .find(_, let full):
                var fields = ["ltrim(trim(ifnull(\(prefix),'')) || ' ' || s.subject)"]
                if full {
                    if sender { fields += [address, name] }
                    if has("messages", "summary"), has("summaries", "summary") {
                        joins += " LEFT JOIN summaries p ON p.ROWID=m.summary"
                        fields.append("p.summary")
                    }
                }
                condition += " AND (" + fields.map { "instr(lower(\($0)), lower(?1))>0" }.joined(separator: " OR ") + ")"
                count = 96
            }
            let sql = """
                SELECT m.ROWID, substr(\(prefix),1,100), substr(s.subject,1,500),
                    substr(\(name),1,200), substr(\(address),1,320), m.date_received,
                    substr(\(header),1,514), substr(\(boxURL),1,2048)
                FROM messages m \(joins) WHERE \(condition)
                ORDER BY m.date_received DESC, m.ROWID DESC LIMIT \(count)
                """
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            try check(sqlite3_prepare_v2(db, sql, -1, &statement, nil))
            switch request {
            case .find(let term, _):
                try check(sqlite3_bind_text(statement, 1, term, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)))
            case .row(let id): try check(sqlite3_bind_int64(statement, 1, id))
            case .recent: break
            }
            func string(_ column: Int32) -> String {
                guard let bytes = sqlite3_column_text(statement, column) else { return "" }
                let value = UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, column)))
                guard !value.contains(0) else { return "" }
                return String(bytes: value, encoding: .utf8) ?? ""
            }
            let date = DateFormatter()
            date.dateStyle = .medium
            date.timeStyle = .short
            var found = Rows()
            var seen = Set<String>()
            var status = sqlite3_step(statement)
            while status == SQLITE_ROW {
                if found.count.isMultiple(of: 128) { try Task.checkCancellation() }
                found.count += 1
                let rowID = sqlite3_column_int64(statement, 0)
                let prefix = string(1).trimmingCharacters(in: .whitespacesAndNewlines)
                let title = [prefix, string(2)].filter { !$0.isEmpty }.joined(separator: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let name = string(3), address = string(4)
                let timestamp = sqlite3_column_int64(statement, 5)
                let rawID = string(6).trimmingCharacters(in: .whitespacesAndNewlines)
                let link = rawID.isEmpty ? nil : MailMessageLink.url(for: rawID.hasPrefix("<") ? rawID : "<\(rawID)>")
                let identity = link?.absoluteString ?? "\(rowID)\0\(timestamp)\0\(address)\0\(title)\0\(string(7))"
                let digest = Data(SHA256.hash(data: Data(identity.utf8))).base64EncodedString()
                if seen.insert(digest).inserted {
                    let sender = name.isEmpty ? address : name
                    let when = timestamp > 0 && timestamp < 253402300800
                        ? date.string(from: Date(timeIntervalSince1970: Double(timestamp))) : ""
                    let detail = [sender, when].filter { !$0.isEmpty }.joined(separator: " · ")
                    found.items.append(SearchItem(id: "mail:local:" + digest, title: title.isEmpty ? "(No subject)" : title,
                        detail: detail.isEmpty ? "Apple Mail" : detail, url: link, source: .mail, icon: "envelope",
                        mailRowID: rowID))
                    if case .row = request { found.mailbox = string(7) }
                }
                status = sqlite3_step(statement)
            }
            if status != SQLITE_DONE { try check(status) }
            return found
        }
    }
}
#endif
