/// Search, setup and the source picker use the same five sources.
enum SettingsGroup: CaseIterable, Hashable {
    case accounts, apple, preferences

    var title: String {
        switch self {
        case .accounts: "Accounts"
        case .apple: "Apple"
        case .preferences: "Keyline"
        }
    }

    var panes: [SettingsPane] {
        switch self {
        case .accounts: [.source(.drive), .source(.mail)]
        case .apple: [.source(.calendar), .source(.contacts), .source(.reminders)]
        case .preferences: [.general]
        }
    }
}

enum SettingsPane: Hashable {
    case source(SearchSource)
    case general

    var title: String {
        switch self {
        case .source(let source): source.title
        case .general: "General"
        }
    }

    var icon: String {
        switch self {
        case .source(let source): source.icon
        case .general: "slider.horizontal.3"
        }
    }

    var key: String {
        switch self {
        case .source(let source): source.rawValue
        case .general: "general"
        }
    }
}
