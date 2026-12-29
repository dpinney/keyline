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

/// Local names, identifiers and declared input types only. Search and
/// preview never invoke a shortcut.
struct ShortcutCatalog: Codable, Equatable, Sendable {
    struct Entry: Codable, Identifiable, Equatable, Sendable {
        let id: UUID
        let name: String
        // Optional so earlier peers and local catalogs remain readable.
        var tabInput: String? = nil
    }

    enum Failure: LocalizedError {
        case invalid, unavailable

        var errorDescription: String? {
            switch self {
            case .invalid: "Use one shortcut name per line, up to 1,024 bytes per name."
            case .unavailable: "Couldn’t read the Shortcuts library. Open Shortcuts, then refresh."
            }
        }
    }

    private static let storageKey = "keyline.shortcutCatalog.v1"
    private(set) var saved: [Entry] = []
    private var inputs: [String: String]?

    mutating func setInput(_ policy: ShortcutInput, for name: String) throws {
        let name = try Self.checkedName(name)
        if inputs == nil { inputs = [:] }
        inputs?[name] = policy.rawValue
    }

    func input(for name: String, fromMac: ShortcutInput? = nil) -> ShortcutInput {
        if let raw = inputs?[name] { return ShortcutInput(rawValue: raw) ?? .off }
        // 1THT accepts title and link when found in the local library.
        return fromMac ?? (name.lowercased() == "1tht" ? .text : .off)
    }

    var sharedEntries: [Entry] {
        entries.map { entry in
            Entry(id: entry.id, name: entry.name, tabInput: inputs?[entry.name])
        }
    }

    #if os(macOS)
    private(set) var library: [Entry] = []
    private(set) var automatic = true
    private(set) var refreshedAt: Date?
    #endif

    // A pre-0.12 catalog can contain pasted names and yesterday's Mac
    // library. Restore only configuration, never a list of launch targets.
    static func liveSettings(from defaults: UserDefaults = .standard) -> Self {
        struct Preferences: Decodable {
            let inputs: [String: String]?
            let automatic: Bool?
        }
        var result = Self()
        if let data = defaults.data(forKey: storageKey + ".settings") ?? defaults.data(forKey: storageKey),
           let preferences = try? JSONDecoder().decode(Preferences.self, from: data) {
            result.inputs = preferences.inputs
            #if os(macOS)
            result.automatic = preferences.automatic ?? false
            #endif
        }
        return result
    }

    func saveSettings(to defaults: UserDefaults = .standard) throws {
        var preferences = Self()
        preferences.inputs = inputs
        #if os(macOS)
        preferences.automatic = automatic
        #endif
        defaults.set(try JSONEncoder().encode(preferences), forKey: Self.storageKey + ".settings")
    }

    static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: storageKey),
              let catalog = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return catalog
    }

    func save(to defaults: UserDefaults = .standard) throws {
        defaults.set(try JSONEncoder().encode(self), forKey: Self.storageKey)
    }

    private static func checkedName(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.utf8.count <= 1024, ApplicationSource.shortcutURL(named: name) != nil
        else { throw Failure.invalid }
        return name
    }

    var entries: [Entry] {
        #if os(macOS)
        guard !library.isEmpty else { return saved }
        guard !saved.isEmpty else { return library }
        let detected = Set(library.map(\.name))
        return library + saved.filter { !detected.contains($0.name) }
        #else
        return saved
        #endif
    }

    @discardableResult
    mutating func add(_ names: [String], includingLibrary: Bool = true) throws -> Int {
        var known = Set((includingLibrary ? entries : saved).map(\.name))
        var newEntries: [Entry] = []
        for name in names {
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            let title = try Self.checkedName(name)
            if known.insert(title).inserted {
                newEntries.append(Entry(id: UUID(), name: title))
            }
        }
        saved.append(contentsOf: newEntries)
        saved.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return newEntries.count
    }

    mutating func remove(_ id: UUID) {
        if let name = saved.first(where: { $0.id == id })?.name { inputs?.removeValue(forKey: name) }
        saved.removeAll { $0.id == id }
    }

    // Existing app launchers can have a custom label. Preserve both names
    // when they differ, and prefer the old learned ID for identical rows.
    func items(alongside apps: [SearchItem]) -> [SearchItem] {
        var names = Set(apps.compactMap { item -> String? in
            guard item.shortcutName == item.title else { return nil }
            return item.title
        })
        var seen = Set<UUID>()
        return entries.compactMap { entry in
            guard names.insert(entry.name).inserted, seen.insert(entry.id).inserted,
                  let url = ApplicationSource.shortcutURL(named: entry.name) else { return nil }
            return SearchItem(id: "shortcut:\(entry.id.uuidString)", title: entry.name,
                              detail: "Run Apple Shortcut", url: url, source: .shortcuts, icon: "square.stack.3d.up")
        }
    }

    static func editorURL(for name: String) -> URL? {
        guard let run = ApplicationSource.shortcutURL(named: name),
              var parts = URLComponents(url: run, resolvingAgainstBaseURL: false) else { return nil }
        parts.host = "open-shortcut"
        return parts.url
    }

    #if os(macOS)
    mutating func setAutomatic(_ enabled: Bool) {
        automatic = enabled
        if !enabled {
            library = []
            refreshedAt = nil
        }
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

    // 'shortcuts list --show-identifiers' ends each line with " (UUID)".
    // Reject a malformed snapshot atomically so a failed sync can't erase
    // cached titles or change a learned shortcut to point somewhere else.
    static func parseList(_ text: String) throws -> [Entry] {
        var seen = Set<UUID>()
        return try text.split(whereSeparator: \.isNewline).compactMap { raw in
            guard let separator = raw.range(of: " (", options: .backwards), raw.last == ")",
                  let id = UUID(uuidString: String(raw[separator.upperBound...].dropLast())) else {
                throw Failure.unavailable
            }
            guard seen.insert(id).inserted else { return nil }
            let title = try checkedName(String(raw[..<separator.lowerBound]))
            return Entry(id: id, name: title)
        }
    }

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
