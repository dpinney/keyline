import AppKit
import Security
import LocalAuthentication

// Keep private repository credentials separate from the launcher's accounts.
// An existing GitHub CLI login is used in place, never copied into this item.
enum UpdateAccess {
    static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "org.pinney.keyline.updater",
        kSecAttrAccount as String: "dpinney/keyline"
    ]

    static func load(silent: Bool) throws -> String? {
        var request = query
        request[kSecReturnData as String] = true
        if silent {
            let context = LAContext()
            context.interactionNotAllowed = true
            request[kSecUseAuthenticationContext as String] = context
        }
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        if silent && (status == errSecInteractionNotAllowed || status == errSecNotAvailable) {
            throw InstallError("Unlock your login Keychain to check for updates.", .locked)
        }
        guard status == errSecSuccess, let data = value as? Data,
              let token = String(data: data, encoding: .utf8) else { throw GitHubRelease.Failure.login }
        return token
    }

    static func save(_ token: String?) throws {
        guard let token else {
            let status = SecItemDelete(query as CFDictionary)
            guard [errSecSuccess, errSecItemNotFound].contains(status) else { throw InstallError("Couldn’t remove the saved GitHub token.") }
            return
        }
        let item = [kSecValueData as String: Data(token.utf8)]
        var status = SecItemUpdate(query as CFDictionary, item as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(item) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw InstallError("Couldn’t save the GitHub token in your login Keychain.") }
    }
}

@main
@MainActor
final class Updater: NSObject, NSApplicationDelegate {
    private var mode = ""
    private var request = ""
    private var busy = false
    private var approved = false
    private var automatic: Bool { mode == "auto" }
    private var installer: Bool { Bundle.main.bundleIdentifier == "org.pinney.keyline.installer" }
    private var progress: NSPanel?

    static func main() {
        let app = NSApplication.shared
        let delegate = Updater()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        // Allow standard keyboard shortcuts in the optional secure field.
        let menu = NSMenu()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        menu.addItem(NSMenuItem())
        let editing = NSMenuItem()
        menu.addItem(editing)
        editing.submenu = edit
        app.mainMenu = menu
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if installer { start("install", id: "") }
        // Opening a helper in Finder should never start an update.
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            if self?.busy != true { NSApp.terminate(nil) }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !installer, urls.count == 1, let url = urls.first, url.scheme == "keyline-update",
              let kind = url.host, ["manual", "account", "auto", "setup"].contains(kind),
              let id = UUID(uuidString: url.lastPathComponent), url.absoluteString == "keyline-update://\(kind)/\(id.uuidString)",
              Bundle.main.bundleURL.path == Installation.target.appendingPathComponent("Contents/Helpers/Keyline Updater.app").path
        else { return }
        start(kind, id: id.uuidString)
    }

