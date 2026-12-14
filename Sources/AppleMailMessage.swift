#if os(macOS)
import Darwin
import Foundation

/// Resolve an older Envelope Index row only when the user opens it.
/// No tree walk, attachment parsing or persistent cache of message headers.
enum AppleMailMessage {
    static func link(versionFolder: URL, mailbox: String, rowID: Int64, subject: String) throws -> URL? {
        try Task.checkCancellation()
        guard rowID > 0, versionFolder.isFileURL,
              let path = mailboxPath(mailbox, in: versionFolder) else { return nil }

        // Opening the complete path with O_NOFOLLOW_ANY checks every component,
        // including the account directory and any nested mailbox directories.
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        guard let directory = fdopendir(fd) else {
            Darwin.close(fd)
            return nil
        }
        defer { closedir(directory) }

        // Mail splits stores into groups of 1,000. Row 12345 is under Data/2/1.
        let partitions = String(rowID).dropLast(3).reversed().map { "/\($0)" }.joined()
        let expected = subject.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        var match: URL?
        var stores = 0
        for _ in 0..<2048 {
            try Task.checkCancellation()
            errno = 0
            guard let entry = readdir(directory) else { return errno == 0 ? match : nil }
            let length = Int(entry.pointee.d_namlen)
            guard length == 36 else { continue }
            let store = withUnsafeBytes(of: &entry.pointee.d_name) {
                String(decoding: $0.prefix(length), as: UTF8.self)
            }
            guard UUID(uuidString: store) != nil else { continue }
            stores += 1
            guard stores <= 16 else { return nil }
            let stem = "\(path)/\(store)/Data\(partitions)/Messages/\(rowID)"
            for suffix in [".emlx", ".partial.emlx"] {
                guard let header = try readHeader(stem + suffix) else { continue }
                // A mailbox rebuild may reuse a row number. Reject mismatched
                // subjects and conflicting copies during a store migration.
                let actual = header.subject.isEmpty ? "(No subject)" : header.subject
                guard actual == expected, let url = header.messageURL,
                      match == nil || match == url else { return nil }
                match = url
            }
        }
        return nil
    }

    private static func mailboxPath(_ mailbox: String, in root: URL) -> String? {
        guard mailbox.utf8.count <= 4096, let parts = URLComponents(string: mailbox),
              let scheme = parts.scheme?.lowercased(),
              ["imap", "imaps", "local", "ews", "exchange", "pop", "pop3"].contains(scheme),
              parts.user == nil, parts.password == nil, parts.port == nil,
              parts.query == nil, parts.fragment == nil,
              let host = parts.host, let account = UUID(uuidString: host) else { return nil }
        let names = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard (2...33).contains(names.count), names.first?.isEmpty == true else { return nil }
        var path = root.path + "/" + account.uuidString
        for raw in names.dropFirst() {
            guard let name = String(raw).removingPercentEncoding,
                  !name.isEmpty, name != ".", name != "..",
                  !name.utf8.contains(47), !name.utf8.contains(0) else { return nil }
            path += "/\(name).mbox"
        }
        return path
    }

    private static func readHeader(_ path: String) throws -> IMAPHeader? {
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)

        // EMLX begins with a decimal MIME byte count. Stop at the first empty
        // line, within both that count and 64 KiB. The trailer is a plist.
        var remaining: Int?
        var line: [UInt8] = []
        var header = Data()
        var budget = 64 * 1024
        while budget > 0 {
            try Task.checkCancellation()
            guard let bytes = try file.read(upToCount: min(2048, budget)), !bytes.isEmpty else { return nil }
            budget -= bytes.count
            for byte in bytes {
                if let count = remaining {
                    guard count > 0 else { return nil }
                    remaining = count - 1
                }
                if byte != 10 {
                    line.append(byte)
                    guard byte != 0, remaining != nil || line.count <= 32 else { return nil }
                    continue
                }
                if line.last == 13 { line.removeLast() }
                guard !line.contains(13) else { return nil }
                if remaining == nil {
                    let count = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces)
                    guard count.allSatisfy(\.isNumber), let size = Int(count), size > 0 else { return nil }
                    remaining = size
                } else if line.isEmpty {
                    return IMAPHeader(header)
                } else {
                    header.append(contentsOf: line)
                    header.append(contentsOf: [13, 10])
                }
                line.removeAll(keepingCapacity: true)
            }
        }
        return nil
    }
}
#endif
