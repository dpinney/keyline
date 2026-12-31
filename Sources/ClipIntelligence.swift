import Foundation
#if canImport(Vision)
import Vision
import ImageIO
#endif

enum ClipIntelligence {
    struct Finding: Equatable, Sendable, Hashable {
        enum Kind: String, Sendable { case phone = "Phone", date = "Date", address = "Address", tracking = "Tracking", link = "Clean link" }
        let kind: Kind
        let value: String
    }

    // Edit only recognised marketing fields. Preserve escaping, duplicate keys,
    // ordering, empty fields and fragments. Signed requests must stay byte-for-byte intact.
    static func cleanLink(_ text: String) -> String? {
        guard text.utf8.count <= 16_384, !text.contains(where: \.isWhitespace),
              !text.contains("\\"), let url = URLComponents(string: text),
              let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme),
              url.host?.isEmpty == false, url.user == nil, url.password == nil,
              let query = url.percentEncodedQuery, let start = text.firstIndex(of: "?") else { return nil }
        let tail = text[text.index(after: start)...]
        let suffix = tail.firstIndex(of: "#") ?? text.endIndex
        guard tail[..<suffix] == query else { return nil }
        let fields = query.split(separator: "&", omittingEmptySubsequences: false)
        var kept = [Substring]()
        for field in fields {
            guard let key = field.prefix(while: { $0 != "=" }).removingPercentEncoding?.lowercased(),
                  !["sig", "signature", "token", "access_token", "auth", "key-pair-id", "policy", "expires", "hmac"].contains(key),
                  !key.hasPrefix("x-amz-"), !key.hasPrefix("x-goog-"), !key.hasPrefix("oauth_") else { return nil }
            if !key.hasPrefix("utm_") && !["fbclid", "gclid", "dclid", "msclkid", "mc_cid", "mc_eid", "igshid", "gbraid", "wbraid"].contains(key) {
                kept.append(field)
            }
        }
        guard kept.count < fields.count else { return nil }
        return String(text[..<start]) + (kept.isEmpty ? "" : "?" + kept.joined(separator: "&")) + text[suffix...]
    }

    static func findings(in text: String) -> [Finding] {
        let sample = String(text.prefix(16_384))
        var results = [Finding]()
        func add(_ kind: Finding.Kind, _ value: String) {
            let finding = Finding(kind: kind, value: value)
            if !value.isEmpty, results.count < 12, !results.contains(finding) { results.append(finding) }
        }
        if let clean = cleanLink(text) { add(.link, clean) }
        let range = NSRange(sample.startIndex..., in: sample)
        // Require a carrier-specific prefix or explicit shipping context for numeric IDs.
        let pattern = #"(?i)\b(1Z[A-Z0-9]{16}|(?:92|93|94|95|96|97)\d{18,20}|[A-Z]{2}\d{9}US)\b|\b(?:fedex|tracking(?: number)?)\s*[#:]?\s*(\d{12,22})\b"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            regex.enumerateMatches(in: sample, range: range) { match, _, stop in
                guard let match else { return }
                let index = match.range(at: 1).location == NSNotFound ? 2 : 1
                if let r = Range(match.range(at: index), in: sample) { add(.tracking, String(sample[r])) }
                if results.count >= 12 { stop.pointee = true }
            }
        }
        #if canImport(Darwin)
        let types: NSTextCheckingResult.CheckingType = [.phoneNumber, .date, .address, .link]
        if let detector = try? NSDataDetector(types: types.rawValue) {
            detector.enumerateMatches(in: sample, range: range) { match, _, stop in
                guard let match, let r = Range(match.range, in: sample) else { return }
                let value = String(sample[r])
                switch match.resultType {
                case .date: add(.date, value)
                case .address: add(.address, value)
                case .phoneNumber: add(.phone, value)
                case .link:
                    if let clean = cleanLink(value) { add(.link, clean) }
                default: break
                }
                if results.count >= 12 { stop.pointee = true }
            }
        }
        #endif
        return results
    }

    #if canImport(Vision)
    static func recognize(_ data: Data) throws -> String {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2400
              ] as CFDictionary) else { throw CocoaError(.fileReadCorruptFile) }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        try VNImageRequestHandler(cgImage: image).perform([request])
        let lines = request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
        return String(decoding: lines.joined(separator: "\n").utf8.prefix(127_996), as: UTF8.self)
    }
    #endif
}
