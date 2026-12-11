import Foundation
#if canImport(Security)
import Security
#endif

/// Only the Keychain payload contains the app password. Keep credentials out
/// of snapshots, diagnostics, search results and exported learning.
struct MailCredentials: Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let username: String
    let password: String

    var description: String { "MailCredentials(<redacted>)" }
    var debugDescription: String { description }

    init(username: String, password: String) throws {
        let name = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = name.split(separator: "@", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), parts.allSatisfy({ !$0.isEmpty }),
              name.utf8.count <= 254, name.utf8.allSatisfy({ (33...126).contains($0) }),
              !name.contains(where: { "<>,;".contains($0) }) else {
            throw MailSourceError.invalidUsername
        }

        // Apple displays four groups. Restore the separators after a paste
        // from a password manager that strips them or substitutes a smart dash.
        let raw = password.trimmingCharacters(in: .whitespacesAndNewlines)
        let groups = raw.split { $0.isWhitespace || "-‐‑‒–—−".contains($0) }
        let compact = groups.joined(separator: "")
        guard !raw.contains(where: { $0.isNewline }),
              (groups.count == 4 && groups.allSatisfy({ $0.utf8.count == 4 })) || (groups.count == 1 && raw == compact),
              compact.utf8.count == 16, compact.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) })
        else { throw MailSourceError.invalidAppPassword }

        self.username = name
        self.password = stride(from: 0, to: 16, by: 4).map { String(compact.dropFirst($0).prefix(4)) }
            .joined(separator: "-")
    }
}

struct MailSnapshot: Codable, Sendable {
    let username: String
    let items: [SearchItem]
    let updatedAt: Date
    let credentialsPersisted: Bool
    var credentialWarning: String? = nil
}

enum MailSourceError: LocalizedError, Equatable {
    case credentialsRequired
    case invalidUsername
    case invalidAppPassword
    case loginRejected
    case unexpectedResponse
    case commandRejected
    case connectionClosed
    case responseTooLarge
    case timeout
    case busy
    case invalidSearch
    case keychain(Int32)

    var errorDescription: String? {
        switch self {
        case .credentialsRequired: "Enter your iCloud Mail username and an app-specific password."
        case .invalidUsername: "Enter your primary iCloud Mail address or the part before @, without a display name."
        case .invalidAppPassword: "Paste the 16-character app-specific password from Apple Account. Dashes and spaces between groups are optional."
        case .loginRejected: "iCloud rejected the sign-in. Check your primary iCloud Mail address and generate a new app-specific password if you changed your Apple Account password."
        case .unexpectedResponse: "iCloud Mail returned an unexpected IMAP response."
        case .commandRejected: "iCloud Mail could not complete the Inbox request."
        case .connectionClosed: "iCloud Mail closed the connection before the Inbox request completed."
        case .responseTooLarge: "iCloud Mail returned more data than this request can handle."
        case .timeout: "Couldn’t reach iCloud Mail in time. Check your connection and try again."
        case .busy: "An iCloud Mail refresh is already running."
        case .invalidSearch: "Enter a single-line Mail search of 512 bytes or less."
        case .keychain(let code): Self.keychainMessage(code)
        }
    }

    private static func keychainMessage(_ code: Int32) -> String {
        #if canImport(Security)
        switch code {
        case errSecInteractionNotAllowed, errSecNotAvailable:
            return "Keychain is unavailable. Unlock your device and try again."
        case errSecUserCanceled, errSecAuthFailed:
            return "Keychain access was declined. Allow Keyline to access its saved Mail password and retry."
        case errSecMissingEntitlement:
            return "This build cannot access Keychain. Use a signed Keyline build to save your Mail password."
        case errSecDecode:
            return "The saved Mail password is unreadable. Reconnect Mail to replace it."
        default:
            break
        }
        #endif
        return "Keychain could not access the Mail password (\(code)). Reconnect Mail to try again."
    }
}

struct IMAPResponse {
    enum Status: String { case ok, no, bad, preauth, bye }

    let lines: [String]
    let literals: [Data]

    var words: [Substring] { lines.first?.split(separator: " ") ?? [] }

    func status(for tag: String) -> Status? {
        let words = self.words
        guard words.count >= 2, words[0] == tag else { return nil }
        return Status(rawValue: words[1].lowercased())
    }