    // A link opened by another app or a web page must not initiate a check,
    // show a credential prompt, or request a restart. Match a pending request.
    private func requestedByLauncher() async -> Bool {
        let center = DistributedNotificationCenter.default()
        let name = Notification.Name("org.pinney.keyline.update.approved." + request)
        let observer = center.addObserver(forName: name, object: mode, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.approved = true }
        }
        defer { center.removeObserver(observer) }
        response("confirm")
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(100))
            if approved { return true }
        }
        return false
    }

    private func start(_ kind: String, id: String) {
        guard !busy else { return }
        busy = true
        mode = kind
        request = id
        Task {
            do {
                if installer { try await install() }
                else if await requestedByLauncher() { try await update() }
            } catch {
                // The launcher gets only an error category. Never broadcast
                // account details, local paths or signed download URLs.
                let failure = error as? GitHubRelease.Failure
                response(failure?.rawValue ?? (error as? InstallError)?.stage.rawValue ?? "error")
                if !automatic {
                    let recovery = !installer && mode == "manual" && failure != .pending && failure != .storage
                    let choice = alert("Keyline couldn’t finish", error.localizedDescription,
                                       buttons: recovery ? ["OK", "Get Mac Installer…"] : ["OK"])
                    if recovery && choice == 1 {
                        NSWorkspace.shared.open(URL(string: "https://github.com/dpinney/keyline/releases/latest/download/Keyline-Mac-Installer.zip")!)
                    }
                }
            }
            NSApp.terminate(nil)
        }
    }

    private func response(_ message: String) {
        guard !request.isEmpty else { return }
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("org.pinney.keyline.update.reply"), object: request + "/" + message,
            userInfo: nil, deliverImmediately: true)
    }

    private func showProgress(_ title: String) {
        guard !automatic else { return }
        progress?.orderOut(nil)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 340, height: 86),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Keyline"
        let label = NSTextField(labelWithString: title)
        label.frame = NSRect(x: 22, y: 47, width: 300, height: 19)
        let bar = NSProgressIndicator(frame: NSRect(x: 22, y: 20, width: 296, height: 14))
        bar.style = .bar
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        panel.contentView?.addSubview(label)
        panel.contentView?.addSubview(bar)
        panel.center()
        panel.orderFrontRegardless()
        progress = panel
    }

    @discardableResult
    private func alert(_ title: String, _ detail: String, buttons: [String] = ["OK"], input: NSView? = nil) -> Int {
        progress?.orderOut(nil)
        let box = NSAlert()
        box.messageText = title
        box.informativeText = detail
        box.alertStyle = .informational
        for title in buttons { box.addButton(withTitle: title) }
        if let input { box.accessoryView = input; box.window.initialFirstResponder = input }
        NSApp.activate(ignoringOtherApps: true)
        return box.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    }

    private func install() async throws {
        let info = Bundle.main.infoDictionary!
        guard let version = info["CFBundleShortVersionString"] as? String, let digest = info["KeylineSHA256"] as? String,
              let payload = Bundle.main.url(forResource: "Keyline", withExtension: "zip") else {
            throw InstallError("The installer is incomplete. Download the latest Mac installer again.")
        }
        guard alert("Install Keyline \(version)?",
                    "Keyline will quit, install in Applications and reopen. This Mac will keep a dedicated signing key in your login Keychain. Future GitHub updates install when Keyline is hidden. You can turn this off in General settings.",
                    buttons: ["Install and Open", "Cancel"]) == 0 else { return }
        showProgress("Verifying and signing Keyline…")
        let transaction = try Installation()
        try await transaction.prepare(version: version, digest: digest, installing: true) { archive in
            try FileManager.default.copyItem(at: payload, to: archive)
        }
        showProgress("Opening Keyline…")
        try await transaction.apply(version: version, installing: true, background: false) {}
    }

    private func configure() async throws {
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 330, height: 24))
        field.placeholderString = "Token or leave blank for GitHub CLI"
        let link = URL(string: "https://github.com/settings/personal-access-tokens/new?name=Keyline%20Updates&target_name=dpinney&actions=read&contents=read&expires_in=365")!
        let saved = (try? UpdateAccess.load(silent: false)) != nil
        while true {
            let choice = alert("GitHub access for updates",
                "Use GitHub CLI or create a token for dpinney/keyline with read access to Contents and Actions. Keyline verifies the token before saving it in Keychain.\(saved ? " Connecting with GitHub CLI removes the saved token." : "")",
                buttons: ["Connect", "Create Token…", "Cancel"] + (saved ? ["Forget Token"] : []), input: field)
            switch choice {
            case 0:
                let token = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                showProgress("Verifying GitHub access…")
                do {
                    _ = try await GitHubRelease.check(current: Installation.version, token: token.isEmpty ? nil : token)
                    try UpdateAccess.save(token.isEmpty ? nil : token)
                    alert("GitHub connected", "Keyline can now check for updates. Choose Check for Updates to install a newer release now.")
                    response("connected")
                    return
                } catch GitHubRelease.Failure.login {
                    alert("GitHub access denied", "Verify the repository and both read permissions, or sign in with GitHub CLI.")
                }
            case 1:
                // Reopen the secure dialog first so it won't take focus back from GitHub.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { NSWorkspace.shared.open(link) }
            case 3:
                try UpdateAccess.save(nil)
                response("forgotten")
                return
            default:
                response(mode == "account" ? "cancelled" : "login")
                return
            }
        }
    }

    private func update() async throws {
        if mode == "account" { try await configure(); return }
        if mode == "manual" { showProgress("Checking GitHub…") }
        let available: GitHubRelease?
        do {
            available = try await GitHubRelease.check(current: Installation.version, token: UpdateAccess.load(silent: automatic))
        } catch GitHubRelease.Failure.login {
            if automatic { response("login") } else { try await configure() }
            return
        }
        guard let release = available else {
            if mode == "manual" { alert("Keyline is up to date", "You’re running Keyline \(Installation.version).") }
            response("ok")
            return
        }
        if automatic {
            if (try? String(contentsOf: Installation.failed, encoding: .utf8)) == release.version {
                response("blocked")
                return
            }
        } else {
            guard alert("Update Keyline to \(release.version)?",
                        "Keyline will verify the download, sign it on this Mac and reopen. A backup of the current version will be saved.",
                        buttons: ["Install and Restart", "Later"]) == 0 else { response("later"); return }
        }
        showProgress("Downloading Keyline…")
        let transaction = try Installation()
        try await transaction.prepare(version: release.version, digest: release.sha256, installing: false) {
            try await release.download(to: $0)
            self.showProgress("Verifying and signing Keyline…")
        }
        showProgress("Restarting Keyline…")
        try await transaction.apply(version: release.version, installing: false, background: automatic) {
            self.response("quit")
        }
    }
}
