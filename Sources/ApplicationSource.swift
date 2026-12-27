import Foundation
#if os(macOS)
import AppKit
#elseif os(iOS)
import MapKit
import UIKit
#endif

struct ApplicationShortcut: Codable, Hashable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let url: URL

    init(id: UUID = UUID(), name: String, url: URL) {
        self.id = id
        self.name = name
        self.url = url
    }
}

enum ApplicationSource {
    enum ShortcutError: LocalizedError {
        case emptyName, emptyDestination, unsupportedURL

        var errorDescription: String? {
            switch self {
            case .emptyName: "Enter a name for the launcher."
            case .emptyDestination: "Enter a Shortcut name or an app launch URL."
            case .unsupportedURL: "Enter a complete web link or an app launch URL such as shortcuts://."
            }
        }
    }

    private static let storageKey = "keyline.applicationShortcuts.v1"
    private static let appleMapsID = "app:com.apple.maps"

    static func loadShortcuts() -> [ApplicationShortcut] {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return [] }
        return (try? JSONDecoder().decode([ApplicationShortcut].self, from: data)) ?? []
    }

    static func saveShortcuts(_ shortcuts: [ApplicationShortcut]) throws {
        let validated = try shortcuts.map { shortcut in
            try makeShortcut(name: shortcut.name, destination: shortcut.url.absoluteString, id: shortcut.id)
        }
        UserDefaults.standard.set(try JSONEncoder().encode(validated), forKey: storageKey)
    }

    static func makeShortcut(name: String, destination: String, id: UUID = UUID()) throws -> ApplicationShortcut {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw ShortcutError.emptyName }
        let destination = destination.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !destination.isEmpty else { throw ShortcutError.emptyDestination }
        let looksLikeURL = destination.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:(?=\S|$)"#,
                                             options: .regularExpression) != nil
        let url = looksLikeURL
            ? URL(string: destination, encodingInvalidCharacters: false)
            : shortcutURL(named: destination)
        guard let url, isSupportedShortcutURL(url) else { throw ShortcutError.unsupportedURL }
        return ApplicationShortcut(id: id, name: name, url: url)
    }

    static func shortcutURL(named name: String, input: String? = nil) -> URL? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              !name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        components.queryItems = [URLQueryItem(name: "name", value: name)]
        if let input {
            components.queryItems?.append(URLQueryItem(name: "input", value: "text"))
            components.queryItems?.append(URLQueryItem(name: "text", value: input))
        }
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url
    }

    static func captureURL(title: String, link: URL) -> URL? {
        guard link.user == nil, link.password == nil, link.isFileURL || link.isWebLink else { return nil }
        let name = title.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return nil }
        return shortcutURL(named: "1THT", input: name + "\n" + link.absoluteString)
    }

    @MainActor
    static func items(custom shortcuts: [ApplicationShortcut], platformExtras: Bool = false) async -> [SearchItem] {
        let custom = shortcuts.compactMap { shortcut -> SearchItem? in
            guard isSupportedShortcutURL(shortcut.url) else { return nil }
            return SearchItem(
                id: "app:link:\(shortcut.id.uuidString)", title: shortcut.name,
                detail: shortcut.url.scheme == "shortcuts" ? "Apple Shortcuts" : "Launch link",
                url: shortcut.url, source: .apps, icon: "arrow.up.right.square", keywords: nil
            )
        }
        #if os(macOS)
        if platformExtras {
            let installed = await installedMacApps()
            let known = Set(installed.map(\.id))
            return installed + sharedApps.filter { !known.contains($0.id) } + custom
        }
        #elseif os(iOS)
        if platformExtras { return sharedApps + phoneLinks + custom }
        #endif
        return sharedApps + custom
    }

    // Stable titles and identifiers on both devices. Platform-specific app
    // discovery and optional links are kept out of the shared search.
    static var sharedApps: [SearchItem] {
        [
            SearchItem(id: appleMapsID, title: "Maps", detail: "Apple Maps", url: URL(string: "maps://"),
                       source: .apps, icon: "map", keywords: ["Apple Maps", "directions"]),
            SearchItem(id: "app:com.apple.shortcuts", title: "Shortcuts", detail: "Apple Shortcuts",
                       url: URL(string: "shortcuts://"), source: .apps, icon: "app", keywords: ["automation"]),
            SearchItem(id: "app:compose-email", title: "Compose Email", detail: "Default mail app",
                       url: URL(string: "mailto:"), source: .apps, icon: "envelope", keywords: ["mail", "new message"]),
            SearchItem(id: "app:compose-message", title: "Compose Message", detail: "Messages",
                       url: URL(string: "sms:"), source: .apps, icon: "message", keywords: ["text", "sms"])
        ]
    }

    // Rebuild the URL from the displayed name instead of dispatching
    // arbitrary data from a cached or imported shortcut item.
    static func shortcutRunURL(for item: SearchItem) -> URL? {
        guard item.source == .shortcuts, item.shortcutName == item.title else { return nil }
        return shortcutURL(named: item.title)
    }

    @MainActor
    static func open(_ item: SearchItem) async -> Bool {
        #if os(iOS)
        if item.source == .apps && item.id == appleMapsID {
            return MKMapItem.forCurrentLocation().openInMaps(launchOptions: nil)
        }
        #endif
        let url: URL
        switch item.source {
        case .shortcuts:
            guard let run = shortcutRunURL(for: item) else { return false }
            url = run
        case .apps:
            guard let target = item.url else { return false }
            url = target
        default:
            return false
        }
        return await openURL(url)
    }

    @MainActor
    static func openURL(_ url: URL) async -> Bool {
        #if os(macOS)
        let configuration = NSWorkspace.OpenConfiguration()
        if url.isFileURL && url.pathExtension.caseInsensitiveCompare("app") == .orderedSame {
            return (try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)) != nil
        }
        guard isSupportedShortcutURL(url) else { return false }
        return (try? await NSWorkspace.shared.open(url, configuration: configuration)) != nil
        #elseif os(iOS)
        guard isSupportedShortcutURL(url) else { return false }
        return await UIApplication.shared.open(url)
        #else
        return false
        #endif
    }

    private static func isSupportedShortcutURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        switch scheme {
        case "http", "https": return url.isWebLink
        case "file", "data", "javascript", "keyline": return false
        default: return true
        }
    }

    #if os(macOS)
    @MainActor
    private static func installedMacApps() async -> [SearchItem] {
        let workspace = NSWorkspace.shared
        let knownIDs = ["com.apple.finder", "com.apple.Safari"]
        let known = knownIDs.compactMap { workspace.urlForApplication(withBundleIdentifier: $0) }
        let running = workspace.runningApplications
            .filter { $0.activationPolicy == .regular }
            .compactMap(\.bundleURL)
        let scan = Task.detached(priority: .utility) { scanInstalledBundles(known + running) }
        return await withTaskCancellationHandler {
            await scan.value
        } onCancel: {
            scan.cancel()
        }
    }

    private static func scanInstalledBundles(_ knownURLs: [URL]) -> [SearchItem] {
        let files = FileManager.default
        let home = files.homeDirectory(forUser: NSUserName()) ?? files.homeDirectoryForCurrentUser
        let appDirectories = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            home.appendingPathComponent("Applications", isDirectory: true)
        ]
        var urls = knownURLs
        for directory in appDirectories {
            guard !Task.isCancelled else { return [] }
            guard let contents = files.enumerator(
                at: directory, includingPropertiesForKeys: [.localizedNameKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            var directoryApps: [URL] = []
            while let url = contents.nextObject() as? URL {
                guard !Task.isCancelled else { return [] }
                if contents.level >= 4 { contents.skipDescendants() }
                guard url.pathExtension.lowercased() == "app" else { continue }
                contents.skipDescendants()
                directoryApps.append(url)
            }
            urls.append(contentsOf: directoryApps.sorted { $0.path < $1.path })
        }

        let ownID = Bundle.main.bundleIdentifier?.lowercased()
        var seen = Set<String>()
        return urls.compactMap { url in
            guard !Task.isCancelled, url.pathExtension.lowercased() == "app",
                  let bundle = Bundle(url: url),
                  let bundleID = bundle.bundleIdentifier?.lowercased(), bundleID != ownID,
                  seen.insert(bundleID).inserted else { return nil }
            let fileName = url.deletingPathExtension().lastPathComponent
            let displayName = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            let localizedName = try? url.resourceValues(forKeys: [.localizedNameKey]).localizedName
            let title = displayName ?? localizedName ?? fileName
            let parent = url.deletingLastPathComponent().lastPathComponent
            return SearchItem(
                id: "app:\(bundleID)", title: title, detail: "Installed app · \(parent)", url: url,
                source: .apps, icon: "app", keywords: [fileName] + (macAliases[bundleID] ?? [])
            )
        }
    }

    private static let macAliases = [
        "com.apple.systempreferences": ["Preferences", "System Preferences"],
        "com.apple.ical": ["iCal", "Apple Calendar"],
        "com.apple.ichat": ["iMessage", "Messages"],
        "com.apple.mail": ["Apple Mail"],
        "com.apple.maps": ["Apple Maps"],
        "com.apple.shortcuts": ["Apple Shortcuts"],
        "com.google.chrome": ["Chrome"]
    ]
    #elseif os(iOS)
    private static var phoneLinks: [SearchItem] {
        let links: [(String, String, String, String, [String])] = [
            ("app:google-maps", "Google Maps", "comgooglemaps://", "App link", ["maps", "directions"]),
            ("app:com.google.chrome", "Google Chrome", "googlechromes://www.google.com", "App link", ["browser"])
        ]
        return links.map { id, title, link, detail, keywords in
            SearchItem(
                id: id, title: title, detail: detail, url: URL(string: link),
                source: .apps, icon: "app", keywords: keywords
            )
        }
    }
    #endif
}
