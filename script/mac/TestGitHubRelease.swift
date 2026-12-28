import Foundation

#if !REHEARSE_UPDATE
@main
#endif
struct TestGitHubRelease {
    static let digest = "0eb3e36bfb24dcd9bb1d1bece1531216b59539a8fde17ee80224af0653c92aa3"
    static let commit = String(repeating: "a", count: 40)

    static func fixture(replacing key: String = "", with replacement: String = "",
                        version: String = "0.10.1", digest: String = TestGitHubRelease.digest,
                        archive: Data? = nil) -> GitHubRelease.Fetch {
        { path, limit in
            let value: String
            switch path {
            case "releases/latest":
                value = """
                {"tag_name":"v\(version)","body":"[Verified build](https://github.com/dpinney/keyline/actions/runs/123)",
                 "draft":false,"prerelease":false,"target_commitish":"\(commit)","author":{"id":41898282},
                 "assets":[{"id":99,"name":"Keyline-macOS-arm64.zip","size":\(archive?.count ?? 7),"state":"uploaded",
                 "uploader":{"id":41898282},"digest":"sha256:\(digest)"}]}
                """
            case "actions/runs/123":
                value = """
                {"id":123,"run_attempt":2,"path":".github/workflows/build.yml","head_branch":"main","event":"push",
                 "head_sha":"\(commit)","status":"completed","conclusion":"success",
                 "repository":{"id":1491847781},"head_repository":{"id":1491847781}}
                """
            case "actions/runs/123/attempts/2/jobs":
                value = """
                {"jobs":[{"name":"Mac SHA256 \(digest)","run_id":123,"head_sha":"\(commit)","status":"completed","conclusion":"success"}]}
                """
            case "releases/assets/99":
                precondition(limit == (archive?.count ?? 7))
                if let archive { return archive }
                value = "archive"
            default: fatalError("Unexpected endpoint \(path)")
            }
            return Data((key.isEmpty ? value : value.replacingOccurrences(of: key, with: replacement)).utf8)
        }
    }

    actor Attempts {
        private var count = 0
        func record() -> Int { count += 1; return count }
        func expect(_ expected: Int) { precondition(count == expected) }
    }

    static func rehearsal(version: String, digest: String, archive: Data) -> GitHubRelease.Fetch {
        let attempts = Attempts()
        let original = fixture(version: version, digest: digest, archive: archive)
        return GitHubRelease.retrying({ path, limit in
            if path == "releases/assets/99", await attempts.record() == 1 {
                print("Simulating an interrupted ZIP transfer")
                return Data(archive.prefix(archive.count / 2))
            }
            return try await original(path, limit)
        }, pause: { _ in })
    }

#if !REHEARSE_UPDATE
    // Shared hosted runners can exhaust GitHub's anonymous quota. Only this
    // test executable can fall back to the workflow's read-only GitHub CLI.
    static func checkedDownload(to file: URL) async throws -> GitHubRelease {
        do {
            guard let live = try await GitHubRelease.check(current: "0.0.0") else {
                throw GitHubRelease.Failure.release
            }
            try await live.download(to: file)
            return live
        } catch GitHubRelease.Failure.rateLimit {
            let env = ProcessInfo.processInfo.environment
            guard env["GITHUB_ACTIONS"] == "true", env["GH_TOKEN"] != nil else {
                throw GitHubRelease.Failure.rateLimit
            }
            print("Hosted runner rate limited. Rechecking the release with the read-only workflow token.")
            let fetch: GitHubRelease.Fetch = { path, limit in
                let process = Process(), pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                let accept = path.hasPrefix("releases/assets/") ? "application/octet-stream" : "application/vnd.github+json"
                process.arguments = ["gh", "api", "--hostname", "github.com", "-H", "Accept: \(accept)",
                                     "repos/dpinney/keyline/\(path)"]
                process.standardOutput = pipe
                try process.run()
                defer { if process.isRunning { process.terminate() } }
                var bytes = Data()
                while let block = try pipe.fileHandleForReading.read(upToCount: 65536), !block.isEmpty {
                    guard bytes.count + block.count <= limit else { throw GitHubRelease.Failure.response }
                    bytes.append(block)
                }
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { throw GitHubRelease.Failure.response }
                return bytes
            }
            guard let live = try await GitHubRelease.check(current: "0.0.0", fetch: fetch) else {
                throw GitHubRelease.Failure.release
            }
            try await live.download(to: file)
            return live
        }
    }

