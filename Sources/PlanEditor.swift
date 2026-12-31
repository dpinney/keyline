import EventKit
import SwiftUI

struct PlanDraft: Identifiable {
    let id = UUID()
    let kind: PlanningKind
    let input: ActionInput
    var start: Date? = nil
    var notes: String = ""
}

/// Only creates a new record after review. Opening a destination never edits
/// the subject, changes an existing event or sends a calendar invitation.
struct PlanEditor: View {
    let draft: PlanDraft
    let saved: (PlanningKind) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var store = EKEventStore()
    @State private var destinations: [EKCalendar] = []
    @State private var selection = ""
    @State private var filter = ""
    @State private var title: String
    @State private var notes = ""
    @State private var includeLink = true
    @State private var timed: Bool
    @State private var start = Date.now.addingTimeInterval(3600)
    @State private var minutes = 30
    @State private var loading = true
    @State private var saving = false
    @State private var errorMessage: String?

    init(draft: PlanDraft, saved: @escaping (PlanningKind) -> Void) {
        self.draft = draft
        self.saved = saved
        _title = State(initialValue: draft.kind == .event ? draft.input.defaultEventTitle : draft.input.title)
        _notes = State(initialValue: draft.notes)
        _timed = State(initialValue: draft.kind == .event || draft.start != nil)
        if let start = draft.start { _start = State(initialValue: start) }
    }

    private var isEvent: Bool { draft.kind == .event }
    private var kind: EKEntityType { isEvent ? .event : .reminder }
    private var choiceLabel: String { isEvent ? "Calendar" : "List" }
    private var matches: [EKCalendar] {
        if filter.isEmpty { return destinations }
        return destinations.filter { $0.title.localizedStandardContains(filter) || $0.source.title.localizedStandardContains(filter) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title, axis: .vertical)
                        .font(.headline)
                        .lineLimit(1...3)
                    TextField("Notes", text: $notes, axis: .vertical)
                        .lineLimit(1...4)
                    if draft.input.planLink != nil {
                        Toggle(isOn: $includeLink) {
                            Label(draft.input.item.source == .mail ? "Link to original email" : "Include original link",
                                  systemImage: "link")
                        }
                        .help("Keep a link back to the original item")
                        .accessibilityIdentifier("plan-include-link")
                    }
                } header: {
                    Label(draft.input.item.source.title, systemImage: draft.input.item.icon)
                } footer: {
                    if isEvent && draft.input.item.source == .contacts {
                        Text("Creates an event on your calendar. No invitation will be sent.")
                    }
                }
                Section {
                    if !isEvent { Toggle("Due date", isOn: $timed) }
                    if timed {
                        DatePicker(isEvent ? "Starts" : "Due", selection: $start)
                        if isEvent {
                            Picker("Duration", selection: $minutes) {
                                ForEach([15, 30, 45, 60, 90, 120], id: \.self) { value in
                                    Text("\(value) min").tag(value)
                                }
                            }
                        }
                    }
                }
                Section(choiceLabel) {
                    if loading {
                        ProgressView("Checking access…")
                    } else if !destinations.isEmpty {
                        if destinations.count > 5 {
                            TextField(isEvent ? "Find a calendar" : "Find a list", text: $filter)
                        }
                        ForEach(matches, id: \.calendarIdentifier) { calendar in
                            Button {
                                selection = calendar.calendarIdentifier
                                filter = ""
                            } label: {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(calendar.title).foregroundStyle(.primary)
                                        Text(calendar.source.title).font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if selection == calendar.calendarIdentifier {
                                        Image(systemName: "checkmark").foregroundStyle(.tint)
                                    }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selection == calendar.calendarIdentifier ? .isSelected : [])
                        }
                        if matches.isEmpty { Text("No matches").foregroundStyle(.secondary) }
                    }
                    if let errorMessage { Text(errorMessage).foregroundStyle(.red) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle(draft.kind.title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("plan-cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", action: create)
                        .accessibilityIdentifier("plan-create")
                        .disabled(loading || saving || selection.isEmpty || !filter.isEmpty ||
                                  title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 480, minHeight: 430, idealHeight: 540)
        #endif
        .task { await load() }
    }

    @MainActor
    private func load() async {
        defer { loading = false }
        do {
            if EKEventStore.authorizationStatus(for: kind) == .notDetermined {
                if isEvent { _ = try await store.requestFullAccessToEvents() }
                else { _ = try await store.requestFullAccessToReminders() }
            }
            guard !Task.isCancelled else { return }
            guard EKEventStore.authorizationStatus(for: kind) == .fullAccess else {
                errorMessage = "Allow access to \(isEvent ? "Calendar" : "Reminders") in Settings to create this item."
                return
            }
            destinations = store.calendars(for: kind).filter { AccountStore.includes($0) && $0.allowsContentModifications }
                .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            let preferred = isEvent ? store.defaultCalendarForNewEvents : store.defaultCalendarForNewReminders()
            selection = destinations.first { $0.calendarIdentifier == preferred?.calendarIdentifier }?.calendarIdentifier
                ?? destinations.first?.calendarIdentifier ?? ""
            if selection.isEmpty { errorMessage = isEvent ? "No writable account calendar." : "No writable account list." }
        } catch { errorMessage = error.localizedDescription }
    }

    @MainActor
    private func create() {
        guard !saving, !selection.isEmpty, filter.isEmpty else { return }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, EKEventStore.authorizationStatus(for: kind) == .fullAccess,
              let calendar = store.calendar(withIdentifier: selection), AccountStore.includes(calendar), calendar.allowsContentModifications else {
            errorMessage = "This destination is no longer available."
            return
        }
        saving = true
        do {
            if isEvent {
                let event = EKEvent(eventStore: store)
                event.calendar = calendar
                event.title = name
                event.startDate = start
                event.endDate = start.addingTimeInterval(TimeInterval(minutes * 60))
                event.notes = notes.isEmpty ? nil : notes
                event.url = includeLink ? draft.input.planLink : nil
                try store.save(event, span: .thisEvent)
            } else {
                let reminder = EKReminder(eventStore: store)
                reminder.calendar = calendar
                reminder.title = name
                if timed {
                    reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: start)
                }
                reminder.notes = notes.isEmpty ? nil : notes
                reminder.url = includeLink ? draft.input.planLink : nil
                try store.save(reminder, commit: true)
            }
            saved(draft.kind)
        } catch {
            saving = false
            errorMessage = error.localizedDescription
        }
    }
}