    var exists: UInt32? {
        let words = self.words
        guard words.count >= 3, words[0] == "*", words[2].uppercased() == "EXISTS" else { return nil }
        return UInt32(words[1])
    }

    var uidValidity: UInt32? {
        guard let line = lines.first,
              let match = line.range(of: #"\[UIDVALIDITY [0-9]+\]"#, options: [.caseInsensitive, .regularExpression])
        else { return nil }
        return UInt32(line[match].dropFirst("[UIDVALIDITY ".count).dropLast())
    }

    var fetchUID: (sequence: UInt32, uid: UInt32)? {
        let words = self.words
        guard words.count >= 3, words[0] == "*", words[2].uppercased() == "FETCH",
              let sequence = UInt32(words[1])
        else { return nil }
        // Servers can place UID on either side of a FETCH literal.
        let attributes = lines.joined(separator: " ")
            .replacingOccurrences(of: #"\"(?:[^\"\\]|\\.)*\""#, with: "\"\"", options: .regularExpression)
        guard let match = attributes.range(of: #"(?<=[ (])UID [0-9]+(?=[ )])"#, options: [.caseInsensitive, .regularExpression]),
              let uid = UInt32(attributes[match].dropFirst("UID ".count)), uid > 0
        else { return nil }
        return (sequence, uid)
    }

    var headerBytes: Data? {
        guard let line = lines.first,
              let field = line.range(of: #"BODY\[HEADER\.FIELDS \([^)]*\)\](?:<[0-9]+>)? "#,
                                     options: [.caseInsensitive, .regularExpression])
        else { return nil }
        if let literal = literals.first { return literal }
        let content = line[field.upperBound...]
        if content.prefix(3).uppercased() == "NIL", content.dropFirst(3).first.map({ " )".contains($0) }) ?? true {
            return Data()
        }
        guard content.first == "\"" else { return nil }
        var decoded = ""
        var escape = false
        for character in content.dropFirst() {
            if escape {
                guard character == "\\" || character == "\"" else { return nil }
                decoded.append(character)
                escape = false
            } else if character == "\\" {
                escape = true
            } else if character == "\"" {
                return Data(decoded.utf8)
            } else {
                decoded.append(character)
            }
        }
        return nil
    }

    func searchUIDs(limit: Int) throws -> [UInt32]? {
        precondition(limit > 0)
        let words = self.words
        guard words.count >= 2, words[0] == "*" else { return nil }
        switch words[1].uppercased() {
        case "SEARCH":
            var uids = Set<UInt32>()
            for word in words.dropFirst(2) {
                if word.uppercased() == "(MODSEQ" { break }
                guard let uid = UInt32(word), uid > 0 else { throw MailSourceError.unexpectedResponse }
                uids.insert(uid)
            }
            return Array(uids.sorted(by: >).prefix(limit))
        case "ESEARCH":
            // IMAP4rev2 returns UID ranges in the ALL result, even when SEARCH omits RETURN.
            let data = words.dropFirst(2).drop(while: { $0.uppercased() != "UID" })
            guard !data.isEmpty else { throw MailSourceError.unexpectedResponse }
            guard let all = data.firstIndex(where: { $0.uppercased() == "ALL" }) else { return [] }
            let value = data.index(after: all)
            guard value < data.endIndex else { throw MailSourceError.unexpectedResponse }
            let ranges = try data[value].split(separator: ",", omittingEmptySubsequences: false).map { member in
                let ends = member.split(separator: ":", omittingEmptySubsequences: false)
                guard (1...2).contains(ends.count),
                      let first = UInt32(ends[0]), first > 0,
                      let last = UInt32(ends[ends.count - 1]), last > 0
                else { throw MailSourceError.unexpectedResponse }
                return min(first, last)...max(first, last)
            }.sorted { $0.upperBound > $1.upperBound }
            var uids = Set<UInt32>()
            for range in ranges {
                if uids.count == limit, let cutoff = uids.min(), range.upperBound <= cutoff { break }
                let lower = range.upperBound - min(range.upperBound - range.lowerBound, UInt32(clamping: limit - 1))
                uids.formUnion(lower...range.upperBound)
                if uids.count > limit { uids = Set(uids.sorted(by: >).prefix(limit)) }
            }
            return uids.sorted(by: >)
        default:
            return nil
        }
    }
}

struct IMAPResponseParser {
    private static let crlf = Data([13, 10])
    private static let maxLine = 64 * 1024
    private static let maxSearchLine = 1024 * 1024
    private static let maxLiteral = 8 * 1024
    private var buffer = Data()
    private var lines: [String] = []
    private var literals: [Data] = []
    private var literalLength: Int?

    mutating func append(_ data: Data) { buffer.append(data) }

    mutating func nextResponse() throws -> IMAPResponse? {
        while true {
            if let size = literalLength {
                guard buffer.count >= size else { return nil }
                literals.append(Data(buffer.prefix(size)))
                buffer.removeFirst(size)
                literalLength = nil
            }

            var lineLimit = Self.maxLine
            if lines.isEmpty && buffer.count > lineLimit {
                let prefix = String(decoding: buffer.prefix(10), as: UTF8.self).uppercased()
                if prefix.hasPrefix("* SEARCH ") || prefix.hasPrefix("* ESEARCH ") {
                    lineLimit = Self.maxSearchLine
                }
            }
            guard let end = buffer.range(of: Self.crlf) else {
                if buffer.count > lineLimit { throw MailSourceError.responseTooLarge }
                return nil
            }
            let data = buffer[..<end.lowerBound]
            guard data.count <= lineLimit else { throw MailSourceError.responseTooLarge }
            let line = String(decoding: data, as: UTF8.self)
            buffer.removeFirst(data.count + Self.crlf.count)
            lines.append(line)

            // Only data responses can end in a literal length. A tagged status
            // line may contain arbitrary human-readable text, including braces.
            let firstWords = lines[0].split(separator: " ", maxSplits: 3)
            if firstWords.count >= 3, firstWords[0] == "*", firstWords[2].uppercased() == "FETCH",
               line.last == "}", let brace = line.lastIndex(of: "{") {
                let lengthText = line[line.index(after: brace)..<line.index(before: line.endIndex)]
                let digits = lengthText.last == "+" ? lengthText.dropLast() : lengthText
                guard let length = Int(digits), length >= 0,
                      length <= Self.maxLiteral, literals.count < 4
                else { throw MailSourceError.responseTooLarge }
                literalLength = length
                continue
            }

            let response = IMAPResponse(lines: lines, literals: literals)
            lines.removeAll(keepingCapacity: true)
            literals.removeAll(keepingCapacity: true)
            return response
        }
    }
}

enum IMAPWire {
    struct SearchCommand: Sendable {
        let command: String
        let literal: Data?
    }

    static func quote(_ value: String) throws -> String {
        guard !value.isEmpty, value.utf8.count <= 254,
              value.utf8.allSatisfy({ (32...126).contains($0) })
        else { throw MailSourceError.credentialsRequired }
        return quoted(value)
    }

    static func textSearch(_ query: String) throws -> SearchCommand {
        let value = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let bytes = Data(value.utf8)
        guard !bytes.isEmpty, bytes.count <= 512,
              bytes.allSatisfy({ $0 >= 32 && $0 != 127 })
        else { throw MailSourceError.invalidSearch }
        if bytes.allSatisfy({ $0 < 127 }) {
            return SearchCommand(command: "UID SEARCH TEXT " + quoted(value), literal: nil)
        }
        return SearchCommand(command: "UID SEARCH CHARSET UTF-8 TEXT {\(bytes.count)}", literal: bytes)
    }

    private static func quoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}

struct IMAPHeader {
    let subject: String
    let sender: String
    let date: String
    let messageURL: URL?

    init(_ data: Data) {
        let text = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? String(decoding: data, as: UTF8.self)
        var headers: [String: String] = [:]
        var field: String?
        for line in text.components(separatedBy: "\r\n") {
            if line.isEmpty { break }
            if line.first == " " || line.first == "\t" {
                if let field { headers[field, default: ""] += " " + line.trimmingCharacters(in: .whitespaces) }
                continue
            }
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].lowercased()
                field = headers[name] == nil ? name : nil
                if let field { headers[field] = String(line[line.index(after: colon)...]) }
            } else {
                field = nil
            }
        }
        subject = Self.display(headers["subject"] ?? "", limit: 500)
        sender = Self.display(headers["from"] ?? "", limit: 400)
        date = Self.display(headers["date"] ?? "", limit: 100)
        let messageID = headers["message-id"]?.trimmingCharacters(in: .whitespaces) ?? ""
        messageURL = MailMessageLink.url(for: messageID)
    }

    func searchItem(accountID: String, uidValidity: UInt32, uid: UInt32) -> SearchItem {
        return SearchItem(
            id: "mail:\(accountID):INBOX:\(uidValidity):\(uid)",
            title: subject.isEmpty ? "(No subject)" : subject,
            detail: [sender, date].filter { !$0.isEmpty }.joined(separator: " · "),
            url: messageURL,
            source: .mail,
            icon: "envelope",
            keywords: [sender, date].filter { !$0.isEmpty }
        )
    }

    private static func display(_ text: String, limit: Int) -> String {
        let decoded = decodeMIMEWords(text)
        let printable = decoded.unicodeScalars.filter {
            CharacterSet.whitespacesAndNewlines.contains($0) || !CharacterSet.controlCharacters.contains($0)
        }
        return String(String(String.UnicodeScalarView(printable)).split(whereSeparator: \.isWhitespace)
            .joined(separator: " ").prefix(limit))
    }

    private static let encodedWord = try! NSRegularExpression(pattern: #"=\?([^?\s]+)\?([bBqQ])\?([^?]*)\?="#)

    private static func decodeMIMEWords(_ text: String) -> String {
        let source = text as NSString
        let matches = encodedWord.matches(in: text, range: NSRange(location: 0, length: source.length))
        var result = ""
        var cursor = 0
        var previousDecoded = false
        for match in matches {
            let gap = source.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            let charset = source.substring(with: match.range(at: 1))
            let encoded = source.substring(with: match.range(at: 3))
            let isBase64 = source.substring(with: match.range(at: 2)).lowercased() == "b"
            let bytes = isBase64 ? Data(base64Encoded: encoded) : decodeQuotedWord(encoded)
            let decoded = bytes.flatMap { decode($0, charset: charset) }
            if !previousDecoded || decoded == nil || !gap.allSatisfy(\.isWhitespace) { result += gap }
            result += decoded ?? source.substring(with: match.range)
            previousDecoded = decoded != nil
            cursor = NSMaxRange(match.range)
        }
        result += source.substring(from: cursor)
        return result
    }

    private static func decodeQuotedWord(_ encoded: String) -> Data? {
        let bytes = Array(encoded.utf8)
        var decoded = Data()
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 61 {
                guard index + 2 < bytes.count,
                      let high = hex(bytes[index + 1]), let low = hex(bytes[index + 2])
                else { return nil }
                decoded.append(high * 16 + low)
                index += 3
            } else {
                decoded.append(byte == 95 ? 32 : byte)
                index += 1
            }
        }
        return decoded
    }

    private static func hex(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 48...57: byte - 48
        case 65...70: byte - 55
        case 97...102: byte - 87
        default: nil
        }
    }

