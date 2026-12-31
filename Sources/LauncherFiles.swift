import Foundation

/// A Quick Look file normally disappears on dismissal. Handle an interrupted
/// preview at next launch. Never traverse a link or delete unfamiliar files.
enum PreviewFiles {
    private static let prefix = "keyline-preview-"

    static func create(in root: URL = FileManager.default.temporaryDirectory) throws -> URL {
        let folder = root.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return folder
    }

    static func metadataFilename(_ title: String) -> String {
        // Bound the byte length as well as the number of characters.
        // Long emoji titles can otherwise exceed the volume's name limit.
        var filename = ""
        for character in title.prefix(80) {
            // A separator can share a Character with a variation selector or combining mark.
            let separator = character.unicodeScalars.contains { $0 == "/" || $0 == ":" || $0 == "\0" }
            let part = separator || character.isNewline ? " " : String(character)
            guard filename.utf8.count + part.utf8.count <= 180 else { break }
            filename += part
        }
        if filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { filename = "Preview" }
        return filename + ".txt"
    }

    static func cleanInterrupted(before launch: Date, in root: URL = FileManager.default.temporaryDirectory) {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: root.path) else { return }
        for name in names where name.hasPrefix(prefix) {
            guard let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
                  name == prefix + id.uuidString else { continue }
            let folder = root.appendingPathComponent(name, isDirectory: true)
            guard let info = try? files.attributesOfItem(atPath: folder.path),
                  info[.type] as? FileAttributeType == .typeDirectory,
                  let modified = info[.modificationDate] as? Date, modified < launch,
                  let children = try? files.contentsOfDirectory(atPath: folder.path),
                  children.count <= 1 else { continue }
            if let filename = children.first {
                let path = folder.appendingPathComponent(filename)
                guard path.pathExtension == "txt",
                      let child = try? files.attributesOfItem(atPath: path.path),
                      child[.type] as? FileAttributeType == .typeRegular else { continue }
                try? files.removeItem(at: path)
            }
            _ = folder.withUnsafeFileSystemRepresentation { path in path.map { rmdir($0) } }
        }
    }
}

/// A launch request only seeds a title search. A URL must never opt the user
/// into sending a query to connected accounts, or cause a file to be opened.
struct LauncherRequest: Equatable, Sendable {
    let query: String

    init?(url: URL) {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "keyline", parts.host?.lowercased() == "search",
              parts.path.isEmpty || parts.path == "/", parts.user == nil, parts.password == nil,
              parts.port == nil else { return nil }
        let raw = parts.queryItems?.first { $0.name == "q" }?.value ?? ""
        guard raw.utf8.count <= 1024, !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return nil }
        query = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
