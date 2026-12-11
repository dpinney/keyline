import Foundation

/// Only the public client identifier survives import. Endpoints and scopes
/// belong to Keyline and cannot be supplied by a configuration file.
struct GoogleClient: Equatable, Sendable {
    static let maximumBytes = 64 * 1024
    private static let suffix = ".apps.googleusercontent.com"
    private static let prefix = "com.googleusercontent.apps."

    let id: String
    var scheme: String { Self.prefix + String(id.dropLast(Self.suffix.count)) }

    private init(id: String) { self.id = id }

    enum ImportError: LocalizedError {
        case tooLarge, invalid, wrongKind, wrongBundle, mismatch

        var errorDescription: String? {
            switch self {
            case .tooLarge: "Choose a Google iOS client file of 64 KB or less, or paste its client ID."
            case .invalid: "Paste the full iOS client ID ending in .apps.googleusercontent.com or choose its downloaded plist."
            case .wrongKind: "Choose an iOS OAuth client for Keyline. Keep passwords, tokens and client secrets out of this field."
            case .wrongBundle: "This client belongs to a different app. Use the bundle ID shown in Keyline."
            case .mismatch: "The client ID and iOS URL scheme do not match. Download the iOS client again."
            }
        }
    }

    static func parse(_ data: Data, bundleID: String) throws -> GoogleClient {
        guard data.count <= maximumBytes else { throw ImportError.tooLarge }
        // A pasted ID carries no client-type or bundle information. Google
        // verifies the actual registration during sign-in.
        if let text = String(data: data, encoding: .utf8), let client = literal(text) {
            return client
        }

        // Discard decoder errors, which can contain fragments of the input.
        let dictionary: [String: Any]
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            dictionary = json
        } else if let plist = try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil
        ) as? [String: Any] {
            dictionary = plist
        } else {
            throw ImportError.invalid
        }
        var fields = try normalized(dictionary)
        let wrapped = fields["ios"] != nil
        if wrapped {
            guard fields.count == 1, let ios = fields["ios"] as? [String: Any] else { throw ImportError.invalid }
            fields = try normalized(ios, allowNested: false)
        }
        for type in [fields["clienttype"], fields["type"]].compactMap({ $0 }) {
            guard ["ios", "2"].contains(String(describing: type).lowercased()) else { throw ImportError.wrongKind }
        }
        if let info = fields["iosinfo"] {
            guard let ios = info as? [String: Any], let nested = try normalized(ios, allowNested: false)["bundleid"] as? String
            else { throw ImportError.invalid }
            guard !nested.isEmpty, nested == bundleID else { throw ImportError.wrongBundle }
        }
        if let bundle = fields["bundleid"] {
            guard let bundle = bundle as? String, !bundle.isEmpty, bundle == bundleID else { throw ImportError.wrongBundle }
        }
        guard wrapped || fields["bundleid"] != nil || fields["iosinfo"] != nil || fields["reversedclientid"] != nil
        else { throw ImportError.wrongKind }
        guard let value = (fields["clientid"] ?? fields["reversedclientid"]) as? String, let client = literal(value)
        else { throw ImportError.invalid }
        if let reversed = fields["reversedclientid"] {
            guard let reversed = reversed as? String, reversed == client.scheme else { throw ImportError.mismatch }
        }
        return client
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

    private static func normalized(_ fields: [String: Any], allowNested: Bool = true) throws -> [String: Any] {
        var values: [String: Any] = [:]
        for (name, value) in fields {
            let key = name.lowercased().filter { $0.isLetter || $0.isNumber }
            guard !key.contains("secret"), !key.hasSuffix("token"), !key.contains("privatekey"),
                  !["web", "installed", "desktop", "android", "password", "redirecturis"].contains(key)
            else { throw ImportError.wrongKind }
            guard values[key] == nil else { throw ImportError.invalid }
            // Google's iOS plist is flat. Reject nested credentials, including
            // Android configs that bundle multiple different OAuth clients.
            if value is [Any] || (value is [String: Any] && (!allowNested || (key != "ios" && key != "iosinfo"))) {
                throw ImportError.wrongKind
            }
            values[key] = value
        }
        return values
    }
}

#if os(iOS) || os(macOS)
extension GoogleClient {
    static func readConfiguration(at url: URL) throws -> Data {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        var result: Result<Data, Error>?
        var coordinationError: NSError?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { localURL in
            result = Result {
                let file = try FileHandle(forReadingFrom: localURL)
                defer { try? file.close() }
                var data = Data()
                while let chunk = try file.read(upToCount: maximumBytes + 1 - data.count), !chunk.isEmpty {
                    data.append(chunk)
                    guard data.count <= maximumBytes else { throw ImportError.tooLarge }
                }
                return data
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }
}
#endif
