import EventKit
import Foundation

struct CalendarEventDetail: Identifiable, Sendable {
    let identity: CalendarOccurrence
    var id: String { identity.searchID }
    let title: String
    let calendar: String
    let start: Date
    let end: Date
    let isAllDay: Bool
    let location: String?
    let notes: String?
    let url: URL?
}

@MainActor
final class AppleCalendarSource {
    private let reader = CalendarEventReader()
    private var revision = 0
    private var details: [String: CalendarEventDetail] = [:]
    private(set) var hasWritableCalendar: Bool?
    private(set) var missingAccount = false

    var status: EKAuthorizationStatus {
        EKEventStore.authorizationStatus(for: .event)
    }

    func requestAccess() async throws -> Bool {
        if status == .fullAccess { return true }
        return try await reader.requestAccess()
    }

    func items() async -> [SearchItem] {
        revision += 1
        let request = revision
        guard status == .fullAccess else {
            details.removeAll()
            hasWritableCalendar = nil
            missingAccount = false
            return []
        }

        let snapshot = await reader.snapshot()
        guard !Task.isCancelled, revision == request else { return [] }
        guard status == .fullAccess else {
            details.removeAll()
            hasWritableCalendar = nil
            missingAccount = false
            return []
        }
        details = snapshot.details
        hasWritableCalendar = snapshot.writable
        missingAccount = snapshot.missingAccount
        return snapshot.items
    }

    func detail(for id: String) -> CalendarEventDetail? {
        guard status == .fullAccess else { return nil }
        return details[id]
    }
}

private actor CalendarEventReader {
    private lazy var store = EKEventStore()

    func requestAccess() async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            store.requestFullAccessToEvents { granted, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    func snapshot() -> (items: [SearchItem], details: [String: CalendarEventDetail], writable: Bool, missingAccount: Bool) {
        let calendars = store.calendars(for: .event).filter(AccountStore.includes)
        guard !calendars.isEmpty else { return ([], [:], false, true) }
        let events = events(around: .now, in: calendars)
        let details = Dictionary(events.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let items = details.values.map { event in
            let date = event.start.formatted(
                date: .abbreviated,
                time: event.isAllDay ? .omitted : .shortened
            )
            return SearchItem(
                id: event.id,
                title: event.title,
                detail: "\(event.calendar) · \(date)",
                url: nil,
                source: .calendar,
                icon: "calendar",
                keywords: [
                    event.calendar, date, event.location,
                    event.notes.map { String($0.prefix(16_000)) }, event.url?.absoluteString
                ].compactMap { $0 }
            )
        }
        return (items, details, calendars.contains(where: \.allowsContentModifications), false)
    }

    private func events(around now: Date, in calendars: [EKCalendar]) -> [CalendarEventDetail] {
        let calendar = Calendar.current
        guard let start = calendar.date(byAdding: .day, value: -90, to: now),
              let end = calendar.date(byAdding: .year, value: 1, to: now)
        else { return [] }

        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: calendars)
        return store.events(matching: predicate).compactMap { event in
            guard let identifier = event.eventIdentifier,
                  let start = event.startDate,
                  let end = event.endDate,
                  event.status != .canceled
            else { return nil }

            return CalendarEventDetail(
                identity: CalendarOccurrence(eventID: identifier, itemID: event.calendarItemIdentifier,
                                             occurrence: event.occurrenceDate),
                title: event.title ?? "Untitled event",
                calendar: event.calendar?.title ?? "Calendar",
                start: start,
                end: end,
                isAllDay: event.isAllDay,
                location: event.location,
                notes: event.notes,
                url: event.url
            )
        }
    }
}
