import Foundation
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

enum ApplicationSource {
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
    static func items(platformExtras: Bool = false) async -> [SearchItem] {
        #if os(macOS)
        if platformExtras { return await installedMacApps() }
        #endif
        return []
    }

    // Rebuild the URL from the displayed name instead of dispatching
    // arbitrary data from a cached or imported shortcut item.
    static func shortcutRunURL(for item: SearchItem) -> URL? {
        guard item.source == .shortcuts, item.shortcutName == item.title else { return nil }
        return shortcutURL(named: item.title)
    }

    @MainActor
    static func open(_ item: SearchItem) async -> Bool {
        let url: URL
        switch item.source {
        case .shortcuts:
            guard let run = shortcutRunURL(for: item) else { return false }
            url = run
        case .apps:
            guard let target = item.url, target.isFileURL,
                  target.pathExtension.caseInsensitiveCompare("app") == .orderedSame else { return false }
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
    #endif
}
