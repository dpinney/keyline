import SwiftUI
import AppIntents

/// A pending request survives cold launches, including the first scene connection.
@MainActor
final class ClipboardAccess: ObservableObject {
    static let shared = ClipboardAccess()
    @Published var route: ClipboardRoute?

    func open(_ route: ClipboardRoute) {
        self.route = route
    }

    func activate() {
        let store = ClipStore.shared
        store.start()
        store.refresh()
        #if os(iOS)
        importShares(store)
        #endif
        ClipSync.shared.start()
    }

    #if os(iOS)
    func handle(_ item: UIApplicationShortcutItem) -> Bool {
        guard let route = ClipboardRoute(rawValue: String(item.type.split(separator: ".").last ?? "")),
              item.type == "org.pinney.keyline." + route.rawValue else { return false }
        open(route)
        return true
    }

    private func importShares(_ store: ClipStore) {
        guard let folder = try? IncomingClip.directory(),
              let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
        else { return }
        let items = files.filter { $0.pathExtension == "clip" }.prefix(32).compactMap { url -> (URL, IncomingClip)? in
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 12_000_000,
                  let data = try? Data(contentsOf: url),
                  let clip = try? PropertyListDecoder().decode(IncomingClip.self, from: data), clip.valid else { return nil }
            return (url, clip)
        }
        for (url, entry) in items.sorted(by: { $0.1.created < $1.1.created }) {
            let clip = HistoryClip(text: entry.text, kind: entry.image == nil ? .classify(entry.text) : .image,
                                   imageData: entry.image, created: entry.created, source: "Share Sheet")
            if clip.expiration(days: store.retentionDays) <= Date() || store.add(clip) {
                try? FileManager.default.removeItem(at: url)
            } else { break }
        }
    }
    #endif
}

#if os(iOS)
import UIKit

final class KeylineApplicationDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: nil, sessionRole: session.role)
        config.delegateClass = KeylineSceneDelegate.self
        return config
    }
}

final class KeylineSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        if let item = options.shortcutItem { _ = ClipboardAccess.shared.handle(item) }
    }

    func windowScene(_ scene: UIWindowScene, performActionFor item: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(ClipboardAccess.shared.handle(item))
    }
}
#endif

struct OpenKeylineHistory: AppIntent {
    static var title: LocalizedStringResource = "Open Clipboard History"
    static var openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult {
        ClipboardAccess.shared.open(.history)
        return .result()
    }
}

struct SaveKeylineText: AppIntent {
    static var title: LocalizedStringResource = "Save Text to Keyline"
    static var description = IntentDescription("Add text or a link to this device’s clipboard history.")
    @Parameter(title: "Text") var text: String
    static var parameterSummary: some ParameterSummary { Summary("Save \(\.$text) to Keyline") }
    @MainActor func perform() async throws -> some IntentResult {
        let store = ClipStore.shared
        guard store.addText(text) else { throw SaveFailure() }
        return .result()
    }
    private struct SaveFailure: LocalizedError {
        var errorDescription: String? { "Keyline couldn’t save this item. Check storage and use up to 1 MB of text." }
    }
}
