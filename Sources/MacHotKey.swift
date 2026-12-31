#if os(macOS)
import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

extension Notification.Name {
    static let keylineLauncherDidShow = Self("keylineLauncherDidShow")
}

enum MacLauncherShortcut: String, CaseIterable, Identifiable {
    case controlSpace, optionSpace, commandSpace

    var id: Self { self }

    var label: String {
        switch self {
        case .controlSpace: "⌃Space"
        case .optionSpace: "⌥Space"
        case .commandSpace: "⌘Space"
        }
    }

    fileprivate var modifiers: UInt32 {
        switch self {
        case .controlSpace: UInt32(controlKey)
        case .optionSpace: UInt32(optionKey)
        case .commandSpace: UInt32(cmdKey)
        }
    }
}

private let keylineHotKeySignature: OSType = 0x4B4C_494E // KLIN

@MainActor
final class MacLauncherDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var preferredShortcut: MacLauncherShortcut =
        UserDefaults.standard.string(forKey: "launcherShortcut")
            .flatMap(MacLauncherShortcut.init(rawValue:)) ?? .controlSpace
    @Published private(set) var activeShortcut: MacLauncherShortcut?
    @Published private(set) var hotKeyError: String?

    var hotKeyLabel: String? { activeShortcut?.label }

    private weak var launcherWindow: NSWindow?
    fileprivate var reopenWindow: (() -> Void)?
    private var hotKey: EventHotKeyRef?
    private var eventHandler: EventHandlerRef?
    private var hotKeyIsDown = false
    private var clipHotKey: EventHotKeyRef?
    private var nextHotKey: EventHotKeyRef?
    private var nextIsDown = false
    private var nextObserver: AnyCancellable?
    private let quickClips = QuickClipsPanel()
    @Published private(set) var quickClipShortcutAvailable = false
    func showClips(target: NSRunningApplication? = NSWorkspace.shared.frontmostApplication) {
        quickClips.toggle(target: target) { [weak self] in
            self?.show()
            ClipboardAccess.shared.open(.history)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        registerShortcut()
        if eventHandler != nil {
            let id = EventHotKeyID(signature: keylineHotKeySignature, id: UInt32.max)
            quickClipShortcutAvailable = RegisterEventHotKey(UInt32(kVK_ANSI_V), UInt32(controlKey | optionKey),
                id, GetApplicationEventTarget(), 0, &clipHotKey) == noErr
        }
        nextObserver = MacPasteSettings.shared.$shortcut.sink { [weak self] enabled in
            self?.setNextShortcut(enabled)
        }
        startUpdates()
    }

    private func setNextShortcut(_ enabled: Bool) {
        if let nextHotKey { UnregisterEventHotKey(nextHotKey) }
        nextHotKey = nil
        nextIsDown = false
        let id = EventHotKeyID(signature: keylineHotKeySignature, id: UInt32.max - 1)
        MacPasteSettings.shared.registered = enabled && eventHandler != nil &&
            RegisterEventHotKey(UInt32(kVK_ANSI_V), UInt32(controlKey | optionKey | shiftKey),
                                id, GetApplicationEventTarget(), 0, &nextHotKey) == noErr
    }

    // Launch Services gives the updater its own process. The launcher keeps
    // its sandbox. No credential, path or download URL crosses this boundary.
    let usesTestFlight = Bundle.main.object(forInfoDictionaryKey: "KeylineTestFlight") as? Bool == true
    var canUpdate: Bool {
        !usesTestFlight && Bundle.main.object(forInfoDictionaryKey: "KeylineLocalUpdates") as? Bool == true &&
            Bundle.main.bundleURL.path == "/Applications/Keyline.app"
    }
    @Published private(set) var automaticUpdates = UserDefaults.standard.object(forKey: "automaticUpdates") as? Bool ?? true
    @Published private var request: String?
    @Published private var lastUpdateStatus = UserDefaults.standard.string(forKey: "macUpdateStatus")
        ?? "Keyline checks daily and restarts when the launcher is hidden."
    var checkingUpdate: Bool { request != nil }
    var updateStatus: String { checkingUpdate ? "Checking GitHub…" : lastUpdateStatus }
    private var mode = ""
    @Published private var updateSchedule = MacUpdateSchedule()
    var nextAutomaticCheck: Date? { updateSchedule.upcoming() }
    private var hiddenSince: ContinuousClock.Instant?
    private var timer: Timer?
    private let channel = Notification.Name("org.pinney.keyline.update.reply")

    func setAutomaticUpdates(_ enabled: Bool) {
        automaticUpdates = enabled
        hiddenSince = nil
        UserDefaults.standard.set(enabled, forKey: "automaticUpdates")
        if enabled { updateSchedule.schedule(after: 0) }
    }

    private func startUpdates() {
        guard canUpdate else { return }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(updateReply(_:)),
            name: channel, object: nil, suspensionBehavior: .deliverImmediately)
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--keyline-ready"), args.indices.contains(i+1),
           let id = UUID(uuidString: args[i+1]) {
            if args.contains("--keyline-background") {
                hide()
                DispatchQueue.main.async { [weak self] in self?.hide() }
            }
            lastUpdateStatus = "Installed Keyline " + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
            UserDefaults.standard.set(lastUpdateStatus, forKey: "macUpdateStatus")
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name("org.pinney.keyline.ready"), object: id.uuidString,
                userInfo: nil, deliverImmediately: true)
        }
        if automaticUpdates && args.contains("--keyline-installed") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                // The user can disable updates or start a manual check during launch.
                guard let self, self.automaticUpdates, self.mode.isEmpty else { return }
                self.checkForUpdate("setup")
            }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkWhenIdle() }
        }
    }

    private var inactive: Bool {
        !NSApp.isActive && NSApp.modalWindow == nil &&
            (NSApp.isHidden || !(launcherWindow?.isVisible ?? false)) &&
            !NSApp.windows.contains(where: { $0.attachedSheet != nil })
    }

    private func checkWhenIdle() {
        guard automaticUpdates, inactive else { hiddenSince = nil; return }
        guard let since = hiddenSince else { hiddenSince = .now; return }
        if ContinuousClock.now - since >= .seconds(30), nextAutomaticCheck == nil {
            checkForUpdate("auto")
        }
    }

    func checkForUpdate(_ kind: String = "manual") {
        guard !usesTestFlight, !checkingUpdate else { return }
        guard canUpdate else {
            NSWorkspace.shared.open(URL(string: "https://github.com/dpinney/keyline/releases/latest")!)
            return
        }
        let id = UUID().uuidString
        request = id
        mode = kind
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Keyline Updater.app")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        let url = URL(string: "keyline-update://\(kind)/\(id)")!
        NSWorkspace.shared.open([url], withApplicationAt: helper, configuration: config) { [weak self] _, error in
            if error != nil {
                DispatchQueue.main.async { self?.finishCheck(id, "The updater couldn’t open. Try the Mac installer again.", success: false) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak self] in
            self?.finishCheck(id, "The update check timed out. Try again.", success: false)
        }
    }

    @objc private func updateReply(_ note: Notification) {
        guard let id = request, let message = note.object as? String, message.hasPrefix(id + "/") else { return }
        switch message.dropFirst(id.count + 1) {
        case "confirm":
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name("org.pinney.keyline.update.approved." + id), object: mode,
                userInfo: nil, deliverImmediately: true)
        case "quit":
            if mode == "manual" || mode == "setup" || (mode == "auto" && automaticUpdates && inactive && hiddenSince != nil) {
                NSApp.terminate(nil)
            } else {
                finishCheck(id, "Update deferred until the launcher is hidden.", retryAfter: MacUpdateSchedule.publishing)
            }
        case "ok":
            finishCheck(id, "Up to date. Checked " + Date.now.formatted(date: .abbreviated, time: .shortened) + ".", success: true)
        case "locked":
            finishCheck(id, "The login Keychain was unavailable. Unlock it before the next check.",
                        retryAfter: MacUpdateSchedule.interrupted)
        case "cancelled":
            // Dismissing account settings changes neither access nor the check schedule.
            request = nil
        case "forgotten":
            finishCheck(id, "No old update token remains on this Mac.", success: false)
        case "later":
            finishCheck(id, "Update postponed. Check again when you’re ready.", success: true)
        case "blocked":
            finishCheck(id, "An update failed to start. Check manually to retry.", success: true)
        case "pending":
            finishCheck(id, automaticUpdates
                ? "GitHub is finishing the release. Keyline will check again shortly."
                : "GitHub is finishing the release. Check again in a few minutes.", retryAfter: MacUpdateSchedule.publishing)
        case "interrupted", "response":
            finishCheck(id, "GitHub download interrupted. Check your connection or try the Mac installer.",
                        retryAfter: MacUpdateSchedule.interrupted)
        case "release", "build", "archive":
            finishCheck(id, "Couldn’t verify the release or its download. The installed app is unchanged.", success: false)
        case "rateLimit":
            finishCheck(id, "GitHub’s request limit was reached. Try again later.", success: false)
        case "storage":
            finishCheck(id, "Couldn’t save the verified update. Check free space and write access to Applications.", success: false)
        case "signing":
            finishCheck(id, "Couldn’t verify or sign Keyline. Unlock your login Keychain and check manually for details.", success: false)
        case "permissions":
            finishCheck(id, "Check write access to Applications and Privacy & Security → App Management.", success: false)
        case "backup":
            finishCheck(id, "Couldn’t save the backup. Check free disk space and try again.", success: false)
        case "restart":
            finishCheck(id, "Close other copies of Keyline, then check for updates again.", success: false)
        default:
            finishCheck(id, "Couldn’t update. Check manually for details.", success: false)
        }
    }

    private func finishCheck(_ id: String, _ message: String, success: Bool) {
        finishCheck(id, message, retryAfter: success ? MacUpdateSchedule.daily : MacUpdateSchedule.failed)
    }

    private func finishCheck(_ id: String, _ message: String, retryAfter: TimeInterval) {
        guard request == id else { return }
        request = nil
        lastUpdateStatus = message
        UserDefaults.standard.set(message, forKey: "macUpdateStatus")
        updateSchedule.schedule(after: retryAfter)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let clipHotKey { UnregisterEventHotKey(clipHotKey) }
        if let nextHotKey { UnregisterEventHotKey(nextHotKey) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard launcherWindow != nil || reopenWindow != nil else { return true }
        show()
        return false
    }

    func useShortcut(_ shortcut: MacLauncherShortcut) {
        preferredShortcut = shortcut
        UserDefaults.standard.set(shortcut.rawValue, forKey: "launcherShortcut")
        registerShortcut()
    }

    func show() {
        hiddenSince = nil
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        NSApp.activate()
        guard let launcherWindow else {
            reopenWindow?()
            return
        }
        let wasKey = launcherWindow.isKeyWindow
        if launcherWindow.isMiniaturized { launcherWindow.deminiaturize(nil) }
        launcherWindow.makeKeyAndOrderFront(nil)
        if wasKey { postWindowDidShow() }
    }

    func hide() {
        launcherWindow?.orderOut(nil)
        if NSApp.isActive { NSApp.hide(nil) }
    }

    fileprivate func attach(_ window: NSWindow) {
        guard launcherWindow !== window else { return }
        if let launcherWindow { stopObserving(launcherWindow) }
        launcherWindow = window
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidBecomeKey(_:)),
            name: NSWindow.didBecomeKeyNotification, object: window
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowWillClose(_:)),
            name: NSWindow.willCloseNotification, object: window
        )
    }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        hiddenSince = nil
        postWindowDidShow()
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, launcherWindow === window else { return }
        stopObserving(window)
        launcherWindow = nil
    }

    private func stopObserving(_ window: NSWindow) {
        NotificationCenter.default.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: window)
        NotificationCenter.default.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
    }

    private func postWindowDidShow() {
        NotificationCenter.default.post(name: .keylineLauncherDidShow, object: self)
    }

    private func registerShortcut() {
        guard eventHandler != nil || installEventHandler() else {
            hotKeyError = "Keyline could not register a global shortcut. You can open it from the Dock."
            return
        }
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        hotKeyIsDown = false
        activeShortcut = nil
        hotKeyError = nil

        let fallbackShortcuts: [MacLauncherShortcut] = [.controlSpace, .optionSpace]
        let choices = [preferredShortcut] + fallbackShortcuts.filter { $0 != preferredShortcut }
        let reservedModifiers = reservedSpaceModifiers()
        for candidate in choices where !reservedModifiers.contains(candidate.modifiers) {
            let id = EventHotKeyID(signature: keylineHotKeySignature, id: candidate.modifiers)
            let result = RegisterEventHotKey(
                UInt32(kVK_Space), candidate.modifiers, id, GetApplicationEventTarget(), 0, &hotKey
            )
            guard result == noErr else { continue }
            activeShortcut = candidate
            if candidate != preferredShortcut {
                hotKeyError = "\(preferredShortcut.label) is unavailable. Using \(candidate.label)."
            }
            return
        }
        hotKeyError = "The launcher shortcuts are unavailable. You can open Keyline from the Dock."
    }

    private func reservedSpaceModifiers() -> Set<UInt32> {
        var result: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&result) == noErr,
              let shortcuts = result?.takeRetainedValue() as? [[String: Any]] else { return [] }
        let modifierMask = UInt32(cmdKey | shiftKey | optionKey | controlKey)
        return Set(shortcuts.compactMap { shortcut in
            guard shortcut[kHISymbolicHotKeyEnabled] as? Bool == true,
                  shortcut[kHISymbolicHotKeyCode] as? Int == kVK_Space,
                  let modifiers = shortcut[kHISymbolicHotKeyModifiers] as? Int else { return nil }
            return UInt32(truncatingIfNeeded: modifiers) & modifierMask
        })
    }

    private func installEventHandler() -> Bool {
        let events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let handler: EventHandlerUPP = { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let result = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &id
            )
            guard result == noErr, id.signature == keylineHotKeySignature else {
                return OSStatus(eventNotHandledErr)
            }
            let kind = GetEventKind(event)
            let modifiers = id.id
            let launcher = Unmanaged<MacLauncherDelegate>.fromOpaque(context).takeUnretainedValue()
            let destination = modifiers >= .max - 1 && kind == UInt32(kEventHotKeyPressed)
                ? NSWorkspace.shared.frontmostApplication : nil
            DispatchQueue.main.async { [weak launcher] in
                launcher?.handleHotKey(kind: kind, modifiers: modifiers, destination: destination)
            }
            return noErr
        }
        return InstallEventHandler(
            GetApplicationEventTarget(), handler, events.count, events, context, &eventHandler
        ) == noErr
    }

    private func handleHotKey(kind: UInt32, modifiers: UInt32, destination: NSRunningApplication?) {
        if modifiers == .max - 1 {
            guard nextHotKey != nil else { return }
            if kind == UInt32(kEventHotKeyReleased) { nextIsDown = false; return }
            guard !nextIsDown else { return }
            nextIsDown = true
            quickClips.takeNext(target: destination)
            return
        }
        if modifiers == .max {
            if kind == UInt32(kEventHotKeyPressed) { showClips(target: destination) }
            return
        }
        guard activeShortcut?.modifiers == modifiers else { return }
        if kind == UInt32(kEventHotKeyReleased) {
            hotKeyIsDown = false
            return
        }
        guard !hotKeyIsDown else { return }
        hotKeyIsDown = true
        if NSApp.isActive && launcherWindow?.isKeyWindow == true {
            hide()
        } else {
            show()
        }
    }
}

struct MacLauncherWindow: NSViewRepresentable {
    let launcher: MacLauncherDelegate
    let id: String
    @Environment(\.openWindow) private var openWindow

    func makeNSView(context: Context) -> WindowProbe { WindowProbe() }

    func updateNSView(_ view: WindowProbe, context: Context) {
        let showWindow = openWindow
        let windowID = id
        launcher.reopenWindow = { showWindow(id: windowID) }
        view.launcher = launcher
        view.attachWindow()
    }

    final class WindowProbe: NSView {
        weak var launcher: MacLauncherDelegate?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attachWindow()
        }

        func attachWindow() {
            if let window { launcher?.attach(window) }
        }
    }
}
#endif
