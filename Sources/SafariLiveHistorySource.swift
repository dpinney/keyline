#if os(macOS) || os(Linux)
import Foundation

#if os(macOS)
import Darwin
import SQLite3
#else
import Glibc
import CSQLite
#endif

struct SafariLiveHistorySource: Sendable {
    private let homeDirectory: URL?

    init(homeDirectory: URL? = nil) {
        self.homeDirectory = homeDirectory
    }

    func load() throws -> Snapshot {
        let home = try homeDirectory ?? userHomeDirectory()
        let manager = FileManager.default
        var databases = [home.appendingPathComponent("Library/Safari/History.db")]
        let profiles = home.appendingPathComponent(
            "Library/Containers/com.apple.Safari/Data/Library/Safari/Profiles", isDirectory: true
        )
        var failure: ReadError?
        do {
            let directories = try manager.contentsOfDirectory(at: profiles, includingPropertiesForKeys: nil,
                                                               options: [.skipsHiddenFiles])
            databases += directories.sorted { $0.path < $1.path }.map { $0.appendingPathComponent("History.db") }
        } catch where isMissing(error) {
            // Profiles are optional.
        } catch {
            failure = fileError(error)
        }

        let history = SafariHistorySource()
        var byURL: [String: SafariHistorySource.Record] = [:]
        var openedDatabase = false
        for database in databases {
            try Task.checkCancellation()
            do {
                guard try fileStamp(database) != nil else { continue }
                try history.merge(readDatabase(database), into: &byURL)
                openedDatabase = true
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if failure == nil { failure = fileError(error) }
            }
        }
        guard openedDatabase else { throw failure ?? ReadError.unavailable }
        return Snapshot(items: history.searchItems(from: history.mostRecent(byURL)), warning: failure)
    }

