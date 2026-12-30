import EventKit
import Foundation

struct AppleReminderDetail: Identifiable, Sendable {
    let id: String
    let localID: String
    let title: String
    let list: String
    let dueDate: Date?
    let isAllDay: Bool
    let priority: Int
    let notes: String?
    let url: URL?
}

@MainActor
final class AppleReminderSource {
    private let reader = ReminderReader()
    private var snapshot = ReminderSnapshot()
    private var refreshRevision = 0
    var hasWritableList: Bool? { snapshot.writable }
    var missingAccount: Bool { snapshot.missingAccount }

    var status: EKAuthorizationStatus {
        EKEventStore.authorizationStatus(for: .reminder)
    }

    func requestAccess() async throws -> Bool {
        if status == .fullAccess { return true }
        return try await reader.requestAccess()
    }

    func items() async -> [SearchItem] {
        refreshRevision += 1
        let revision = refreshRevision
        guard status == .fullAccess else {
            snapshot = ReminderSnapshot()
            return []
        }
        let updated = await reader.snapshot()
        guard status == .fullAccess else {
            snapshot = ReminderSnapshot()
            return []
        }
        if !Task.isCancelled, revision == refreshRevision, let updated {
            snapshot = updated
        }
        return snapshot.items
    }

    func detail(for id: String) -> AppleReminderDetail? {
        guard status == .fullAccess else { return nil }
        return snapshot.details[id]
    }
}

private struct ReminderSnapshot: Sendable {
    var items: [SearchItem] = []
    var details: [String: AppleReminderDetail] = [:]
    var writable: Bool?
    var missingAccount = false
}

private actor ReminderReader {
    private lazy var store = EKEventStore()

    func requestAccess() async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            store.requestFullAccessToReminders { granted, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    func snapshot() async -> ReminderSnapshot? {
        let lists = store.calendars(for: .reminder).filter(AccountStore.includes)
        guard !lists.isEmpty else { return ReminderSnapshot(writable: false, missingAccount: true) }
        let writable = lists.contains(where: \.allowsContentModifications)
        let predicate = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: lists)
        return await withCheckedContinuation { continuation in
            // Convert EventKit objects to values in the callback. They stay inside
            // the reader, and none of the user's Reminders data is written to disk.
            _ = store.fetchReminders(matching: predicate) { reminders in
                continuation.resume(returning: reminders.map { Self.makeSnapshot($0, writable: writable) })
            }
        }
    }

    private static func makeSnapshot(_ reminders: [EKReminder], writable: Bool) -> ReminderSnapshot {
        var result = ReminderSnapshot(writable: writable)
        var externalIDCounts: [String: Int] = [:]
        let incomplete = reminders.filter { !$0.isCompleted }
        for reminder in incomplete {
            if let externalID = reminder.calendarItemExternalIdentifier, !externalID.isEmpty {
                externalIDCounts[externalID, default: 0] += 1
            }
        }
        for reminder in incomplete {
            // Server identifiers can survive an EventKit full sync and can match
            // across devices. Duplicate server identifiers need local identities.
            let id: String
            if let externalID = reminder.calendarItemExternalIdentifier, externalIDCounts[externalID] == 1 {
                id = "reminder:server:" + externalID
            } else {
                id = "reminder:local:" + reminder.calendarItemIdentifier
            }
            guard result.details[id] == nil else { continue }
            let due = dueDate(from: reminder.dueDateComponents)
            let detail = AppleReminderDetail(
                id: id,
                localID: reminder.calendarItemIdentifier,
                title: reminder.title ?? "Untitled reminder",
                list: reminder.calendar?.title ?? "Reminders",
                dueDate: due.date,
                isAllDay: due.isAllDay,
                priority: reminder.priority,
                notes: reminder.notes,
                url: reminder.url
            )
            let dateLabel = due.date?.formatted(
                date: .abbreviated,
                time: due.isAllDay ? .omitted : .shortened
            )
            let terms = [detail.list] + (dateLabel.map { [$0] } ?? [])
            result.details[id] = detail
            result.items.append(SearchItem(
                id: id,
                title: detail.title,
                detail: terms.joined(separator: " · "),
                url: detail.url,
                source: .reminders,
                icon: "checklist",
                keywords: terms + [
                    detail.notes.map { String($0.prefix(16_000)) }, detail.url?.absoluteString
                ].compactMap { $0 }
            ))
        }
        return result
    }

    private static func dueDate(from components: DateComponents?) -> (date: Date?, isAllDay: Bool) {
        guard var components, components.year != nil, components.month != nil, components.day != nil else {
            return (nil, false)
        }
        let isAllDay = components.hour == nil && components.minute == nil && components.second == nil
        var calendar = Calendar(identifier: .gregorian)
        // Date-only reminders stay on their calendar day, and floating times
        // without an explicit zone use the device's current time zone.
        calendar.timeZone = isAllDay ? .current : (components.timeZone ?? .current)
        components.calendar = calendar
        components.timeZone = calendar.timeZone
        return (calendar.date(from: components), isAllDay)
    }
}
