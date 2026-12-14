import Foundation

enum SearchSource: String, Codable, CaseIterable, Hashable, Sendable {
    case drive, files, calendar, contacts, reminders, apps, mail, safari, bookmark, sample

    // Keep the provider identity for opening and learning. Files covers
    // both kinds of documents, Drive covers only Google-backed documents.
    func includes(_ candidate: SearchSource, desktopDrive: Bool) -> Bool {
        self == candidate || (self == .files && candidate == .drive) ||
            (self == .drive && candidate == .files && desktopDrive)
    }

    var title: String {
        switch self {
        case .drive: "Google Drive"
        case .files: "Files"
        case .calendar: "Calendar"
        case .contacts: "Contacts"
        case .reminders: "Reminders"
        case .apps: "Apps"
        case .mail: "Mail"
        case .safari: "Safari History"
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
    var desktopDrive: Bool? = nil

    var isFolder: Bool { icon == "folder" }
}
