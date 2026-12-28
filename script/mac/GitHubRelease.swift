import CryptoKit
import Foundation

/// The local signing key identifies the installation. GitHub and the successful
/// main-branch workflow identify the bytes we're prepared to sign.
struct GitHubRelease: Sendable {
    enum Failure: String, LocalizedError {
        case login, release, build, archive, response, rateLimit, interrupted, pending, storage
        var errorDescription: String? {
            switch self {
            case .login: return "Sign in with GitHub CLI or provide a token with read access to Contents and Actions for dpinney/keyline."
            case .release: return "GitHub returned an unexpected Keyline release."
            case .build: return "Couldn’t verify this release against a successful Keyline build. Try again after the build finishes."
            case .archive: return "The downloaded ZIP didn’t match the verified build."
            case .response: return "Couldn’t retrieve the update from GitHub. Check your connection and try again."
            case .rateLimit: return "GitHub’s request limit was reached. Try again later."
            case .interrupted: return "GitHub’s response was interrupted. Check your connection and try again."
            case .pending: return "GitHub is still finishing this release. Try again in a few minutes."
            case .storage: return "The download was verified but couldn’t be saved. Check free space and write access to Applications."
            }
        }
    }

    let version: String
    let sha256: String
    let size: Int
    private let assetID: Int
    private let fetch: Fetch
    typealias Fetch = @Sendable (_ path: String, _ limit: Int) async throws -> Data

    // Retry only interrupted reads. Always start a fresh request at the API,
    // including for an expired or truncated download. Never reuse a partial ZIP.
    static func retrying(_ fetch: @escaping Fetch,
                         pause: @escaping @Sendable (Int) async throws -> Void = { attempt in
                             try await Task.sleep(for: .seconds(attempt))
                         }) -> Fetch {
        { path, limit in
            for attempt in 1...3 {
                try Task.checkCancellation()
                do {
                    let data = try await fetch(path, limit)
                    if data.isEmpty { throw Failure.interrupted }
                    if path.hasPrefix("releases/assets/"), data.count < limit { throw Failure.interrupted }
                    return data
                } catch Failure.interrupted where attempt < 3 {
                    try await pause(attempt)
                }
            }
            throw Failure.interrupted
        }
    }

    private static let archive = "Keyline-macOS-arm64.zip"
    private static let repo = "dpinney/keyline"
    private static let repoID = 1491847781
    private static let actionsBot = 41898282

    private struct Actor: Decodable { let id: Int }
    private struct Asset: Decodable {
        let id, size: Int
        let name, state: String
        let digest: String?
        let uploader: Actor
    }
    private struct Release: Decodable {
        let author: Actor
        let draft, prerelease: Bool
        let tag_name, target_commitish, body: String
        let assets: [Asset]
    }
    private struct Run: Decodable {
        let id, run_attempt: Int
        let repository, head_repository: Actor
        let path, event, head_branch, head_sha, status: String
        let conclusion: String?
    }
    private struct Jobs: Decodable {
        struct Job: Decodable {
            let run_id: Int
            let name, status, head_sha: String
            let conclusion: String?
        }
        let jobs: [Job]
    }
    private struct LegacyArtifacts: Decodable {
        struct Artifact: Decodable {
            let name: String
            let size_in_bytes: Int
            let digest: String?
        }
        let artifacts: [Artifact]
    }

    static func check(current: String, token: String?) async throws -> Self? {
        try await check(current: current, fetch: retrying { path, limit in
            let endpoint = "repos/\(repo)/\(path)"
            let accept = path.hasPrefix("releases/assets/") ? "application/octet-stream" : "application/vnd.github+json"
            if let token {
                return try await Client.request(endpoint, accept: accept, limit: limit, token: token)
            }
            return try await Client.cli(endpoint, accept: accept, limit: limit)
        })
    }

