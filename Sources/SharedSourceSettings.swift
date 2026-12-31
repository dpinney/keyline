import SwiftUI
import EventKit
import Contacts
#if os(iOS)
import UIKit
#endif

extension LauncherModel {
    func summary(for source: SearchSource) -> String {
        switch source {
        case .drive:
            if driveBusy { return signingIn ? "Signing in…" : "Updating titles…" }
            if driveOffline { return "Offline" }
            if canReconnectDrive { return "Check connection" }
            guard account != nil else { return "Sign in with Google" }
            return driveCount == 1 ? "1 item" : "\(driveCount.formatted()) items"
        case .mail:
            if fastmail.busy { return "Checking account…" }
            if fastmailStore.needsToken { return "Update token" }
            guard fastmail.username != nil else { return "Add API token" }
            if fastmail.message != nil { return "Check connection" }
            return fastmail.count == 1 ? "1 recent message" : "\(fastmail.count.formatted()) recent messages"
        case .calendar:
            guard connected(source) else { return "Allow access" }
            if missingAccount(source) { return "No synced calendars" }
            return calendarCount == 1 ? "1 event" : "\(calendarCount.formatted()) events"
        case .contacts:
            guard connected(source) else { return "Allow access" }
            if missingAccount(source) { return "No synced address books" }
            return contactsCount == 1 ? "1 contact" : "\(contactsCount.formatted()) contacts"
        case .clipboard, .snippets: return "On this device"
        case .reminders:
            guard connected(source) else { return "Allow access" }
            if missingAccount(source) { return "No synced lists" }
            return remindersCount == 1 ? "1 open reminder" : "\(remindersCount.formatted()) open reminders"
        }
    }
}

struct AutomaticSearchControl: View {
    @ObservedObject var model: LauncherModel
    let provider: OnlineAccount

    private var explanation: String {
        switch provider {
        case .drive: "Send searches in All to Google to find new files while the index updates."
        case .fastmail: "Send searches in All to Fastmail to include older messages."
        }
    }

    var body: some View {
        Section {
            Toggle("Search online from All", isOn: Binding(
                get: { model.automaticallySearches(provider) },
                set: { model.setAutomaticSearch($0, for: provider) }
            ))
            .accessibilityIdentifier("automatic-\(provider.rawValue)")
        } footer: {
            Text(explanation + " Keyline waits until you pause after typing at least two characters.")
        }
    }
}

struct AppleAccessSettings: View {
    @ObservedObject var model: LauncherModel
    let source: SearchSource
    @State private var requesting = false

    private var explanation: String {
        switch source {
        case .calendar: "Find events from the past 90 days through the next year. You can also create events in writable calendars."
        case .contacts: "Find people by name or initials. Choose a person in Actions to start an email."
        case .reminders: "Find unfinished reminders and add new ones to writable lists."
        default: ""
        }
    }

    private var denied: Bool {
        switch source {
        case .calendar: model.calendarAccess == .denied || model.calendarAccess == .writeOnly
        case .contacts: CNContactStore.authorizationStatus(for: .contacts) == .denied
        case .reminders: EKEventStore.authorizationStatus(for: .reminder) == .denied
        default: false
        }
    }

    private var restricted: Bool {
        switch source {
        case .calendar: model.calendarAccess == .restricted
        case .contacts: CNContactStore.authorizationStatus(for: .contacts) == .restricted
        case .reminders: EKEventStore.authorizationStatus(for: .reminder) == .restricted
        default: false
        }
    }

    private var settingsURL: URL? {
        #if os(macOS)
        let pane = source == .calendar ? "Calendars" : source.title
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)")
        #else
        return URL(string: UIApplication.openSettingsURLString)
        #endif
    }

    private func request() {
        guard !requesting else { return }
        requesting = true
        Task {
            defer { requesting = false }
            switch source {
            case .calendar: await model.enableCalendar()
            case .contacts: await model.enableContacts()
            case .reminders: await model.enableReminders()
            default: break
            }
        }
    }

    var body: some View {
        Section {
            if model.connected(source) {
                Label(model.summary(for: source), systemImage: model.missingAccount(source) ? "info.circle" : "checkmark.circle")
                #if os(iOS)
                if #available(iOS 18.0, *), source == .contacts,
                   CNContactStore.authorizationStatus(for: .contacts) == .limited,
                   let settingsURL {
                    Link("Manage limited Contacts access", destination: settingsURL)
                }
                #endif
            }
            Text(explanation)
            if restricted {
                Label("Access is restricted on this device.", systemImage: "lock")
            } else if denied, let settingsURL {
                Link("Allow \(source.title) in Settings", destination: settingsURL)
            } else if !model.connected(source) {
                Button("Allow \(source.title) access", action: request)
                    .accessibilityIdentifier("allow-\(source.title)")
                    .disabled(requesting)
            } else if let settingsURL {
                Link("Manage access in Settings", destination: settingsURL)
            }
        } footer: {
            if model.missingAccount(source) {
                Text("Turn on \(source.title) for iCloud or another account in system settings. Keyline skips items stored only on this device.")
            } else {
                Text("Use the same accounts on Mac and iPhone. Keyline skips items stored only on this device.")
            }
        }
    }
}
