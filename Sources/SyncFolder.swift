#if os(macOS) || os(iOS)
import CryptoKit
import Darwin
import Foundation
import Security

/// A single device pairing. Only ciphertext crosses the folder boundary.
/// Invoke off the main thread. A file provider may need time to grant access.
struct SyncFolder: Sendable {
    private static let directory = "Keyline Sync"
    private static let marker = "pairing.keyline"
    static let maximumBytes = 64 * 1_024 * 1_024

    private struct Pair: Codable, Sendable {
        let id: UUID
        let secret: Data
        let name: String
        let bookmark: Data
    }

    private let pair: Pair
    private var fixture: (root: URL, cache: URL)?
    var name: String { pair.name }
    var key: String { Self.encode(pair.secret) }

    static func makeKey() throws -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { encode(Data($0)) }
    }

    private static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func isPairingCode(_ text: String) -> Bool { decodedCode(text) != nil }

    private static func decodedCode(_ key: String) -> Data? {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count == 43,
              let secret = Data(base64Encoded: trimmed.replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/") + "="),
              secret.count == 32, encode(secret) == trimmed else { return nil }
        return secret
    }

    static func connect(url: URL, key: String, createIfMissing: Bool = true) throws -> SyncFolder {
        try pairFolder(url, key: key, create: createIfMissing, cache: nil, persist: save)
    }

    // Tests use the real provider/crypto code without touching the user's credentials.
    static func ephemeral(url: URL, key: String, cacheDirectory: URL,
                          createIfMissing: Bool = true, finalize: () throws -> Void = {}) throws -> SyncFolder {
        try pairFolder(url, key: key, create: createIfMissing, cache: cacheDirectory) { _ in try finalize() }
    }

    private static func pairFolder(_ root: URL, key: String, create: Bool, cache: URL?,
                                   persist: (Pair) throws -> Void) throws -> SyncFolder {
        guard let secret = decodedCode(key) else { throw Failure.invalidCode }
        guard root.isFileURL else { throw Failure.folder }
        let access = root.startAccessingSecurityScopedResource()
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        let bookmark = try cache == nil ? makeBookmark(root) : Data()
        return try Directory.access(root: root, child: directory, create: create) { dir, created in
            // Only the device that created the subdirectory can establish a new pairing.
            // Never treat a missing or undownloaded marker in an existing directory as blank.
            let markerData: Data? = try created ? seal(Data(UUID().uuidString.utf8), secret: secret, context: marker) : nil
            do {
                if let markerData { try dir.write(markerData, to: marker) }
                let id = try checkMarker(in: dir, secret: secret)
                let pair = Pair(id: id, secret: secret, name: root.lastPathComponent, bookmark: bookmark)
                try Task.checkCancellation()
                try persist(pair)
                return SyncFolder(pair: pair, fixture: cache.map { (root, $0) })
            } catch {
                // Denied Keychain access must not leave an unusable pairing behind.
                // Roll back only this attempt's marker, never an existing or replaced one.
                if let markerData { try? dir.rollback(marker, matching: markerData) }
                throw error
            }
        }
    }

    private static func checkMarker(in dir: Directory, secret: Data) throws -> UUID {
        guard let bytes = try dir.read(marker, maximum: 256) else { throw Failure.missing }
        let raw = try unseal(bytes, secret: secret, context: marker)
        guard let id = UUID(uuidString: String(decoding: raw, as: UTF8.self)) else { throw Failure.invalidData }
        return id
    }

    struct IndexRevision: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let bytes: off_t
        let modified: time_t
        let modifiedNanos: Int
        let changed: time_t
        let changedNanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            bytes = info.st_size
            modified = info.st_mtimespec.tv_sec
            modifiedNanos = info.st_mtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changedNanos = info.st_ctimespec.tv_nsec
        }
    }

    enum IndexRead: Sendable {
        case unchanged, missing, updated(Data, IndexRevision?)
    }

    // Large shared indexes rarely change. Check the pairing as usual and
    // avoid reading the file when we still have the last verified version.
    // A manual refresh always calls this with nil.
    func readIndex(ifChangedSince previous: IndexRevision?) throws -> IndexRead {
        let filename = try file("index")
        return try access(local: false) { directory in
            let stamp = try directory.metadata(filename).map(IndexRevision.init)
            if let stamp, stamp == previous { return .unchanged }
            guard let bytes = try load(filename, from: directory, local: false, maximum: Self.maximumBytes)
            else { return .missing }
            return .updated(bytes, stamp)
        }
    }

    func read(_ name: String, maximum: Int = SyncFolder.maximumBytes) throws -> Data? {
        try fetch(name, local: false, maximum: maximum)
    }
    func write(_ data: Data, named name: String) throws { try put(data, name: name, local: false) }
    func readCache(_ name: String) throws -> Data? { try fetch(name, local: true) }
    func writeCache(_ data: Data, named name: String) throws { try put(data, name: name, local: true) }

    func clearCache(_ name: String) throws {
        let filename = try file(name)
        try access(local: true) { try $0.remove(filename) }
    }

    private func file(_ name: String) throws -> String {
        let allowed = "abcdefghijklmnopqrstuvwxyz0123456789-".utf8
        guard (1...64).contains(name.utf8.count), name != "pairing",
              name.utf8.allSatisfy(allowed.contains) else { throw Failure.invalidName }
        return name + ".keyline"
    }

    // Bind the version, pairing, location and file name, so e.g. a replay of a
    // cloud snapshot cannot be substituted for the phone's offline cache.
    private func context(_ filename: String, local: Bool) -> String {
        pair.id.uuidString + (local ? "/cache/" : "/shared/") + filename
    }

    private func fetch(_ name: String, local: Bool, maximum: Int = SyncFolder.maximumBytes) throws -> Data? {
        let filename = try file(name)
        return try access(local: local) { try load(filename, from: $0, local: local, maximum: maximum) }
    }

    private func load(_ filename: String, from directory: Directory, local: Bool, maximum: Int) throws -> Data? {
        let limit = min(max(0, maximum), Self.maximumBytes)
        guard let bytes = try directory.read(filename, maximum: limit + 28) else { return nil }
        return try Self.unseal(bytes, secret: pair.secret, context: context(filename, local: local))
    }

    private func put(_ data: Data, name: String, local: Bool) throws {
        let filename = try file(name)
        guard data.count <= Self.maximumBytes else { throw Failure.tooLarge }
        let bytes = try Self.seal(data, secret: pair.secret, context: context(filename, local: local))
        try access(local: local) { try $0.write(bytes, to: filename) }
    }

    private static func aad(_ context: String) -> Data {
        Data(("org.pinney.keyline/sync/v1/" + context).utf8)
    }

    private static func seal(_ data: Data, secret: Data, context: String) throws -> Data {
        // CryptoKit generates a fresh 96-bit nonce per write, included in combined.
        let box = try AES.GCM.seal(data, using: SymmetricKey(data: secret), authenticating: aad(context))
        guard let bytes = box.combined else { throw Failure.invalidData }
        return bytes
    }

    private static func unseal(_ bytes: Data, secret: Data, context: String) throws -> Data {
        do {
            let box = try AES.GCM.SealedBox(combined: bytes)
            return try AES.GCM.open(box, using: SymmetricKey(data: secret), authenticating: aad(context))
        } catch { throw context == marker ? Failure.wrongCode : Failure.invalidData }
    }

    private func access<T>(local: Bool, _ perform: (Directory) throws -> T) throws -> T {
        try Task.checkCancellation()
        if local {
            let files = FileManager.default
            var cache: URL
            if let fixture {
                cache = fixture.cache
            } else {
                cache = try files.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                      appropriateFor: nil, create: true)
                    .appendingPathComponent("Keyline/Device Sync", isDirectory: true)
            }
            try files.createDirectory(at: cache, withIntermediateDirectories: true)
            #if os(iOS)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try cache.setResourceValues(values)
            #endif
            return try Directory.access(root: cache, child: pair.id.uuidString, create: true) { dir, _ in
                try perform(dir)
            }
        }

        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope, .withoutUI, .withoutMounting]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        var stale = false
        let root: URL
        do {
            root = try fixture?.root ?? URL(resolvingBookmarkData: pair.bookmark, options: options,
                                            relativeTo: nil, bookmarkDataIsStale: &stale)
        } catch { throw Failure.folder }
        let allowed = root.startAccessingSecurityScopedResource()
        defer { if allowed { root.stopAccessingSecurityScopedResource() } }
        return try Directory.access(root: root, child: Self.directory, create: false) { dir, _ in
            guard try Self.checkMarker(in: dir, secret: pair.secret) == pair.id else { throw Failure.wrongCode }
            if stale, let bookmark = try? Self.makeBookmark(root), try Self.restore()?.pair.bookmark == pair.bookmark {
                try Self.save(Pair(id: pair.id, secret: pair.secret, name: root.lastPathComponent, bookmark: bookmark))
            }
            return try perform(dir)
        }
    }

    private static func makeBookmark(_ url: URL) throws -> Data {
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = .withSecurityScope
        #else
        let options: URL.BookmarkCreationOptions = .minimalBookmark
        #endif
        return try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    // Store the bookmark and encryption key as one Keychain item. Replacing a
    // connection can never leave a valid bookmark paired with the wrong key.
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "org.pinney.keyline") + ".device-sync",
         kSecAttrAccount as String: "Keyline device pairing"]
    }

    static func restore() throws -> SyncFolder? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let bytes = value as? Data,
              let pair = try? PropertyListDecoder().decode(Pair.self, from: bytes),
              pair.secret.count == 32, !pair.bookmark.isEmpty else { throw Failure.keychain }
        // The provider may be offline. Resolve only on actual shared file access.
        return SyncFolder(pair: pair)
    }

    private static func save(_ pair: Pair) throws {
        var values: [String: Any] = [kSecValueData as String: try PropertyListEncoder().encode(pair)]
        #if os(iOS)
        values[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        #endif
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            let add = query.merging(values) { _, value in value }
            status = SecItemAdd(add as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure.keychain }
    }

    static func disconnect() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure.keychain }
    }

    // Use a pinned directory descriptor and a single, validated path component.
    // Neither a symlink nor a directory replacement may redirect encrypted I/O.
    private struct Directory {
        let url: URL
        let fd: Int32

        static func access<T>(root: URL, child: String, create: Bool,
                              _ perform: (Directory, Bool) throws -> T) throws -> T {
            let parent = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard parent >= 0 else { throw Failure.folder }
            defer { Darwin.close(parent) }
            let url = root.appendingPathComponent(child, isDirectory: true)
            var created = false
            var info = stat()
            if create && fstatat(parent, child, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw Failure.folder }
                created = try coordinate(url, writing: true) {
                    if mkdirat(parent, child, 0o700) == 0 { return true }
                    guard errno == EEXIST else { throw Failure.folder }
                    return false
                }
            }
            let fd = Darwin.openat(parent, child, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard fd >= 0 else { throw errno == ENOENT ? Failure.missing : Failure.folder }
            defer { Darwin.close(fd) }
            do { return try perform(Directory(url: url, fd: fd), created) }
            catch {
                var opened = stat()
                if created, fstat(fd, &opened) == 0, fstatat(parent, child, &info, AT_SYMLINK_NOFOLLOW) == 0,
                   opened.st_dev == info.st_dev, opened.st_ino == info.st_ino {
                    _ = unlinkat(parent, child, AT_REMOVEDIR) // Only if still empty.
                }
                throw error
            }
        }

        func metadata(_ name: String) throws -> stat? {
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { return nil }
                throw Failure.folder
            }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_nlink == 1 else { throw Failure.folder }
            return info
        }

        private func exists(_ name: String) throws -> Bool {
            try metadata(name) != nil
        }

        func read(_ name: String, maximum: Int) throws -> Data? {
            let item = url.appendingPathComponent(name)
            let present = try exists(name)
            // Older iCloud Drive providers expose .<name>.icloud before download.
            if !present {
                guard try exists("." + name + ".icloud") else { return nil }
                try FileManager.default.startDownloadingUbiquitousItem(at: item)
                throw Failure.downloading
            }
            let files = FileManager.default
            if files.isUbiquitousItem(at: item),
               try item.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
                    .ubiquitousItemDownloadingStatus == .notDownloaded {
                try files.startDownloadingUbiquitousItem(at: item)
                throw Failure.downloading
            }
            return try Self.coordinate(item, writing: false) {
                try Task.checkCancellation()
                return try bytes(name, maximum: maximum)
            }
        }

        private func bytes(_ name: String, maximum: Int) throws -> Data {
            let input = Darwin.openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard input >= 0 else { throw Failure.folder }
            let file = FileHandle(fileDescriptor: input, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(input, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
                  info.st_nlink == 1 else { throw Failure.folder }
            guard info.st_size >= 0, info.st_size <= maximum else { throw Failure.tooLarge }
            guard let data = try file.read(upToCount: Int(info.st_size) + 1),
                  data.count == info.st_size else { throw Failure.invalidData }
            return data
        }

        func rollback(_ name: String, matching expected: Data) throws {
            try Self.coordinate(url.appendingPathComponent(name), writing: true) {
                if try bytes(name, maximum: expected.count) == expected { try remove(name) }
            }
        }

        func write(_ data: Data, to name: String) throws {
            _ = try exists(name)
            let item = url.appendingPathComponent(name)
            try Self.coordinate(item, writing: true) {
                let stage = ".keyline-" + UUID().uuidString
                let output = Darwin.openat(fd, stage, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                guard output >= 0 else { throw Failure.folder }
                defer { _ = unlinkat(fd, stage, 0) }
                let handle = FileHandle(fileDescriptor: output, closeOnDealloc: true)
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
                try Task.checkCancellation()
                _ = try exists(name)
                guard renameat(fd, stage, fd, name) == 0 else { throw Failure.folder }
            }
        }

        func remove(_ name: String) throws {
            if try exists(name), unlinkat(fd, name, 0) != 0 { throw Failure.folder }
        }

        private static func coordinate<T>(_ url: URL, writing: Bool, _ perform: () throws -> T) throws -> T {
            let coordinator = NSFileCoordinator()
            var error: NSError?
            var outcome: Result<T, Error>?
            func access(_ actual: URL) {
                outcome = Result {
                    guard actual.lastPathComponent == url.lastPathComponent,
                          actual.deletingLastPathComponent().resolvingSymlinksInPath().path ==
                            url.deletingLastPathComponent().resolvingSymlinksInPath().path else { throw Failure.folder }
                    return try perform()
                }
            }
            if writing {
                coordinator.coordinate(writingItemAt: url, options: [], error: &error, byAccessor: access)
            } else {
                coordinator.coordinate(readingItemAt: url, options: .withoutChanges, error: &error, byAccessor: access)
            }
            if let error { throw error }
            guard let outcome else { throw Failure.folder }
            return try outcome.get()
        }
    }

    private enum Failure: LocalizedError {
        case folder, missing, downloading, invalidCode, wrongCode, invalidData, invalidName, tooLarge, keychain

        var errorDescription: String? {
            switch self {
            case .folder: "Allow read and write access by selecting the shared folder again."
            case .missing: "Choose the same parent folder on both devices. Wait for Keyline Sync to finish syncing."
            case .downloading: "Downloading the shared files from iCloud. Keyline will try again."
            case .invalidCode: "Paste the complete 43-character pairing code from Keyline."
            case .wrongCode: "Check the pairing code and folder. Keyline couldn’t verify the pairing."
            case .invalidData: "Keyline couldn’t authenticate the synced data. Try syncing again."
            case .invalidName: "Invalid sync filename."
            case .tooLarge: "This sync file exceeds 64 MB."
            case .keychain: "Unlock your device and allow Keychain access, then retry."
            }
        }
    }
}
#endif
