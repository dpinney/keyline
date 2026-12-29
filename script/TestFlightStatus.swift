import CryptoKit
import Foundation

/// Read only Keyline's build states. Keep the key and the short-lived GET
/// token in memory. No external dependencies, redirects, uploads or raw logs.
@main
enum TestFlightStatus {
    private static let app = "6852861393"
    private static let route = "/v1/builds"
    // Apple matches the filter, includes and fields against the token scope.
    // Only limit, cursor and sort are ignored when it checks the query.
    private static let selection: [(name: String, value: String)] = [
        ("filter[app]", app),
        ("include", "preReleaseVersion,buildBetaDetail"),
        ("fields[builds]", "version,processingState,expired,usesNonExemptEncryption,preReleaseVersion,buildBetaDetail"),
        ("fields[preReleaseVersions]", "version,platform"),
        ("fields[buildBetaDetails]", "internalBuildState")
    ]
    private static let scope = [
        "GET \(route)?" + selection.map { "\($0.name)=\($0.value)" }.joined(separator: "&")
    ]
    private typealias JSON = [String: Any]

    private enum Failure: Error {
        case configuration, response
        case http(Int, String)
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func encode(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func authorization(issuer: String, id: String, key: P256.Signing.PrivateKey) throws -> String {
        let now = Int(Date().timeIntervalSince1970)
        let header: JSON = ["alg": "ES256", "kid": id, "typ": "JWT"]
        let claims: JSON = ["iss": issuer, "iat": now, "exp": now + 120,
                            "aud": "appstoreconnect-v1", "scope": scope]
        let body = try [header, claims].map { encode(try JSONSerialization.data(withJSONObject: $0)) }.joined(separator: ".")
        return try body + "." + encode(key.signature(for: Data(body.utf8)).rawRepresentation)
    }

    private static func endpoint() throws -> URL {
        var url = URLComponents()
        url.scheme = "https"
        url.host = "api.appstoreconnect.apple.com"
        url.path = route
        url.queryItems = selection.map { URLQueryItem(name: $0.name, value: $0.value) } + [
            URLQueryItem(name: "limit", value: "10"),
            URLQueryItem(name: "sort", value: "-uploadedDate")
        ]
        guard let result = url.url else { throw Failure.configuration }
        return result
    }

    private static func field(_ value: Any?) -> String {
        guard let text = value as? String, !text.isEmpty, text.utf8.count < 80,
              text.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || [46, 95].contains($0) })
        else { return "UNKNOWN" }
        return text
    }

    private static func summary(_ data: Data) throws -> [String] {
        guard let reply = try JSONSerialization.jsonObject(with: data) as? JSON,
              let builds = reply["data"] as? [JSON], !builds.isEmpty,
              let included = reply["included"] as? [JSON] else { throw Failure.response }
        return try builds.map { build in
            guard let attributes = build["attributes"] as? JSON,
                  let links = build["relationships"] as? JSON else { throw Failure.response }
            func attributesFor(_ relationship: String) -> JSON {
                guard let reference = (links[relationship] as? JSON)?["data"] as? JSON,
                      let id = reference["id"] as? String, let type = reference["type"] as? String else { return [:] }
                return included.first { $0["id"] as? String == id && $0["type"] as? String == type }?["attributes"] as? JSON ?? [:]
            }
            let release = attributesFor("preReleaseVersion")
            let detail = attributesFor("buildBetaDetail")
            let version = field(release["version"])
            let buildNumber = field(attributes["version"])
            let processing = field(attributes["processingState"])
            let testing = field(detail["internalBuildState"])
            let compliance = attributes["usesNonExemptEncryption"] is Bool ? "answered" : "unspecified"
            let expired = attributes["expired"] as? Bool == true ? " · expired" : ""
            let platform = field(release["platform"])
            return "Keyline \(version) (\(buildNumber)) · processing \(processing) · internal \(testing) · encryption \(compliance)\(expired) · platform \(platform)"
        }
    }

    private static func statusOnly(_ inputs: JSON) -> Bool {
        func off(_ key: String) -> Bool {
            inputs[key] == nil || inputs[key] as? String == "false" || inputs[key] as? Bool == false
        }
        let status = inputs["testflight_status"]
        return (status as? String == "true" || status as? Bool == true) && off("testflight") && off("iphone_only")
    }