    private static func decode(_ data: Data, charset: String) -> String? {
        let encoding: String.Encoding
        switch charset.lowercased() {
        case "utf-8", "utf8": encoding = .utf8
        case "us-ascii", "ascii": encoding = .ascii
        case "iso-8859-1", "latin1": encoding = .isoLatin1
        case "iso-8859-2": encoding = .isoLatin2
        case "windows-1252", "cp1252": encoding = .windowsCP1252
        case "iso-2022-jp": encoding = .iso2022JP
        case "shift_jis", "shift-jis": encoding = .shiftJIS
        default: return String(data: data, encoding: .utf8)
        }
        return String(data: data, encoding: encoding)
    }
}

enum MailMessageLink {
    private static let prefix = "message://"
    private static let identifierPattern = #"\A<[A-Za-z0-9_+=-]+(?:\.[A-Za-z0-9_+=-]+)*@[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*>\z"#
    private static let urlCharacters = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._")

    static func url(for messageID: String) -> URL? {
        guard isIdentifier(messageID), let encoded = messageID.addingPercentEncoding(withAllowedCharacters: urlCharacters)
        else { return nil }
        return URL(string: prefix + encoded)
    }

    static func isValid(_ url: URL) -> Bool {
        let raw = url.absoluteString
        guard raw.prefix(prefix.count).lowercased() == prefix else { return false }
        let encoded = raw.dropFirst(prefix.count)
        guard !encoded.contains(where: { "/?#".contains($0) }),
              let decoded = String(encoded).removingPercentEncoding
        else { return false }
        return isIdentifier(decoded)
    }

    private static func isIdentifier(_ identifier: String) -> Bool {
        identifier.utf8.count <= 512 && identifier.range(of: identifierPattern, options: .regularExpression) != nil
    }
}
