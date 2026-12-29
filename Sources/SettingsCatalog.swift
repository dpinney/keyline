/// Keep the same setup routes in the sidebar, on the phone and from filters.
/// Groups describe setup, not the contents of a particular user's indexes.
enum SettingsGroup: CaseIterable, Hashable {
    case shared, custom, device

    var title: String {
        switch self {
        case .shared: "Mac & iPhone"
        case .custom: "Custom setup & imports"
        case .device:
            #if os(macOS)
            "This Mac"
            #else
            "This iPhone"
            #endif
        }
    }

    var panes: [SettingsPane] {
        switch self {
        case .shared: [.files, .mail, .personal, .sync]
        case .custom: [.drive, .safari, .shortcuts, .apps]
        case .device:
            #if os(macOS)
            [.device, .general, .updates]
            #else
            [.device, .general]
            #endif
        }
    }
}

enum SettingsPane: String, CaseIterable, Hashable {
    case files, mail, personal, sync
    case drive, safari, shortcuts, apps
    case device, general
    #if os(macOS)
    case updates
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
        case .personal: "Calendar, Contacts & Reminders"
        case .sync: "Device Sync"
        case .drive: "Google Drive"
        case .safari: "Safari Imports"
        case .shortcuts: "Shortcuts"
        case .apps: "App Launchers"
        case .general: "General"
        #if os(macOS)
        case .device: "Mac-Only Sources"
        case .updates: "Updates"
        #else
        case .device: "iPhone App Links"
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
        #else
        case .device: "iphone"
        #endif
        }
    }
}
