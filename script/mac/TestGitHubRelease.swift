import Foundation

@main
struct TestGitHubRelease {
    static let digest = "0eb3e36bfb24dcd9bb1d1bece1531216b59539a8fde17ee80224af0653c92aa3"
    static let commit = String(repeating: "a", count: 40)

    static func fixture(replacing key: String = "", with replacement: String = "") -> GitHubRelease.Fetch {
        { path, limit in
            let value: String
            switch path {
            case "releases/latest":
                value = """
                {"tag_name":"v0.10.1","body":"[Verified build](https://github.com/dpinney/keyline/actions/runs/123)",
                 "draft":false,"prerelease":false,"target_commitish":"\(commit)","author":{"id":41898282},
                 "assets":[{"id":99,"name":"Keyline-macOS-arm64.zip","size":7,"state":"uploaded",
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
                precondition(limit == 7)
                value = "archive"
            default: fatalError("Unexpected endpoint \(path)")
            }
            return Data((key.isEmpty ? value : value.replacingOccurrences(of: key, with: replacement)).utf8)
        }
    }

    static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("Keyline.zip")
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
        print("Private release checks passed.")
        if CommandLine.arguments.contains("--live") {
            guard let token = ProcessInfo.processInfo.environment["GH_TOKEN"],
                  let live = try await GitHubRelease.check(current: "0.0.0", token: token)
            else { fatalError("A read-only token and an existing release are required.") }
            try await live.download(to: dir.appendingPathComponent("Previous.zip"))
            print("Verified Keyline \(live.version) from GitHub (\(live.size) bytes, SHA-256 \(live.sha256)).")
        }
    }
}