    private func userHomeDirectory() throws -> URL {
        // Foundation can return the app container home in a sandboxed macOS app.
        var record = passwd()
        var resolved: UnsafeMutablePointer<passwd>?
        let capacity = 16_384
        var buffer = [CChar](repeating: 0, count: capacity)
        let result = getpwuid_r(getuid(), &record, &buffer, capacity, &resolved)
        guard result == 0, resolved != nil, let path = record.pw_dir else { throw ReadError.unavailable }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    private func readDatabase(_ database: URL) throws -> [SafariHistorySource.Visit] {
        do {
            return try query(database, immutable: false)
        } catch let error as ReadError where error == .permissionDenied || error == .readFailed {
            // A read-only grant can prevent SQLite from creating sidecars after Safari closes.
            // Trust a standalone file only while neither sidecar exists and the file stays unchanged.
            guard let state = try? standaloneStamp(database) else { throw error }
            let visits = try query(database, immutable: true)
            if let current = try? standaloneStamp(database), current == state { return visits }
            return try query(database, immutable: false)
        }
    }

    private func standaloneStamp(_ database: URL) throws -> FileStamp? {
        let wal = URL(fileURLWithPath: database.path + "-wal")
        let sharedMemory = URL(fileURLWithPath: database.path + "-shm")
        guard try fileStamp(wal) == nil, try fileStamp(sharedMemory) == nil else { return nil }
        return try fileStamp(database)
    }

    private func fileStamp(_ url: URL) throws -> FileStamp? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let device = (attributes[.systemNumber] as? NSNumber)?.uint64Value,
                  let size = (attributes[.size] as? NSNumber)?.uint64Value,
                  let modified = attributes[.modificationDate] as? Date else { throw ReadError.readFailed }
            return FileStamp(inode: inode, device: device, size: size, modified: modified)
        } catch where isMissing(error) {
            return nil
        } catch {
            throw fileError(error)
        }
    }

    private func query(_ database: URL, immutable: Bool) throws -> [SafariHistorySource.Visit] {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        let path = immutable ? database.absoluteString + "?immutable=1" : database.path
        let opened = sqlite3_open_v2(path, &handle, immutable ? flags | SQLITE_OPEN_URI : flags, nil)
        defer { sqlite3_close(handle) }
        guard opened == SQLITE_OK else { throw sqliteError(opened, handle: handle) }
        sqlite3_busy_timeout(handle, 250)
        let pragma = sqlite3_exec(handle, "PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY;", nil, nil, nil)
        guard pragma == SQLITE_OK else { throw sqliteError(pragma, handle: handle) }

        // Safari indexes visits by (history_item, visit_time DESC). Find only the latest visit for each URL.
        let sql = """
            SELECT item.url, substr(visit.title, 1, 512), visit.visit_time
            FROM history_items AS item
            JOIN history_visits AS visit ON visit.id = (
                SELECT id FROM history_visits
                WHERE history_item = item.id
                ORDER BY visit_time DESC
                LIMIT 1
            )
            WHERE length(CAST(item.url AS BLOB)) <= 8192
              AND (item.url LIKE 'https://%' OR item.url LIKE 'http://%')
            ORDER BY visit.visit_time DESC, item.id
            LIMIT ?1
            """
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        guard prepared == SQLITE_OK else { throw sqliteError(prepared, handle: handle) }
        sqlite3_bind_int(statement, 1, Int32(SafariHistorySource.maxRows))

        var visits: [SafariHistorySource.Visit] = []
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            if visits.count.isMultiple(of: 128) { try Task.checkCancellation() }
            let seconds = sqlite3_column_double(statement, 2)
            let timestamp = Date(timeIntervalSinceReferenceDate: seconds).timeIntervalSince1970 * 1_000_000
            if let url = columnText(statement, 0), let microseconds = Int64(exactly: timestamp.rounded(.towardZero)) {
                visits.append(.init(url: url, title: columnText(statement, 1), lastVisitMicroseconds: microseconds))
            }
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw sqliteError(status, handle: handle) }
        return visits
    }

    private func columnText(_ statement: OpaquePointer?, _ index: Int32) -> String? {
        guard let bytes = sqlite3_column_text(statement, index) else { return nil }
        let value = UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, index)))
        guard !value.contains(0) else { return nil }
        return String(bytes: value, encoding: .utf8)
    }

    private func sqliteError(_ status: Int32, handle: OpaquePointer?) -> ReadError {
        if let handle, [EPERM, EACCES].contains(sqlite3_system_errno(handle)) { return .permissionDenied }
        switch status & 0xff {
        case SQLITE_PERM, SQLITE_AUTH: return .permissionDenied
        case SQLITE_BUSY, SQLITE_LOCKED: return .databaseBusy
        case SQLITE_ERROR, SQLITE_SCHEMA, SQLITE_NOTADB, SQLITE_CORRUPT: return .unsupportedSchema
        default: return .readFailed
        }
    }

    private func isMissing(_ error: Error) -> Bool {
        guard let cocoa = error as? CocoaError else { return false }
        return cocoa.code == .fileNoSuchFile || cocoa.code == .fileReadNoSuchFile
    }

    private func fileError(_ error: Error) -> ReadError {
        if let known = error as? ReadError { return known }
        if let cocoa = error as? CocoaError, cocoa.code == .fileReadNoPermission { return .permissionDenied }
        return .readFailed
    }

    private struct FileStamp: Equatable {
        let inode: UInt64
        let device: UInt64
        let size: UInt64
        let modified: Date
    }

    struct Snapshot {
        let items: [SearchItem]
        let warning: ReadError?
    }

    enum ReadError: LocalizedError, Equatable {
        case permissionDenied, unavailable, unsupportedSchema, databaseBusy, readFailed

        var errorDescription: String? {
            switch self {
            case .permissionDenied:
                "Allow Keyline to read Safari history in System Settings → Privacy & Security → Full Disk Access."
            case .unavailable:
                "Safari hasn’t created a history database for this user yet."
            case .unsupportedSchema:
                "Keyline couldn’t read this version of Safari’s history database."
            case .databaseBusy:
                "Safari is updating its history. Keyline will retry."
            case .readFailed:
                "Keyline couldn’t read the Safari history database."
            }
        }
    }
}
#endif