    static func check(current: String, fetch: @escaping Fetch) async throws -> Self? {
        func components(_ version: String) -> [Int32]? {
            let values = version.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int32($0) }
            guard values.count == 3, values.allSatisfy({ $0 >= 0 }),
                  values.map({ String($0) }).joined(separator: ".") == version else { return nil }
            return values
        }
        func hex(_ text: String, count: Int) -> Bool {
            text.utf8.count == count && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
        func metadata<T: Decodable>(_ path: String, _ failure: Failure) async throws -> T {
            let bytes = try await fetch(path, 1024 * 1024)
            guard let value = try? JSONDecoder().decode(T.self, from: bytes) else { throw failure }
            return value
        }

        let release: Release = try await metadata("releases/latest", .release)
        let version = String(release.tag_name.dropFirst())
        let assets = release.assets.filter { $0.name == archive }
        let links = release.body.components(separatedBy: "[Verified build](https://github.com/\(repo)/actions/runs/")
        guard !release.draft, !release.prerelease, release.author.id == actionsBot,
              release.tag_name == "v" + version, let next = components(version), let installed = components(current),
              hex(release.target_commitish, count: 40), links.count == 2, let end = links[1].firstIndex(of: ")"),
              let id = Int(links[1][..<end]), id > 0, links[1][..<end] == String(id),
              assets.count == 1, let asset = assets.first, asset.id > 0, asset.uploader.id == actionsBot,
              asset.state == "uploaded", (1...32 * 1024 * 1024).contains(asset.size),
              let digest = asset.digest, digest.hasPrefix("sha256:") else { throw Failure.release }
        let sha = String(digest.dropFirst(7))
        guard hex(sha, count: 64) else { throw Failure.release }

        // Check Actions access at setup even if already running this release.
        let path = "actions/runs/\(id)"
        let run: Run = try await metadata(path, .build)
        guard run.id == id, run.run_attempt > 0, run.head_sha == release.target_commitish,
              run.repository.id == repoID, run.head_repository.id == repoID,
              run.head_branch == "main", run.event == "push", run.path == ".github/workflows/build.yml"
        else { throw Failure.build }
        // Publishing is the last job. GitHub exposes the release just before
        // it marks the workflow successful. Wait instead of trusting it early.
        if run.conclusion == nil, ["in_progress", "queued", "waiting", "pending"].contains(run.status) {
            throw Failure.pending
        }
        guard run.status == "completed", run.conclusion == "success" else { throw Failure.build }
        guard installed.lexicographicallyPrecedes(next) else { return nil }

        if version == "0.7.0" {
            // The last release without a durable digest in its successful job name.
            let listing: LegacyArtifacts = try await metadata("\(path)/artifacts", .build)
            guard listing.artifacts.contains(where: {
                $0.name == archive && $0.size_in_bytes == asset.size && $0.digest == digest
            }) else { throw Failure.build }
        } else {
            let jobs: Jobs = try await metadata("\(path)/attempts/\(run.run_attempt)/jobs", .build)
            guard jobs.jobs.contains(where: {
                $0.run_id == id && $0.head_sha == run.head_sha && $0.name == "Mac SHA256 \(sha)" &&
                    $0.status == "completed" && $0.conclusion == "success"
            }) else { throw Failure.build }
        }
        return Self(version: version, sha256: sha, size: asset.size, assetID: asset.id, fetch: fetch)
    }

    func download(to destination: URL) async throws {
        let data = try await fetch("releases/assets/\(assetID)", size)
        guard data.count == size,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == sha256
        else { throw Failure.archive }
        try Task.checkCancellation()
        do { try data.write(to: destination, options: .withoutOverwriting) }
        catch { throw Failure.storage }
    }

    final class Client: NSObject, URLSessionTaskDelegate {
        // A fresh request keeps the private-repo Authorization header off the CDN.
        static func redirect(from source: URL?, to target: URL?) -> URLRequest? {
            guard let source, source.scheme == "https", source.host == "api.github.com",
                  source.path.hasPrefix("/repos/\(GitHubRelease.repo)/releases/assets/"),
                  let target, target.scheme == "https", target.host == "release-assets.githubusercontent.com",
                  target.user == nil, target.password == nil, target.port == nil else { return nil }
            return URLRequest(url: target)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(Self.redirect(from: response.url, to: request.url))
        }

