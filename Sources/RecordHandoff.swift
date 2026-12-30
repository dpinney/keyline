import Foundation

/// EventKit's eventIdentifier can be shared by a whole series. Keep the learned
/// search ID stable and use the original occurrence date even for moved events.
struct CalendarOccurrence: Equatable, Sendable {
    let eventID: String
    let itemID: String
    let occurrence: Date?

    var searchID: String {
        if let occurrence { return "calendar:\(eventID):\(occurrence.timeIntervalSinceReferenceDate)" }
        return "calendar:\(eventID)"
    }

    func calendarURL(start: Date) -> URL? {
        guard let uuid = UUID(uuidString: itemID) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let date = formatter.string(from: occurrence ?? start)
        return URL(string: "ical://ekevent/\(date)/\(uuid.uuidString)?method=show&options=more")
    }
}

/// Only identifiers read from this device's stores can become app links.
/// In particular, the URL field on an event or reminder is user content.
enum RecordLink {
    static func contact(_ identifier: String) -> URL? {
        let suffix = ":ABPerson"
        let raw = identifier.hasSuffix(suffix) ? String(identifier.dropLast(suffix.count)) : identifier
        guard let uuid = UUID(uuidString: raw) else { return nil }
        // A literal colon in a URL authority introduces a port.
        return URL(string: "addressbook://\(uuid.uuidString)%3AABPerson")
    }

    static func reminder(_ localID: String) -> URL? {
        guard let uuid = UUID(uuidString: localID) else { return nil }
        return URL(string: "x-apple-reminderkit://REMCDReminder/\(uuid.uuidString)")
    }
}

#if canImport(Contacts) && canImport(EventKit)
import Contacts
import EventKit

/// Only account-backed stores. Don't rely on the display name or on the
/// device's default calendar, which can point to an "On My…" store.
enum AccountStore {
    static func includes(_ type: CNContainerType) -> Bool {
        type == .cardDAV || type == .exchange || (type == .local && planningFixture)
    }

    static func includes(_ type: EKSourceType) -> Bool {
        type == .calDAV || type == .exchange || type == .mobileMe || (type == .local && planningFixture)
    }

    static func includes(_ calendar: EKCalendar) -> Bool {
        guard let source = calendar.source else { return false }
        return includes(source.sourceType)
    }

    private static var planningFixture: Bool {
        #if DEBUG && targetEnvironment(simulator) && os(iOS) && !SWIFT_PACKAGE
        let process = ProcessInfo.processInfo
        return (process.arguments.contains("--keyline-planning-test") ||
                process.arguments.contains("--keyline-planning-reopen")) &&
            process.environment["SIMULATOR_DEVICE_NAME"]?.hasPrefix("Keyline-large-Debug-") == true
        #else
        return false
        #endif
    }
}
#endif

#if !SWIFT_PACKAGE
#if os(iOS)
import ContactsUI
import EventKitUI
import SwiftUI
#else
import AppKit
#endif

enum RecordHandoff {
    case link(URL, bundleID: String)
    #if os(iOS)
    case card(RecordCard)
    #endif

    enum Failure: LocalizedError {
        case unavailable, preview

        var errorDescription: String? {
            switch self {
            case .unavailable: "The selected record changed or is no longer accessible. Refresh the source and try again."
            case .preview: "The app could not open this record."
            }
        }
    }

