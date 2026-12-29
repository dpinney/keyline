import Foundation

/// Shared validation and identity for pages read directly from Safari.
enum SafariPage {
    static func url(_ raw: String) -> URL? {
        guard raw.utf8.count <= 8_192, !raw.contains("\\"),
              !raw.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              var parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased(),
              scheme == "https" || scheme == "http", let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil else { return nil }
        parts.scheme = scheme
        parts.host = host.lowercased()
        return parts.url
    }

    static func stableID(for text: String) -> String {
        let value = text.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { hash, byte in
            (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return String(value, radix: 16)
    }
}
