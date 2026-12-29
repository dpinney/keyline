/// Keep the same setup routes in the sidebar, on the phone and from filters.
/// Groups describe setup, not the contents of a particular user's indexes.
enum SettingsGroup: CaseIterable, Hashable {
    case cloud, local, preferences

    var title: String {
        switch self {
        case .cloud: "Cloud"
        case .local: "Local"
        case .preferences: "Keyline"
        }
    }

    var panes: [SettingsPane] {
        switch self {
        case .cloud: [.files, .mail, .personal, .drive]
        case .local:
            #if os(macOS)
            [.device, .safari, .apps, .shortcuts]
            #else
            [.safari, .apps, .shortcuts]
            #endif
        case .preferences:
            #if os(macOS)
            [.sync, .general, .updates]
            #else
            [.sync, .general]
            #endif
        }
    }

    var filters: [SearchSource] {
        switch self {
        case .cloud: [.files, .drive, .calendar, .contacts, .mail, .reminders]
        case .local: [.bookmark, .safari, .apps, .shortcuts]
        case .preferences: []
        }
    }

    // Always show the current filter, even when it came from the menu or a deep link.
    static func tabs(selected: SearchSource?) -> [SearchSource] {
        let primary = cloud.filters
        guard let selected, !primary.contains(selected) else { return primary }
        return primary + [selected]
    }
}

enum SettingsPane: String, CaseIterable, Hashable {
    case files, mail, personal, sync
    case drive, safari, shortcuts, apps
    case general
    #if os(macOS)
    case device, updates
    #endif

    init?(source: SearchSource?) {
        switch source {
        case .files: self = .files
        case .drive: self = .drive
        case .mail: self = .mail
        case .bookmark, .safari: self = .safari
        case .contacts, .calendar, .reminders: self = .personal
        case .apps: self = .apps
        case .shortcuts: self = .shortcuts
        case .sample: self = .general
        case nil: return nil
        }
    }

    var title: String {
        switch self {
        case .files: "Files & Folders"
        case .mail: "Mail Accounts"
        case .personal: "Apple Sources"
        case .sync: "Device Sync"
        case .drive: "Google Drive"
        case .safari: "Safari Imports"
        case .shortcuts: "Apple Shortcuts"
        case .apps: "Apps & Links"
        case .general: "General"
        #if os(macOS)
        case .device: "Mac-Only Sources"
        case .updates: "Updates"
        #endif
        }
    }

    var icon: String {
        switch self {
        case .files: "folder"
        case .mail: "envelope"
        case .personal: "calendar"
        case .sync: "lock.icloud"
        case .drive: "externaldrive"
        case .safari: "safari"
        case .shortcuts: "square.stack.3d.up"
        case .apps: "arrow.up.forward.app"
        case .general: "slider.horizontal.3"
        #if os(macOS)
        case .device: "macbook"
        case .updates: "arrow.down.circle"
        #endif
        }
    }
}
