import Foundation

enum SearchSource: String, Codable, CaseIterable, Hashable, Sendable {
    case drive, files, calendar, contacts, reminders, apps, bookmark, sample

    var title: String {
        switch self {
        case .drive: "Google Drive"
        case .files: "Files"
        case .calendar: "Calendar"
        case .contacts: "Contacts"
        case .reminders: "Reminders"
        case .apps: "Apps"
        case .bookmark: "Bookmarks"
        case .sample: "Demo"
        }
    }
}

struct SearchItem: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let title: String
    let detail: String
    let url: URL?
    let source: SearchSource
    let icon: String
    var keywords: [String]? = nil

    var isFolder: Bool { icon == "folder" }
}
