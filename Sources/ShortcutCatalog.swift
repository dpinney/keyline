import Foundation

/// Apple supplies names, not accepted input types. An indexed shortcut
/// remains a normal launcher until its owner declares an input for Tab.
enum ShortcutInput: String, CaseIterable, Sendable {
    case off, text, web, file

    var label: String {
        switch self {
        case .off: "Launch only"
        case .text: "Text (choose what to send)"
        case .web: "Web link only"
        case .file: "File URL only"
        }
    }

    func accepts(_ input: ActionInput, format: ActionInput.Format) -> Bool {
        switch self {
        case .off: false
        case .text: true
        case .web: format == .reference && input.link?.isWebLink == true
        case .file: format == .reference && input.isFile
        }
    }
}

/// The list lives only in memory. Persist preferences separately so neither
/// a pasted name nor an old library can become an executable result on launch.
struct ShortcutCatalog: Sendable {
    struct Entry: Identifiable, Equatable, Sendable {
        let id: UUID
        let name: String
    }

    private struct Preferences: Codable {
        var inputs: [String: String]?
        var automatic: Bool?
    }

    enum Failure: LocalizedError {
        case unavailable

        var errorDescription: String? {
            "Couldn’t read the Shortcuts library. Open Shortcuts, then refresh."
        }
    }

    private static let storageKey = "keyline.shortcutCatalog.v1"
    private var preferences = Preferences(automatic: true)
    private(set) var library: [Entry] = []
    private(set) var refreshedAt: Date?
    var automatic: Bool { preferences.automatic ?? false }

    static func liveSettings(from defaults: UserDefaults = .standard) -> Self {
        var result = Self()
        if let data = defaults.data(forKey: storageKey + ".settings") ?? defaults.data(forKey: storageKey),
           let preferences = try? JSONDecoder().decode(Preferences.self, from: data) {
            result.preferences = preferences
        }
        return result
    }

    func saveSettings(to defaults: UserDefaults = .standard) throws {
        defaults.set(try JSONEncoder().encode(preferences), forKey: Self.storageKey + ".settings")
    }

    mutating func setInput(_ policy: ShortcutInput, for name: String) throws {
        guard library.contains(where: { $0.name == name }) else { throw Failure.unavailable }
        if preferences.inputs == nil { preferences.inputs = [:] }
        preferences.inputs?[name] = policy.rawValue
    }

    func input(for name: String) -> ShortcutInput {
        if let raw = preferences.inputs?[name] { return ShortcutInput(rawValue: raw) ?? .off }
        return name.lowercased() == "1tht" ? .text : .off
    }

    var items: [SearchItem] {
        var names = Set<String>()
        return library.compactMap { entry -> SearchItem? in
            guard names.insert(entry.name).inserted,
                  let url = ApplicationSource.shortcutURL(named: entry.name) else { return nil }
            return SearchItem(id: "shortcut:\(entry.id.uuidString)", title: entry.name,
                              detail: "Run Apple Shortcut", url: url, source: .shortcuts, icon: "square.stack.3d.up")
        }.sorted(by: SearchItem.folderOrder)
    }

    static func editorURL(for name: String) -> URL? {
        guard let run = ApplicationSource.shortcutURL(named: name),
              var parts = URLComponents(url: run, resolvingAgainstBaseURL: false) else { return nil }
        parts.host = "open-shortcut"
        return parts.url
    }

    mutating func setAutomatic(_ enabled: Bool) {
        preferences.automatic = enabled
        if !enabled { clearLibrary() }
    }

    mutating func clearLibrary() {
        library = []
        refreshedAt = nil
    }

    mutating func replaceLibrary(with entries: [Entry]) {
        guard automatic else { return }
        library = entries
        refreshedAt = Date()
    }

    // Each line of shortcuts list --show-identifiers ends with " (UUID)".
    static func parseList(_ text: String) throws -> [Entry] {
        var seen = Set<UUID>()
        return try text.split(whereSeparator: \.isNewline).compactMap { raw in
            guard let separator = raw.range(of: " (", options: .backwards), raw.last == ")",
                  let id = UUID(uuidString: String(raw[separator.upperBound...].dropLast())) else {
                throw Failure.unavailable
            }
            guard seen.insert(id).inserted else { return nil }
            let title = String(raw[..<separator.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, title.utf8.count <= 1024,
                  ApplicationSource.shortcutURL(named: title) != nil else { throw Failure.unavailable }
            return Entry(id: id, name: title)
        }
    }

    #if os(macOS)
    static func readLibrary() async throws -> [Entry] {
        try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            process.arguments = ["list", "--show-identifiers"]
            let output = Pipe()
            process.standardOutput = output
            process.standardInput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            let timeout = DispatchWorkItem {
                if process.isRunning { process.terminate() }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 12, execute: timeout)
            defer {
                timeout.cancel()
                try? output.fileHandleForReading.close()
                if process.isRunning { process.terminate() }
            }
            // Drain stdout before waiting so a long library cannot fill the pipe.
            let data = try output.fileHandleForReading.readToEnd() ?? Data()
            process.waitUntilExit()
            guard process.terminationReason == .exit, process.terminationStatus == 0,
                  let text = String(data: data, encoding: .utf8) else { throw Failure.unavailable }
            return try parseList(text)
        }.value
    }
    #endif
}
