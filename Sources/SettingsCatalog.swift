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

    static var visible: [Self] { allCases.filter { !$0.panes.isEmpty } }

    var panes: [SettingsPane] {
        switch self {
        case .cloud: [.files, .drive, .mail, .personal]
        case .local:
            #if os(macOS)
            [.device]
            #else
            []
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
        case .local:
            #if os(macOS)
            [.bookmark, .safari, .apps, .shortcuts]
            #else
            []
            #endif
        case .preferences: []
        }
    }
}

enum SettingsPane: String, CaseIterable, Hashable {
    case files, mail, personal, sync
    case drive
    case general
    #if os(macOS)
    case device, updates
    #endif

    init?(source: SearchSource?) {
        switch source {
        case .files: self = .files
        case .drive: self = .drive
        case .mail: self = .mail
        case .bookmark, .safari, .shortcuts, .apps:
            #if os(macOS)
            self = .device
            #else
            return nil
            #endif
        case .contacts, .calendar, .reminders: self = .personal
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
        case .general: "slider.horizontal.3"
        #if os(macOS)
        case .device: "macbook"
        case .updates: "arrow.down.circle"
        #endif
        }
    }
}
