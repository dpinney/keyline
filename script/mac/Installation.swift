import AppKit
import Darwin

struct InstallError: LocalizedError {
    enum Stage: String { case install, permissions, signing, backup, restart, locked }
    let message: String
    let stage: Stage
    init(_ text: String, _ stage: Stage = .install) {
        message = text
        self.stage = stage
    }
    var errorDescription: String? { message }
}

/// The installer and the installed helper share this transaction. No system
/// service, admin shell, user-supplied destination or executable from the
/// downloaded bundle participates in preparing the update.
@MainActor
final class Installation {
    static let target = URL(fileURLWithPath: "/Applications/Keyline.app")
    static let state = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Keyline/Updates")
    static let failed = state.appendingPathComponent("failed-version")
    private let files = FileManager.default
    private let stage: URL
    private let original: UInt64?
    private var preserveStage = false
    private let lock: Int32
    private var candidate: URL { stage.appendingPathComponent("new/Keyline.app") }
    private var acknowledged = false

    static var version: String {
        // Bundle caches Info.plist across an exchange of directories.
        guard let data = try? Data(contentsOf: target.appendingPathComponent("Contents/Info.plist")),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return "" }
        return plist["CFBundleShortVersionString"] as? String ?? ""
    }

    private static func inode(_ url: URL) throws -> UInt64? {
        var st = stat()
        if lstat(url.path, &st) != 0 {
            if errno == ENOENT { return nil }
            throw InstallError("Cannot inspect the app in Applications.")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else {
            throw InstallError("The installation folder is a link or belongs to a different user.")
        }
        return UInt64(st.st_ino)
    }

    init() throws {
        let state = Self.state
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        _ = try Self.inode(state)
        let descriptor = open(state.appendingPathComponent("lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw InstallError("Cannot lock the update folder.") }
        do {
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw InstallError("Another update is running.") }
            original = try Self.inode(Self.target)
            stage = Self.target.deletingLastPathComponent().appendingPathComponent(".Keyline-\(UUID().uuidString)")
            do {
                try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            } catch {
                throw InstallError("Couldn’t prepare the update in Applications. Check free space and write access to Applications.", .permissions)
            }
            lock = descriptor
        } catch {
            close(descriptor)
            throw error
        }
    }

    deinit {
        if !preserveStage { try? FileManager.default.removeItem(at: stage) }
        close(lock)
    }

    func prepare(version: String, digest: String, installing: Bool, download: (URL) async throws -> Void) async throws {
        try await download(stage.appendingPathComponent("update.zip"))
        let state = Self.state
        let home = files.homeDirectoryForCurrentUser
        let script = Bundle.main.resourceURL!.appendingPathComponent("sign.sh")
        let args = [script.path, installing ? "install" : "update", stage.path, digest, version,
                    Self.version, home.appendingPathComponent("Library/Keychains/login.keychain-db").path,
                    state.path, Self.target.path]
        try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/bash")
            process.arguments = args
            process.environment = ["HOME": home.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                                   "TMPDIR": FileManager.default.temporaryDirectory.path]
            let pipe = Pipe()
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            try process.run()
            let messages = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let reason = messages.split(separator: "\n").last { $0.hasPrefix("Keyline: ") }
                throw InstallError(reason.map(String.init) ?? "Couldn’t verify or sign Keyline. Unlock your login Keychain and try again.", .signing)
            }
        }.value
        if original != nil {
            let backup = state.appendingPathComponent("Previous-Update.zip")
            guard rename(stage.appendingPathComponent("previous.zip").path, backup.path) == 0 else {
                throw InstallError("Couldn’t save the previous version. Check free space in your home folder. The existing app is unchanged.", .backup)
            }
        }
    }

    private var running: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: "org.pinney.keyline").filter { !$0.isTerminated }
    }

    private func exchange() throws {
        let result = renamex_np(candidate.path, Self.target.path, UInt32(original == nil ? RENAME_EXCL : RENAME_SWAP))
        if result != 0 { throw InstallError("Couldn’t replace Keyline in Applications. Check folder permissions and System Settings → Privacy & Security → App Management.", .permissions) }
    }

    // A successful Launch Services request alone doesn't prove a healthy start.
    private func launch(installing: Bool, background: Bool) async throws {
        let id = UUID().uuidString
        let center = DistributedNotificationCenter.default()
        let observer = center.addObserver(forName: Notification.Name("org.pinney.keyline.ready"),
                                          object: id, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.acknowledged = true }
        }
        defer { center.removeObserver(observer) }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = !background
        config.hides = background
        config.arguments = ["--keyline-ready", id] + (installing ? ["--keyline-installed"] : [])
            + (background ? ["--keyline-background"] : [])
        let app = try await NSWorkspace.shared.openApplication(at: Self.target, configuration: config)
        for _ in 0..<(installing ? 720 : 180) {
            try await Task.sleep(for: .milliseconds(250))
            if app.isTerminated { break }
            if acknowledged && app.isFinishedLaunching && app.bundleIdentifier == "org.pinney.keyline" {
                try await Task.sleep(for: .seconds(2))
                if !app.isTerminated { return }
                break
            }
        }
        throw InstallError("The new version didn’t finish launching.", .restart)
    }

    func apply(version: String, installing: Bool, background: Bool, requestQuit: () -> Void) async throws {
        guard let expected = try Self.inode(candidate), try Self.inode(Self.target) == original else {
            throw InstallError("The installed app changed during preparation.")
        }
        if installing {
            for app in running where app.bundleURL?.path == Self.target.path { _ = app.terminate() }
        } else {
            requestQuit()
        }
        for _ in 0..<80 {
            if running.isEmpty { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        guard running.isEmpty, try Self.inode(Self.target) == original, try Self.inode(candidate) == expected else {
            throw InstallError("Quit all copies of Keyline and try again.", .restart)
        }
        do { try exchange() }
        catch {
            if original != nil { NSWorkspace.shared.open(Self.target) }
            throw error
        }
        do {
            try await launch(installing: installing, background: background)
            try? files.removeItem(at: Self.failed)
        } catch {
            try? version.write(to: Self.failed, atomically: true, encoding: .utf8)
            if original != nil {
                preserveStage = true
                guard running.isEmpty, try Self.inode(Self.target) == expected, try Self.inode(candidate) == original else {
                    throw InstallError("Startup wasn’t confirmed. The previous app is saved at \(Self.state.path)/Previous-Update.zip.")
                }
                try exchange()
                preserveStage = false
                NSWorkspace.shared.open(Self.target)
                throw InstallError("Keyline didn’t start. The previous version has been restored.")
            }
            throw error
        }
    }
}