        static func request(_ endpoint: String, accept: String, limit: Int, token: String) async throws -> Data {
            guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure.login }
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.urlCredentialStorage = nil
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 120
            let session = URLSession(configuration: config, delegate: Client(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let url = URL(string: "https://api.github.com/\(endpoint)")!
            var request = URLRequest(url: url)
            request.setValue("Keyline-Updater", forHTTPHeaderField: "User-Agent")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(accept, forHTTPHeaderField: "Accept")
            do {
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse,
                      http.url == url || redirect(from: url, to: http.url) != nil else { throw Failure.response }
                if http.statusCode == 429 || (http.statusCode == 403 &&
                    (http.value(forHTTPHeaderField: "X-RateLimit-Remaining") == "0" ||
                     http.value(forHTTPHeaderField: "Retry-After") != nil)) {
                    throw Failure.rateLimit
                }
                if [401, 403, 404].contains(http.statusCode), http.url == url { throw Failure.login }
                if [408, 500, 502, 503, 504].contains(http.statusCode) ||
                    (http.statusCode == 403 && http.url != url) {
                    throw Failure.interrupted
                }
                guard http.statusCode == 200, http.expectedContentLength <= Int64(limit) else { throw Failure.response }
                var data = Data()
                data.reserveCapacity(limit)
                for try await byte in bytes {
                    guard data.count < limit else { throw Failure.response }
                    data.append(byte)
                }
                return data
            } catch let failure as Failure { throw failure }
              catch let error as URLError where [.timedOut, .networkConnectionLost, .cannotFindHost,
                    .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet].contains(error.code) {
                throw Failure.interrupted
            }
              catch { throw Failure.response } // Never surface a signed download URL.
        }

        // GitHub can return a 403 for throttling. Asking for a replacement
        // token in that case would interrupt a working login.
        static func cliFailure(_ exit: Int32, body: Data) -> Failure {
            let fields = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            let status = (fields?["status"] as? String) ?? (fields?["status"] as? NSNumber)?.stringValue
            let message = (fields?["message"] as? String)?.lowercased()
            if status == "429" || (status == "403" && message?.contains("rate limit") == true) { return .rateLimit }
            if exit == 4 || ["401", "403", "404"].contains(status ?? "") { return .login }
            if exit == 1 && (status == nil || ["408", "500", "502", "503", "504"].contains(status ?? "")) {
                return .interrupted
            }
            return .response
        }

        // Let gh use its own login. Never ask it for the credential or inherit
        // caller-provided tokens, debug, proxy, config, PATH or host overrides.
        static func cli(_ endpoint: String, accept: String, limit: Int) async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result {
                        guard let binary = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"].first(where: {
                            FileManager.default.isExecutableFile(atPath: $0)
                        }) else { throw Failure.login }
                        let process = Process()
                        process.executableURL = URL(fileURLWithPath: binary)
                        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
                        process.environment = [
                            "HOME": FileManager.default.homeDirectoryForCurrentUser.path, "PATH": "/usr/bin:/bin",
                            "GH_PAGER": "cat", "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1"
                        ]
                        process.arguments = ["api", "--hostname", "github.com", "-H", "Accept: \(accept)", endpoint]
                        let output = Pipe()
                        process.standardInput = FileHandle.nullDevice
                        process.standardError = FileHandle.nullDevice
                        process.standardOutput = output
                        try process.run()
                        DispatchQueue.global().asyncAfter(deadline: .now() + 120) { [weak process] in
                            if let process, process.isRunning { process.terminate() }
                        }
                        defer { if process.isRunning { process.terminate() } }
                        var data = Data()
                        while let chunk = try output.fileHandleForReading.read(upToCount: 65536), !chunk.isEmpty {
                            guard data.count + chunk.count <= limit else { throw Failure.response }
                            data.append(chunk)
                        }
                        process.waitUntilExit()
                        guard process.terminationStatus == 0 else {
                            if process.terminationReason == .uncaughtSignal { throw Failure.interrupted }
                            throw cliFailure(process.terminationStatus, body: data)
                        }
                        return data
                    })
                }
            }
        }
    }
}