    static func testRetries(_ destination: URL) async throws {
        let metadata = Attempts()
        let check = GitHubRelease.retrying({ path, limit in
            if path == "releases/latest", await metadata.record() == 1 { return Data() }
            return try await fixture()(path, limit)
        }, pause: { _ in })
        _ = try await GitHubRelease.check(current: "0.9.0", fetch: check)
        await metadata.expect(2)
        let attempts = Attempts()
        let fetch = GitHubRelease.retrying({ path, limit in
            if path == "releases/assets/99" {
                switch await attempts.record() {
                case 1: throw GitHubRelease.Failure.interrupted
                case 2: return Data("arc".utf8)
                default: break
                }
            }
            return try await fixture()(path, limit)
        }, pause: { _ in })
        guard let update = try await GitHubRelease.check(current: "0.8.2", fetch: fetch) else {
            fatalError("Missing update after an interrupted download")
        }
        try await update.download(to: destination)
        await attempts.expect(3)
        let bytes = try Data(contentsOf: destination)
        precondition(bytes == Data("archive".utf8))
        // A verified download must never overwrite an existing file, even if
        // another update created it after the check started.
        let existing = Data("untouched".utf8)
        try existing.write(to: destination)
        do {
            try await update.download(to: destination)
            fatalError("Replaced an existing download")
        } catch GitHubRelease.Failure.storage {}
        let intact = try Data(contentsOf: destination)
        precondition(intact == existing)
        await attempts.expect(4)
        for failure in [GitHubRelease.Failure.rateLimit, .response, .archive, .storage, .build, .interrupted] {
            let calls = Attempts()
            let alwaysFails = GitHubRelease.retrying({ _, _ in
                _ = await calls.record()
                throw failure
            }, pause: { _ in })
            do {
                _ = try await alwaysFails("releases/latest", 32)
                fatalError("Accepted failed request")
            } catch let error as GitHubRelease.Failure {
                precondition(error == failure)
                await calls.expect(failure == .interrupted ? 3 : 1)
            }
        }
        do {
            _ = try await GitHubRelease.check(current: "0.8.2", fetch: fixture(
                replacing: #""status":"completed","conclusion":"success""#,
                with: #""status":"in_progress","conclusion":null"#))
            fatalError("Accepted a release while still publishing")
        } catch GitHubRelease.Failure.pending {}
        print("Interrupted and truncated downloads recovered. Preserved existing files and rejected unfinished builds.")
    }

    static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("Keyline.zip")
        try await testRetries(dir.appendingPathComponent("Retried.zip"))
        for current in ["0.10.1", "0.10.2", "1.0.0"] {
            let release = try await GitHubRelease.check(current: current, fetch: fixture())
            precondition(release == nil)
        }
        for (from, to) in [
            ("v0.10.1", "v0.10.1-rc1"), ("v0.10.1", "v0.010.1"), ("false", "true"),
            ("41898282", "42"), ("uploaded", "pending"), ("1491847781", "1"),
            ("main", "branch"), ("build.yml", "other.yml"), ("success", "failure"),
            ("push", "pull_request"), ("runs/123", "runs/123?x"), ("Mac SHA256", "Unverified"),
            ("sha256:" + digest, "sha256:" + String(repeating: "1", count: 64)),
            ("target_commitish\":\"" + commit, "target_commitish\":\"" + String(repeating: "f", count: 40)),
            ("archive", "tamper!"), ("archive", "short")
        ] {
            do {
                let release = try await GitHubRelease.check(current: "0.9.9", fetch: fixture(replacing: from, with: to))
                try await release?.download(to: file)
                fatalError("Accepted invalid fixture \(from)")
            } catch is GitHubRelease.Failure {
                precondition(!FileManager.default.fileExists(atPath: file.path))
            }
        }
        let release = try await GitHubRelease.check(current: "0.9.9", fetch: fixture())
        precondition(release?.version == "0.10.1" && release?.sha256 == digest)
        try await release?.download(to: file)
        let bytes = try Data(contentsOf: file)
        precondition(bytes == Data("archive".utf8))
        let source = URL(string: "https://api.github.com/repos/dpinney/keyline/releases/assets/99")!
        let cdn = URL(string: "https://release-assets.githubusercontent.com/archive")!
        let redirect = GitHubRelease.Client.redirect(from: source, to: cdn)
        precondition(redirect?.url == cdn && redirect?.value(forHTTPHeaderField: "Authorization") == nil)
        precondition(GitHubRelease.Client.redirect(from: cdn, to: cdn) == nil)
        precondition(GitHubRelease.Client.redirect(from: source.deletingLastPathComponent().deletingLastPathComponent(), to: cdn) == nil)
        for host in ["http://release-assets.githubusercontent.com", "https://example.com", "https://user@release-assets.githubusercontent.com"] {
            precondition(GitHubRelease.Client.redirect(from: source, to: URL(string: host)) == nil)
        }
        print("Public release checks passed.")
        if CommandLine.arguments.contains("--live") {
            #if !REHEARSE_UPDATE
            let previous = dir.appendingPathComponent("Previous.zip")
            let live = try await checkedDownload(to: previous)
            if live.version == "0.9.1", let root = ProcessInfo.processInfo.environment["RUNNER_TEMP"] {
                try FileManager.default.copyItem(at: previous, to: URL(fileURLWithPath: root).appendingPathComponent("Keyline-0.9.1.zip"))
            }
            print("Verified Keyline \(live.version) from GitHub (\(live.size) bytes, SHA-256 \(live.sha256)).")
            #endif
        }
    }
#endif
}
