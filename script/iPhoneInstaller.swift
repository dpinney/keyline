import AppKit
import SwiftUI

@main
enum InstallerEntry {
    @MainActor static func main() {
        if CommandLine.arguments.contains("--self-test") {
            do { try InstallerProject.selfTest() }
            catch {
                fputs("Installer check failed. \(error.localizedDescription)\n", stderr)
                exit(1)
            }
            return
        }
        InstallerApp.main()
    }
}

private final class InstallerDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

private struct InstallerApp: App {
    @NSApplicationDelegateAdaptor(InstallerDelegate.self) private var delegate

    var body: some Scene {
        Window("Keyline iPhone Installer", id: "installer") {
            InstallerView()
                .onAppear { NSApp.activate(ignoringOtherApps: true) }
        }
        .windowResizability(.contentSize)
    }
}

@MainActor
private final class Installer: ObservableObject {
    enum Phase { case ready, working, failed, installed }
    @Published var phase = Phase.ready
    @Published var step = ""
    @Published var message = ""
    @Published var log = ""
    @Published var expires = UserDefaults.standard.string(forKey: "profileExpiry") ?? ""
    private var errorLine = ""
    private var lastExpiration = ""
    private var needsManualLaunch = false
    private var signing: SigningChoice? {
        UserDefaults.standard.string(forKey: "signingChoice").flatMap(SigningChoice.init)
    }

    var title: String {
        switch phase {
        case .ready: "Install Keyline on your iPhone"
        case .working: step
        case .installed: "Keyline is installed"
        case .failed: "Installation needs attention"
        }
    }

    var detail: String {
        switch phase {
        case .ready: "Connect and unlock your iPhone. The installer uses Xcode on this Mac to sign, install and open Keyline."
        case .working: "Keep your iPhone connected and unlocked. The first build downloads dependencies and may take several minutes."
        case .installed: needsManualLaunch ? "Unlock your iPhone and tap Keyline to open it." : "Keyline opened on your iPhone. Run this installer again to renew the development build."
        case .failed: message
        }
    }

    func start() {
        guard phase != .working else { return }
        step = "Preparing Keyline"
        phase = .working
        log = ""
        message = ""
        errorLine = ""
        lastExpiration = ""
        needsManualLaunch = false
        let saved = signing
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let project = try InstallerProject.local()
                try project.prepare(saved)
                let code = try project.install { line in
                    DispatchQueue.main.async { self.accept(line) }
                }
                DispatchQueue.main.async { self.finish(code) }
            } catch {
                DispatchQueue.main.async { self.fail(error.localizedDescription) }
            }
        }
    }

    private func accept(_ line: String) {
        func value(_ prefix: String) -> String? {
            line.hasPrefix(prefix) ? String(line.dropFirst(prefix.count)) : nil
        }
        if let choice = value("Keyline signing: ").flatMap(SigningChoice.init) {
            UserDefaults.standard.set(choice.stored, forKey: "signingChoice")
            return
        }
        if let progress = value("Keyline step: ") { step = progress }
        if let date = value("Keyline profile expires: ") { lastExpiration = date }
        if line.hasPrefix("Keyline installed: ") { needsManualLaunch = true }
        if let problem = value("Keyline: ") { errorLine = problem }
        if line.hasPrefix("No iPhone available.") { errorLine = line }
        if !line.isEmpty {
            log.append(line + "\n")
            if log.utf8.count > 48_000 { log = String(log.suffix(24_000)) }
        }
    }

    private func finish(_ code: Int32) {
        if code == 0 {
            expires = lastExpiration
            UserDefaults.standard.set(expires, forKey: "profileExpiry")
            phase = .installed
        } else if errorLine == "Installation cancelled." {
            phase = .ready
        } else if errorLine.contains("Open Keyline.xcodeproj in Xcode. Sign in") {
            fail("Open the Xcode project and sign in under Xcode → Settings → Apple Accounts. Select the Keyline target, choose your team under Signing & Capabilities, then try again.")
        } else if errorLine.contains("Build failed") && log.localizedCaseInsensitiveContains("error:") {
            let reason = log.components(separatedBy: .newlines).first { $0.contains("error:") }?
                .components(separatedBy: "error:").last?.trimmingCharacters(in: .whitespaces) ?? ""
            fail(reason.isEmpty ? errorLine : String(reason.prefix(300)))
        } else if errorLine.contains("Build failed") {
            fail("Open the Xcode project. Select the Keyline target, then Signing & Capabilities. Choose your team and check the bundle ID. Return here and try again.")
        } else {
            fail(errorLine.isEmpty ? "Check the installation log below, fix the reported issue and try again." : errorLine)
        }
    }

    private func fail(_ reason: String) {
        message = reason
        phase = .failed
    }

    func openProject() {
        do {
            let project = try InstallerProject.local()
            try project.prepare(signing)
            if !NSWorkspace.shared.open(project.project) {
                fail("Install Xcode from the Mac App Store, open it once and sign in under Settings → Apple Accounts.")
            }
        } catch { fail(error.localizedDescription) }
    }
}

private struct InstallerView: View {
    @StateObject private var installer = Installer()
    @State private var showSetup = false
    @State private var showLog = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 62, height: 62)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Keyline \(InstallerProject.version)").font(.subheadline).foregroundStyle(.secondary)
                    Text(installer.title).font(.title2.weight(.semibold))
                }
                Spacer()
                if installer.phase == .working {
                    ProgressView().controlSize(.small)
                } else if installer.phase == .installed {
                    Image(systemName: "checkmark.circle.fill").font(.title).foregroundStyle(.green)
                } else if installer.phase == .failed {
                    Image(systemName: "exclamationmark.triangle.fill").font(.title2).foregroundStyle(.orange)
                }
            }
            Text(installer.detail).fixedSize(horizontal: false, vertical: true)
            if !installer.expires.isEmpty && (installer.phase == .installed || installer.phase == .ready) {
                Label("Last installed profile expires \(installer.expires)", systemImage: "calendar")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if installer.phase != .installed {
                DisclosureGroup("First time on this Mac?", isExpanded: $showSetup) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("1. Install [Xcode](https://apps.apple.com/us/app/xcode/id497799835), open it and sign in under Xcode → Settings → Apple Accounts.")
                        Text("2. Connect your iPhone by cable and tap Trust. In Xcode, check Window → Devices and Simulators for pairing instructions.")
                        Text("3. On the iPhone, turn on Settings → Privacy & Security → Developer Mode. Restart and confirm if prompted.")
                        Text("If Xcode asks for a team, open the project below and select your team under Keyline → Signing & Capabilities.")
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(.secondary).padding(.top, 6)
                }
            }
            if !installer.log.isEmpty {
                DisclosureGroup("Installation log", isExpanded: $showLog) {
                    ScrollView {
                        Text(installer.log)
                            .font(.system(.caption, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 132).padding(8)
                    .background(.background, in: RoundedRectangle(cornerRadius: 7))
                }
            }
            Divider()
            HStack {
                if installer.phase == .installed {
                    Text("Signing stays on this Mac.").foregroundStyle(.secondary)
                    Spacer()
                    Button("Done") { NSApp.terminate(nil) }.keyboardShortcut(.defaultAction)
                } else {
                    Button("Open Xcode Project") { installer.openProject() }
                    Spacer()
                    Button(installer.phase == .failed ? "Try Again" : "Install on iPhone") {
                        showLog = false
                        installer.start()
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                }
            }
            .disabled(installer.phase == .working)
        }
        .frame(width: 448, alignment: .leading)
        .padding(26)
        .tint(Color(red: 0.09, green: 0.39, blue: 0.38))
    }
}
