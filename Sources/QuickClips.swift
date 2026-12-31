#if os(macOS)
import SwiftUI
import AppKit

/// A nonactivating panel leaves the source app in front. No accessibility
/// privileges, synthetic input, or access to the destination document.
@MainActor
final class QuickClipsPanel: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private final class PickerPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    func toggle(showHistory: @escaping () -> Void) {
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
        window.contentView = NSHostingView(rootView: QuickClips(hide: { [weak self] in self?.hide() },
                                                                showHistory: showHistory))
        panel = window
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main {
            let area = screen.visibleFrame
            window.setFrameOrigin(NSPoint(x: area.midX - window.frame.width / 2, y: area.midY - window.frame.height / 2))
        }
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        window.makeKeyAndOrderFront(nil)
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

    private func take(_ clip: HistoryClip, plain: Bool = false) {
        if store.copy(clip, plain: plain) { hide() }
    }

    var body: some View {
        let rows = store.results(query)
        let current = rows.first(where: { $0.id == selected }) ?? rows.first
        VStack(spacing: 10) {
            HStack {
                Image(systemName: "clipboard").foregroundStyle(.teal)
                TextField("Search clipboard history", text: $query)
                    .textFieldStyle(.plain).focused($focused)
                    .onSubmit { if let current { take(current) } }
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
                                Button { take(row) } label: {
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
                Text("↑↓ Select    ↩ Copy and return    ⎋ Close").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let current, !current.text.isEmpty {
                    Button("Copy Plain") { take(current, plain: true) }.keyboardShortcut(.return, modifiers: [.shift])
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
