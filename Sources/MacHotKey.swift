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

    func applicationDidFinishLaunching(_ notification: Notification) {
        registerShortcut()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let hotKey { UnregisterEventHotKey(hotKey) }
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
            DispatchQueue.main.async { [weak launcher] in
                launcher?.handleHotKey(kind: kind, modifiers: modifiers)
            }
            return noErr
        }
        return InstallEventHandler(
            GetApplicationEventTarget(), handler, events.count, events, context, &eventHandler
        ) == noErr
    }

    private func handleHotKey(kind: UInt32, modifiers: UInt32) {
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
