#if os(macOS)
import SwiftUI
import AppKit
import Carbon.HIToolbox

/// The nonactivating picker leaves the destination app in front. Only the
/// optional direct-paste action sends a shortcut. We never read host text.
@MainActor
final class QuickClipsPanel: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var feedback: NSPanel?
    private final class PickerPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    func toggle(target: NSRunningApplication?, showHistory: @escaping () -> Void) {
        if let panel, panel.isVisible { hide(); return }
        ClipStore.shared.refresh()
        let window = PickerPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 395),
                                 styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
                                 backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.level = .floating
        window.hidesOnDeactivate = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentView = NSHostingView(rootView: QuickClips(
            hide: { [weak self] in self?.hide() }, showHistory: showHistory,
            take: { [weak self, weak window] clip, plain in
                guard let self, let window, self.panel === window else { return }
                self.choose(clip, plain: plain, target: target)
            }))
        panel = window
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let area = screen.visibleFrame
            window.setFrameOrigin(NSPoint(x: area.midX - window.frame.width / 2, y: area.midY - window.frame.height / 2))
        }
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        window.makeKeyAndOrderFront(nil)
    }

    func takeNext(target: NSRunningApplication?) {
        choose(nil, plain: false, target: target)
    }

    private func choose(_ clip: HistoryClip?, plain: Bool, target: NSRunningApplication?) {
        let store = ClipStore.shared
        let copied = clip.map { store.copy($0, plain: plain) } ?? store.copyNext(plain: plain)
        guard copied else {
            notify(clip == nil && store.queue.isEmpty ? "Queue is empty" : "Couldn’t copy item. Check History.")
            return
        }
        let policy = DirectPastePolicy(destination: target?.processIdentifier, owner: getpid(),
                                       changeCount: NSPasteboard.general.changeCount)
        hide()
        guard MacPasteSettings.shared.direct else {
            if clip == nil { notify("Copied · \(store.queue.count) remaining") }
            return
        }

        // Let AppKit release the picker's key focus before checking the
        // original process again. Never reactivate it or post globally.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let permitted = CGPreflightPostEventAccess()
            let excluded = ClipboardRules.excluded(name: target?.localizedName,
                bundle: target?.bundleIdentifier, exclusions: store.excludedApps)
            guard let target, self.panel == nil, MacPasteSettings.shared.direct,
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false),
                  let app = NSWorkspace.shared.frontmostApplication, app == target,
                  policy.permits(frontmost: app.processIdentifier, stillRunning: !target.isTerminated,
                                 permitted: permitted, secure: IsSecureEventInputEnabled(), excluded: excluded,
                                 currentChangeCount: NSPasteboard.general.changeCount)
            else {
                self.notify(NSPasteboard.general.changeCount == policy.changeCount
                    ? "Copied · Press ⌘V to paste" : "Clipboard changed · Paste canceled")
                return
            }
            down.flags = .maskCommand
            up.flags = .maskCommand
            down.postToPid(target.processIdentifier)
            up.postToPid(target.processIdentifier)
        }
    }

    /// Keep feedback out of the key-window chain and never display clip text.
    private func notify(_ message: String) {
        feedback?.orderOut(nil)
        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.alignment = .center
        label.sizeToFit()
        let frame = NSRect(x: 0, y: 0, width: label.frame.width + 40, height: 46)
        let notice = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        label.frame.origin = CGPoint(x: 20, y: (frame.height - label.frame.height) / 2)
        notice.contentView?.addSubview(label)
        notice.level = .statusBar
        notice.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
        notice.ignoresMouseEvents = true
        notice.hidesOnDeactivate = false
        notice.isReleasedWhenClosed = false
        if let area = (NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main)?.visibleFrame {
            notice.setFrameOrigin(NSPoint(x: area.midX - frame.width / 2, y: area.minY + 60))
        }
        feedback = notice
        notice.orderFrontRegardless()
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self, weak notice] in
            guard let self, let notice, self.feedback === notice else { return }
            notice.orderOut(nil)
            self.feedback = nil
        }
    }

    func windowDidResignKey(_ notification: Notification) { hide() }
    private func hide() {
        let old = panel
        panel = nil
        old?.delegate = nil
        old?.orderOut(nil)
    }
}

private struct QuickClips: View {
    @ObservedObject private var store = ClipStore.shared
    @State private var query = ""
    @State private var selected: UUID?
    @FocusState private var focused: Bool
    let hide: () -> Void
    let showHistory: () -> Void

    let take: (HistoryClip?, Bool) -> Void
    @ObservedObject private var settings = MacPasteSettings.shared

    var body: some View {
        let verb = settings.direct ? "Paste" : "Copy"
        let rows = store.results(query)
        let current = rows.first(where: { $0.id == selected }) ?? rows.first
        VStack(spacing: 10) {
            HStack {
                Image(systemName: "clipboard").foregroundStyle(.teal)
                TextField("Search clipboard history", text: $query)
                    .textFieldStyle(.plain).focused($focused)
                    .onSubmit {
                        let flags = NSApp.currentEvent?.modifierFlags ?? []
                        if flags.contains(.option) { take(nil, flags.contains(.shift)) }
                        else if let current { take(current, flags.contains(.shift)) }
                    }
                    .onChange(of: query) { _, _ in selected = nil }
                Button("History") { hide(); showHistory() }.font(.body)
            }.font(.title3)
            Divider()
            if rows.isEmpty {
                ContentUnavailableView(query.isEmpty ? "Clipboard is empty" : "No matches",
                                       systemImage: "clipboard", description: Text("Open History to add an item or enable capture."))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(rows) { row in
                                Button { take(row, false) } label: {
                                    HStack {
                                        Image(systemName: row.protected ? "pin.fill" : row.kind == .image ? "photo" : row.kind == .link ? "link" : "doc.text")
                                            .frame(width: 22).foregroundStyle(.teal)
                                        Text(row.title).lineLimit(1)
                                        Spacer()
                                        Text(row.board ?? row.source ?? "").lineLimit(1)
                                            .foregroundStyle(.secondary).font(.caption)
                                    }
                                    .padding(9)
                                    .background(current?.id == row.id ? Color.teal.opacity(0.2) : .clear,
                                                in: RoundedRectangle(cornerRadius: 7))
                                    .contentShape(Rectangle())
                                }.buttonStyle(.plain).id(row.id)
                            }
                        }
                    }
                    .onChange(of: current?.id) { _, id in if let id { proxy.scrollTo(id) } }
                }
            }
            Divider()
            HStack {
                Text("↑↓ Select    ↩ \(verb)    ⎋ Close").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let current, !current.text.isEmpty {
                    Button("\(verb) Plain") { take(current, true) }
                        .keyboardShortcut(.return, modifiers: [.shift])
                        .help("\(verb) without formatting (⇧Return)")
                }
                if !store.queue.isEmpty {
                    Button("\(verb) Next (\(store.queue.count))") { take(nil, false) }
                        .keyboardShortcut(.return, modifiers: [.option])
                        .help("\(verb) next queued item (⌥Return)")
                }
            }
        }
        .padding(18)
        .frame(width: 560, height: 395)
        .background(.regularMaterial)
        .onAppear { focused = true }
        .onExitCommand(perform: hide)
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            guard !rows.isEmpty else { return .ignored }
            let index = rows.firstIndex { $0.id == current?.id } ?? 0
            selected = rows[(index + (press.key == .downArrow ? 1 : rows.count - 1)) % rows.count].id
            return .handled
        }
    }
}
#endif
