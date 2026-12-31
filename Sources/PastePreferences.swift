import Combine
import SwiftUI

#if os(iOS)
import UIKit

/// The extension can read the App Group with Full Access off. Keep the
/// queue separate from history and publish only deliberately selected text.
@MainActor
final class KeyboardQueueBridge: ObservableObject {
    static let shared = KeyboardQueueBridge()
    private let pending = "clipboard.keyboardQueueNeedsPurge"
    @Published private(set) var enabled = UserDefaults.standard.bool(forKey: "clipboard.keyboardQueue")
    @Published private(set) var sharedCount = 0
    private weak var store: ClipStore?
    private var observers = Set<AnyCancellable>()
    private var current = KeyboardPasteQueue()
    private var writer: Task<Void, Never>?
    private var expiry: Timer?

    func start(store: ClipStore) {
        guard self.store !== store else { return }
        self.store = store
        observers.removeAll()
        store.$queue.combineLatest(store.$clips, store.$retentionDays)
            .sink { [weak self] ids, clips, days in
                self?.update(ids, clips, days)
            }.store(in: &observers)
        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in self?.publish() }
            .store(in: &observers)
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        UserDefaults.standard.set(value, forKey: "clipboard.keyboardQueue")
        restart()
    }

    func restart() {
        guard let store else { return }
        current = KeyboardPasteQueue()
        update(store.queue, store.clips, store.retentionDays, force: true)
    }

    private func update(_ ids: [UUID], _ clips: [HistoryClip], _ days: Int, force: Bool = false) {
        let now = Date()
        let rows = PasteQueuePolicy.textEntries(ids: enabled ? ids : [], clips: clips, days: days,
                                               now: now, limit: KeyboardPasteQueue.capacity)
        let next = KeyboardPasteQueue(rows.map { ($0.id, $0.text, $0.expiration(days: days)) },
                                      previous: current, now: now)
        guard force || current != next || (ids.isEmpty && UserDefaults.standard.bool(forKey: pending)) else { return }
        current = next
        publish()
    }

    private func publish() {
        expiry?.invalidate()
        let now = Date()
        let deadlines = current.entries.map(\.expires).filter { $0 > now }
        if let first = deadlines.min() {
            expiry = Timer(fire: first, interval: 0, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.publish() }
            }
            if let expiry { RunLoop.main.add(expiry, forMode: .common) }
            UserDefaults.standard.set(true, forKey: pending)
        }
        guard UserDefaults.standard.bool(forKey: pending) else { return }

        // Never let an older write land after a removal. Retry interrupted
        // removals on the next activation, including after a process restart.
        let queue = current
        let prior = writer
        prior?.cancel()
        writer = Task { [weak self] in
            await prior?.value
            guard let self, !Task.isCancelled else { return }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try queue.publish(by: Catalog.storeURL())
                }.value
                guard !Task.isCancelled else { return }
                sharedCount = deadlines.count
                if deadlines.isEmpty { UserDefaults.standard.removeObject(forKey: pending) }
            } catch {
                if !Task.isCancelled {
                    store?.errorMessage = "Couldn’t refresh the keyboard queue. Previously shared text may remain available until it expires. Reopen Keyline to retry."
                }
            }
        }
    }
}
#elseif os(macOS)
import AppKit
import CoreGraphics

@MainActor
final class MacPasteSettings: ObservableObject {
    static let shared = MacPasteSettings()
    @Published var direct = UserDefaults.standard.bool(forKey: "clipboard.directPaste") {
        didSet { UserDefaults.standard.set(direct, forKey: "clipboard.directPaste") }
    }
    @Published var shortcut = UserDefaults.standard.bool(forKey: "clipboard.queueShortcut") {
        didSet { UserDefaults.standard.set(shortcut, forKey: "clipboard.queueShortcut") }
    }
    @Published var registered = false
}
#endif

struct PastePreferences: View {
    @ObservedObject var store: ClipStore
    #if os(iOS)
    @ObservedObject private var bridge = KeyboardQueueBridge.shared

    var body: some View {
        Section {
            Toggle("Show queue on Keyline Keyboard", isOn: Binding(get: { bridge.enabled }, set: bridge.setEnabled))
            if bridge.enabled {
                LabeledContent("Available on keyboard", value: "\(bridge.sharedCount) of \(store.queue.count)")
                Button("Restart Keyboard Queue") { bridge.restart() }.disabled(store.queue.isEmpty)
            }
        } header: {
            Text("Paste Queue")
        } footer: {
            Text("Share up to 100 queued text items and links (2,048 bytes each) for 10 minutes as plain text. Tap Paste Next on the keyboard to advance. With Full Access off, progress stays in the keyboard and resets if iOS restarts it. Restarting renews the 10 minutes.")
        }
        .onAppear { bridge.start(store: store) }
    }
    #elseif os(macOS)
    @ObservedObject private var settings = MacPasteSettings.shared
    @State private var allowed = false

    var body: some View {
        Section {
            Toggle("Paste directly from Quick Clips", isOn: $settings.direct)
            if settings.direct && !allowed {
                Button("Allow Direct Paste…") { allowed = CGRequestPostEventAccess() }
                Text("If prompted, allow Keyline in System Settings → Privacy & Security → Accessibility. Until then, use ⌘V after choosing a clip.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Toggle(settings.direct ? "⌃⌥⇧V to paste next" : "⌃⌥⇧V to copy next", isOn: $settings.shortcut)
            if settings.shortcut && !settings.registered {
                Text("Shortcut unavailable. Use ⌥Return in Quick Clips.").foregroundStyle(.secondary)
            }
        } header: {
            Text("Quick Clips")
        } footer: {
            Text("Open Quick Clips with ⌃⌥V. Return chooses a clip, ⇧Return uses plain text, and ⌥Return takes the next queued item. Direct paste sends ⌘V to the original app. If it’s unavailable or the app ignores the command, the item stays copied.")
        }
        .onAppear { allowed = CGPreflightPostEventAccess() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            allowed = CGPreflightPostEventAccess()
        }
    }
    #endif
}