    private static func read() async throws -> [String] {
        let env = ProcessInfo.processInfo.environment
        guard env["GITHUB_REPOSITORY"] == "dpinney/keyline", env["GITHUB_REF"] == "refs/heads/main",
              env["GITHUB_EVENT_NAME"] == "workflow_dispatch", let event = env["GITHUB_EVENT_PATH"],
              let payload = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: event))) as? JSON,
              let input = payload["inputs"] as? JSON, statusOnly(input),
              let issuer = env["ASC_ISSUER_ID"], UUID(uuidString: issuer) != nil,
              let id = env["ASC_KEY_ID"], id.count == 10, let pem = env["ASC_PRIVATE_KEY"]
        else { throw Failure.configuration }
        let key = try P256.Signing.PrivateKey(pemRepresentation: pem.replacingOccurrences(of: "\\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines))
        var request = URLRequest(url: try endpoint(), timeoutInterval: 30)
        request.httpMethod = "GET"
        request.setValue("Bearer " + (try authorization(issuer: issuer, id: id, key: key)), forHTTPHeaderField: "Authorization")
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.url == request.url else { throw Failure.response }
        guard http.statusCode == 200 else {
            let reply = try? JSONSerialization.jsonObject(with: data) as? JSON
            let first = (reply?["errors"] as? [JSON])?.first
            throw Failure.http(http.statusCode, field(first?["code"]))
        }
        return try summary(data)
    }

    private static func test() throws {
        let url = try endpoint()
        precondition(url.host == "api.appstoreconnect.apple.com" && url.path == "/v1/builds")
        guard var request = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = request.queryItems else { throw Failure.configuration }
        precondition(items.filter { $0.name == "filter[app]" }.map(\.value) == ["6852861393"])
        request.queryItems = items.filter { !["limit", "cursor", "sort"].contains($0.name) }
        guard let query = request.query else { throw Failure.configuration }
        precondition(query.contains("include=preReleaseVersion,buildBetaDetail"))
        precondition(query.contains("fields[buildBetaDetails]=internalBuildState"))
        precondition(statusOnly(["testflight_status": "true", "iphone_only": "false", "testflight": "false"]))
        precondition(!statusOnly(["testflight_status": true, "testflight": true]))
        precondition(!statusOnly(["testflight_status": true, "iphone_only": "true"]))
        precondition(!statusOnly([:]))
        let fixture = """
        {"data":[{"attributes":{"version":"5","processingState":"VALID","usesNonExemptEncryption":null},
         "relationships":{"preReleaseVersion":{"data":{"type":"preReleaseVersions","id":"1"}},
          "buildBetaDetail":{"data":{"type":"buildBetaDetails","id":"2"}}}}],
         "included":[{"id":"2","type":"buildBetaDetails","attributes":{"internalBuildState":"MISSING_EXPORT_COMPLIANCE"}},
          {"id":"1","type":"preReleaseVersions","attributes":{"version":"1.2.0","platform":"MAC_OS"}}]}
        """
        let rows = try summary(Data(fixture.utf8))
        precondition(rows == ["Keyline 1.2.0 (5) · processing VALID · internal MISSING_EXPORT_COMPLIANCE · encryption unspecified · platform MAC_OS"])
        let phone = try summary(Data(fixture.replacingOccurrences(of: "MAC_OS", with: "IOS").utf8))
        precondition(phone.first?.hasSuffix("platform IOS") == true)
        precondition(field("VALID\nunsafe") == "UNKNOWN")
        let signer = P256.Signing.PrivateKey()
        let jwt = try authorization(issuer: UUID().uuidString, id: "TEST123456", key: signer)
        let parts = jwt.split(separator: ".")
        precondition(parts.count == 3)
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while !payload.count.isMultiple(of: 4) { payload.append("=") }
        guard let bytes = Data(base64Encoded: payload),
              let claims = try JSONSerialization.jsonObject(with: bytes) as? JSON else { throw Failure.configuration }
        precondition(claims["scope"] as? [String] == ["GET /v1/builds?\(query)"])
        print("Offline TestFlight status checks passed.")
    }

    static func main() async {
        do {
            switch Array(CommandLine.arguments.dropFirst()) {
            case ["--test"]: try test()
            case ["--read"]: for line in try await read() { print(line) }
            default: throw Failure.configuration
            }
        } catch {
            switch error {
            case Failure.configuration: print("Status requires a manual main run with the TestFlight environment.")
            case Failure.http(let status, let code): print("App Store Connect returned HTTP \(status) (\(code)).")
            default: print("Couldn’t read the Keyline build status from App Store Connect.")
            }
            exit(1)
        }
    }
}
