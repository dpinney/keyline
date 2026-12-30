import Foundation

/// OAuth endpoints and scopes are fixed in the app. Keep reading a public
/// client ID saved by earlier versions while its account is connected.
struct GoogleClient: Equatable, Sendable {
    private static let suffix = ".apps.googleusercontent.com"
    private static let prefix = "com.googleusercontent.apps."

    let id: String
    var scheme: String { Self.prefix + String(id.dropLast(Self.suffix.count)) }

    private init(id: String) { self.id = id }

    enum Failure: Error { case invalid }

    static func parse(_ data: Data) throws -> GoogleClient {
        guard data.count <= 512, let text = String(data: data, encoding: .utf8),
              let value = literal(text) else { throw Failure.invalid }
        return value
    }

    private static func literal(_ raw: String) -> GoogleClient? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        guard text.utf8.count <= 255 else { return nil }
        let key: Substring
        if text.hasSuffix(suffix) { key = text.dropLast(suffix.count) }
        else if text.hasPrefix(prefix) { key = text.dropFirst(prefix.count) }
        else { return nil }

        // Restrict the generated URL scheme to the ASCII Google project ID
        // and client component. No URI, query, path, wildcard or other domain.
        let parts = key.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty,
              parts[0].utf8.allSatisfy({ (48...57).contains($0) }),
              parts[1].utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) })
        else { return nil }
        return GoogleClient(id: String(key) + suffix)
    }
}