    // Refetch on demand. Never search by title or trust a saved abbreviation
    // to supply a URL. The caller rechecks the query before presenting the result.
    @MainActor
    static func resolve(_ item: SearchItem, model: LauncherModel) async throws -> RecordHandoff {
        switch item.source {
        case .contacts:
            guard let person = model.contact(item) else { throw Failure.unavailable }
            #if os(iOS)
            let keys = CNContactViewController.descriptorForRequiredKeys()
            #else
            let keys = CNContactIdentifierKey as NSString
            #endif
            let contact = await Task.detached(priority: .userInitiated) { () -> CNContact? in
                let store = CNContactStore()
                let owner = CNContainer.predicateForContainerOfContact(withIdentifier: person.identifier)
                guard let containers = try? store.containers(matching: owner),
                      containers.contains(where: { AccountStore.includes($0.type) }) else { return nil }
                let request = CNContactFetchRequest(keysToFetch: [keys])
                request.predicate = CNContact.predicateForContacts(withIdentifiers: [person.identifier])
                request.unifyResults = false
                var result: CNContact?
                do {
                    try store.enumerateContacts(with: request) { match, stop in
                        result = match
                        stop.pointee = true
                    }
                } catch { return nil }
                return result
            }.value
            guard let contact, contact.identifier == person.identifier,
                  model.contact(item) != nil else { throw Failure.unavailable }
            #if os(iOS)
            return .card(RecordCard(.contact(contact)))
            #else
            guard let url = RecordLink.contact(contact.identifier) else { throw Failure.preview }
            return .link(url, bundleID: "com.apple.AddressBook")
            #endif

        case .calendar:
            guard let detail = model.event(item) else { throw Failure.unavailable }
            // event(withIdentifier:) returns the first occurrence. Fetch just
            // the selected time and check all IDs to avoid opening another week.
            let result = await Task.detached(priority: .userInitiated) { () -> (EKEventStore, EKEvent)? in
                let store = EKEventStore()
                let calendars = store.calendars(for: .event).filter(AccountStore.includes)
                guard !calendars.isEmpty else { return nil }
                let predicate = store.predicateForEvents(withStart: detail.start.addingTimeInterval(-1),
                                                         end: detail.start.addingTimeInterval(1), calendars: calendars)
                let match = store.events(matching: predicate).first { event in
                    event.status != .canceled && event.startDate == detail.start &&
                    event.eventIdentifier == detail.identity.eventID &&
                    event.calendarItemIdentifier == detail.identity.itemID &&
                    event.occurrenceDate == detail.identity.occurrence
                }
                return match.map { (store, $0) }
            }.value
            guard let result, model.event(item)?.identity == detail.identity else { throw Failure.unavailable }
            #if os(iOS)
            return .card(RecordCard(.event(result.0, result.1)))
            #else
            guard let url = detail.identity.calendarURL(start: detail.start) else { throw Failure.preview }
            return .link(url, bundleID: "com.apple.iCal")
            #endif

        case .reminders:
            guard let detail = model.reminder(item) else { throw Failure.unavailable }
            let current = await Task.detached(priority: .userInitiated) {
                let store = EKEventStore()
                guard let reminder = store.calendarItem(withIdentifier: detail.localID) as? EKReminder,
                      let list = reminder.calendar, AccountStore.includes(list), !reminder.isCompleted else { return false }
                return reminder.calendarItemIdentifier == detail.localID
            }.value
            guard current, model.reminder(item)?.localID == detail.localID else { throw Failure.unavailable }
            guard let url = RecordLink.reminder(detail.localID) else { throw Failure.preview }
            return .link(url, bundleID: "com.apple.reminders")

        default:
            throw Failure.unavailable
        }
    }

    /// Calendar and Reminders links can vary across OS versions. If the
    /// system refuses a link, let the launcher show the exact item in Quick Look.
    @MainActor
    static func open(_ url: URL, bundleID: String) async throws {
        #if os(macOS)
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            throw Failure.preview
        }
        do {
            _ = try await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init())
        } catch {
            throw Failure.preview
        }
        #else
        guard await UIApplication.shared.open(url) else { throw Failure.preview }
        #endif
    }
}

#if os(iOS)
/// Use Apple's native read-only screens. The card owns the store for the
/// lifetime of the selected event, including during modal transitions.
struct RecordCard: Identifiable, UIViewControllerRepresentable {
    enum Content {
        case contact(CNContact)
        case event(EKEventStore, EKEvent)
    }

    let id = UUID()
    let content: Content
    @Environment(\.dismiss) private var dismiss

    init(_ content: Content) { self.content = content }

    final class Coordinator: NSObject, EKEventViewDelegate {
        let close: () -> Void
        init(close: @escaping () -> Void) { self.close = close }

        func eventViewController(_ controller: EKEventViewController, didCompleteWith action: EKEventViewAction) {
            close()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator { dismiss() }
    }

    func makeUIViewController(context: Context) -> UINavigationController {
        let controller: UIViewController
        switch content {
        case .contact(let contact):
            let card = CNContactViewController(for: contact)
            card.allowsEditing = false
            card.allowsActions = true
            controller = card
        case .event(_, let event):
            let card = EKEventViewController()
            card.event = event
            card.allowsEditing = false
            card.delegate = context.coordinator
            controller = card
        }
        let close = context.coordinator.close
        controller.navigationItem.leftBarButtonItem = UIBarButtonItem(
            systemItem: .done, primaryAction: UIAction { _ in close() }
        )
        return UINavigationController(rootViewController: controller)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}
}
#endif
#endif
