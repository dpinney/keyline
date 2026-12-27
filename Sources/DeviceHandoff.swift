#if os(iOS) || os(macOS)
import Foundation
import CryptoKit

/// A handoff is a suggestion to reveal a matching local record. The other
/// device cannot supply a launch URL, file grant, attachment or command.
/// One expiring offer per direction keeps the shared folder bounded.
struct DeviceHandoff: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let created: Date
    let source: SearchSource
    private let recordID: String?
    private let fileKey: Data?

    static func supports(_ item: SearchItem, options: DeviceSyncOptions) -> Bool {
        switch item.source {
        case .files: return FolderCatalog.cachedLocation(item) != nil && !item.isFolder && item.desktopDrive != true
        case .bookmark: return options.bookmarks && item.id.hasPrefix("bookmark:")
        case .safari: return options.history && item.id.hasPrefix("safari:")
        case .drive: return item.id.hasPrefix("drive:")
        case .reminders: return item.id.hasPrefix("reminder:server:")
        case .mail: return item.id.hasPrefix("fastmail:") ||
            (item.id.hasPrefix("mail:") && !item.id.hasPrefix("mail:local:"))
        default: return false
        }
    }

    init?(_ item: SearchItem, options: DeviceSyncOptions, now: Date = .now) {
        guard Self.supports(item, options: options), item.id.utf8.count <= 4096 else { return nil }
        id = UUID()
        created = now
        source = item.source
        recordID = item.source == .files ? nil : item.id
        fileKey = item.source == .files ? Self.key(item) : nil
    }

    private static func key(_ item: SearchItem) -> Data {
        // The display breadcrumb starts at the folder the user picked.
        // The grant UUID and absolute sandbox path differ across devices.
        let label = (item.detail + "\0" + item.title).precomposedStringWithCanonicalMapping
        return Data(SHA256.hash(data: Data(label.utf8)))
    }

    func isCurrent(at now: Date = .now) -> Bool {
        let age = now.timeIntervalSince(created)
        return age >= -300 && age < 24 * 3600
    }

    func resolve(in index: SearchIndex, options: DeviceSyncOptions, now: Date = .now) -> SearchItem? {
        guard isCurrent(at: now) else { return nil }
        if source == .files, let fileKey, fileKey.count == 32, recordID == nil {
            return index.uniqueItem(in: .files) { candidate in
                !candidate.isFolder && Self.key(candidate) == fileKey && Self.supports(candidate, options: options)
            }
        }
        guard source != .files, fileKey == nil, let recordID, let item = index.item(withID: recordID),
              source == item.source, Self.supports(item, options: options) else { return nil }
        return item
    }
}
#endif
