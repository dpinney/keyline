import Foundation

/// The share extension can only stage an item. The host owns and validates history.
struct IncomingClip: Codable {
    let text: String
    var image: Data?
    var created = Date()

    static func directory() throws -> URL {
        guard let root = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: "group.org.pinney.KeylineKeyboard"
        ) else { throw CocoaError(.fileWriteNoPermission) }
        return root.appendingPathComponent("Inbox", isDirectory: true)
    }

    var valid: Bool {
        (!text.isEmpty || image != nil) && text.utf8.count <= 1_000_000 && (image?.count ?? 0) <= 8_000_000
    }

    func stage() throws {
        var folder = try Self.directory()
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true,
                               attributes: [.protectionKey: FileProtectionType.complete])
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        let existing = try fm.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".clip") }
        guard valid, existing.count < 32 else { throw CocoaError(.fileWriteOutOfSpace) }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(self).write(to: folder.appendingPathComponent(UUID().uuidString + ".clip"),
                                       options: [.completeFileProtection, .atomic])
    }
}
