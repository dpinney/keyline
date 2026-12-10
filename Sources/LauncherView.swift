import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
import QuickLookUI
#else
import QuickLook
#endif

struct LauncherView: View {
    @ObservedObject var model: LauncherModel
    var hotKeyLabel: String? = nil
    #if os(macOS)
    var macLauncher: MacLauncherDelegate?
    #endif
    let dismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @State private var showSettings = false
    @State private var event: CalendarEventDetail?
    @State private var person: ContactDetail?
    @State private var reminder: AppleReminderDetail?
    @State private var example: SearchItem?
    @State private var previewURL: URL?
    @State private var scopedRoot: URL?
    @State private var opening = false

    private var background: Color {
        colorScheme == .dark ? Color(red: 0.09, green: 0.13, blue: 0.15) : Color(red: 0.97, green: 0.97, blue: 0.94)
    }
    private var surface: Color {
        colorScheme == .dark ? Color(red: 0.14, green: 0.19, blue: 0.21) : .white
    }
    private var accent: Color {
        colorScheme == .dark ? Color(red: 0.52, green: 0.85, blue: 0.80) : Color(red: 0.09, green: 0.39, blue: 0.38)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            search
            if model.isGlobalSearch { sourcePicker } else { navigationBar }
            if model.results.isEmpty {
                emptyResults
            } else {
                resultList
            }
            footer
        }
        .padding(20)
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(background.ignoresSafeArea())
        .tint(accent)
        .sheet(isPresented: $showSettings, onDismiss: model.refocus) {
            #if os(macOS)
            LauncherSettings(model: model, launcher: macLauncher)
            #else
            LauncherSettings(model: model)
            #endif
        }
        .sheet(item: $event, onDismiss: model.refocus) { event in
            detailSheet(title: event.title, symbol: "calendar") {
                Text(event.calendar).foregroundStyle(.secondary)
                if event.isAllDay {
                    Label(event.start.formatted(date: .abbreviated, time: .omitted), systemImage: "clock")
                } else {
                    Label("\(event.start.formatted(date: .abbreviated, time: .shortened)) – \(event.end.formatted(date: .omitted, time: .shortened))", systemImage: "clock")
                }
                if let location = event.location, !location.isEmpty {
                    Label(location, systemImage: "mappin")
                }
                if let notes = event.notes, !notes.isEmpty { Text(notes).textSelection(.enabled) }
                if let url = event.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                    Link("Event link", destination: url)
                }
            }
        }
        .sheet(item: $person, onDismiss: model.refocus) { contact in
            contactSheet(contact)
        }
        .sheet(item: $reminder, onDismiss: model.refocus) { reminder in
            reminderSheet(reminder)
        }
        .sheet(item: $example, onDismiss: model.refocus) { item in
            detailSheet(title: item.title, symbol: item.icon) {
                Text(item.detail).foregroundStyle(.secondary)
                Text("Open an example to teach Keyline your abbreviation. Connect Google Drive to search your own files.")
                Button("Connect Google Drive") {
                    example = nil
                    Task { await model.connectDrive() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!model.googleConfigured || model.driveBusy)
            }
        }
        .onChange(of: model.contactsAllowed) { _, allowed in
            if !allowed { person = nil }
        }
        .onChange(of: model.remindersAllowed) { _, allowed in
            if !allowed { reminder = nil }
        }
        #if os(macOS)
        .sheet(isPresented: Binding(
            get: { previewURL != nil },
            set: { if !$0 { previewURL = nil } }
        ), onDismiss: finishPreview) {
            if let previewURL {
                VStack(spacing: 0) {
                    HStack {
                        Text(previewURL.lastPathComponent)
                            .lineLimit(1)
                        Spacer()
                        Button("Done") { self.previewURL = nil }
                            .keyboardShortcut(.cancelAction)
                    }
                    .padding(12)
                    MacFilePreview(url: previewURL)
                        .frame(minWidth: 600, minHeight: 420)
                }
            }
        }
        #else
        .quickLookPreview($previewURL)
        .onChange(of: previewURL) { _, url in
            if url == nil { finishPreview() }
        }
        #endif
        .alert("Keyline", isPresented: Binding(
            get: { model.actionError != nil },
            set: { if !$0 { model.actionError = nil } }
        )) {
            Button("OK") { model.actionError = nil }
        } message: {
            Text(model.actionError ?? "")
        }
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(systemName: "arrow.turn.down.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(Color(red: 0.09, green: 0.39, blue: 0.38), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            Text("Keyline")
                .font(.system(.headline, design: .monospaced))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if model.navigationLoading || model.driveBusy {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(model.navigationLoading ? "Loading selection" : "Updating Google Drive")
            }
            if model.sendTitle == nil {
                Button {
                    model.toggleBrowse()
                } label: {
                    Image(systemName: model.browsing ? "magnifyingglass" : "folder")
                        .font(.system(size: 17))
                        .frame(width: 34, height: 34)
                }
                .buttonStyle(.plain)
                .foregroundStyle(model.browsing ? accent : .secondary)
                .help(model.browsing ? "Back to search" : "Browse folders")
                .accessibilityLabel(model.browsing ? "Back to search" : "Browse folders")
            }
            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 17))
                    .frame(width: 36, height: 34)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Sources and settings")
            .accessibilityLabel("Sources and settings")
        }
    }

    private var search: some View {
        HStack(spacing: 12) {
            Image(systemName: model.sendTitle != nil ? "arrow.turn.up.right" : "magnifyingglass")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(accent)
                .accessibilityHidden(true)
            LauncherSearchField(
                text: $model.query,
                placeholder: model.searchPlaceholder,
                focusRequest: model.focusRequest,
                submit: { open(model.selected) },
                move: model.move,
                escape: escape,
                tab: { model.beginSend() },
                enterFolder: { model.enterFolder() },
                leaveFolder: model.goBack,
                cancelSend: model.cancelSend
            )
            .frame(height: 34)
            if model.hasQuery {
                Button {
                    model.query = ""
                    model.refocus()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 34)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(accent.opacity(0.45)))
    }

    private var navigationBar: some View {
        HStack(spacing: 9) {
            Button {
                _ = model.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .foregroundStyle(accent)
            .accessibilityLabel("Back")
            .disabled(!model.canGoBack)
            if let sendTitle = model.sendTitle {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.isChoosingCopyFolder ? model.browseTitle : "Send To")
                        .font(.subheadline.weight(.semibold))
                    Text(sendTitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Button("Cancel") { _ = model.cancelSend() }
                    .buttonStyle(.plain)
                    .foregroundStyle(accent)
            } else {
                Text(model.browseTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
    }

    private var sourcePicker: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                sourceButton(nil, label: "All")
                ForEach(model.availableSources, id: \.self) { source in
                    sourceButton(source, label: source.title)
                }
            }
        }
        .scrollIndicators(.hidden)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func sourceButton(_ source: SearchSource?, label: String) -> some View {
        let selected = source == model.source
        return Button {
            model.source = source
            model.refocus()
        } label: {
            Text(label)
                .font(.subheadline.weight(selected ? .semibold : .medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .foregroundStyle(selected ? accent : .secondary)
                .background(selected ? accent.opacity(0.12) : Color.clear, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var resultList: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 3) {
                    ForEach(model.results) { item in
                        resultRow(item)
                            .id(item.id)
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: model.selectedID) { _, id in
                if let id { scroll.scrollTo(id) }
            }
        }
    }

    private func resultRow(_ item: SearchItem) -> some View {
        let selected = model.selectedID == item.id
        return HStack(spacing: 2) {
            Button {
                open(item)
            } label: {
                HStack(spacing: 11) {
                    Image(systemName: item.icon)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(accent)
                        .frame(width: 34, height: 34)
                        .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title)
                            .font(.body.weight(selected ? .semibold : .medium))
                            .lineLimit(1)
                        Text(item.detail.isEmpty ? item.source.title : item.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if selected && model.isReturnTarget {
                        Image(systemName: "pin.fill")
                            .font(.caption)
                            .foregroundStyle(accent)
                            .accessibilityLabel("Return target")
                    }
                    if model.canEnterFolder(item) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(accent)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.leading, 9)
                .padding(.trailing, model.canSend(item) ? 3 : 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            if model.canSend(item) {
                Button {
                    _ = model.beginSend(item)
                } label: {
                    Image(systemName: "arrow.turn.up.right")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 39, height: 40)
                }
                .buttonStyle(.plain)
                .foregroundStyle(selected ? accent : Color.secondary)
                .help("Send To (Tab)")
                .accessibilityLabel("Send \(item.title)")
            }
        }
        .background(selected ? accent.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 9))
        .contextMenu {
            if model.hasQuery && model.isGlobalSearch {
                Button("Use for this abbreviation", systemImage: "pin") {
                    model.prefer(item)
                }
            }
            if model.canSend(item) {
                Button("Send To", systemImage: "arrow.turn.up.right") {
                    _ = model.beginSend(item)
                }
            }
        }
    }

    private var emptyResults: some View {
        VStack(alignment: .leading, spacing: 9) {
            if model.sendTitle != nil {
                Text(model.navigationLoading ? "Loading destinations…" : "No matching destinations")
                    .font(.headline)
            } else if model.browsing {
                Text(model.hasQuery ? "No matching items" : model.browseAtRoot ? "Add a folder to get started" : "This folder is empty")
                    .font(.headline)
                if model.browseAtRoot && !model.hasQuery {
                    Button("Open settings") { showSettings = true }
                        .buttonStyle(.borderedProminent)
                }
            } else if model.source == .contacts && !model.contactsAllowed {
                Text("Enable Contacts search").font(.headline)
                Button("Allow Contacts access") { Task { await model.enableContacts() } }
                    .buttonStyle(.borderedProminent)
            } else if model.source == .reminders && !model.remindersAllowed {
                Text("Enable Reminders search").font(.headline)
                Button("Allow Reminders access") { Task { await model.enableReminders() } }
                    .buttonStyle(.borderedProminent)
            } else if model.source == .apps && !model.hasQuery {
                Text("No apps indexed").font(.headline)
                Button("Open settings") { showSettings = true }
                    .buttonStyle(.borderedProminent)
            } else if model.source == .drive && model.account == nil {
                Text("Connect Google Drive").font(.headline)
                Text(model.googleConfigured ? "Index file and folder names on this device."
                     : "Add your Google OAuth client in Xcode to connect.")
                    .foregroundStyle(.secondary)
                Button(model.googleConfigured ? "Connect Drive" : "Open settings") {
                    if model.googleConfigured {
                        Task { await model.connectDrive() }
                    } else {
                        showSettings = true
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.driveBusy)
            } else {
                Text(model.driveBusy && model.driveCount == 0 ? "Building your Drive index…"
                     : model.hasQuery ? "No matching items" : "No indexed items")
                    .font(.headline)
                if model.hasQuery {
                    Text("Try initials or another part of the name.").foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(16)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if let status = model.actionStatus {
                Text(status).foregroundStyle(accent).lineLimit(1)
            } else if model.isChoosingCopyFolder {
                Text("Choose Copy here to confirm").foregroundStyle(.secondary)
            } else if model.sendTitle != nil {
                Text("Apps, folders, and share actions").foregroundStyle(.secondary)
            } else if model.showExamples && model.account == nil && model.isGlobalSearch {
                Button("Connect Drive") { showSettings = true }
                    .buttonStyle(.plain)
                    .foregroundStyle(accent)
            } else if let message = model.driveMessage {
                Button("Drive needs attention") { showSettings = true }
                    .buttonStyle(.plain)
                    .help(message)
                    .foregroundStyle(.secondary)
            } else if model.account != nil {
                Text("\(model.driveCount.formatted()) Drive items")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            #if os(macOS)
            if model.sendTitle != nil {
                Text("↑↓ select  ·  ⏎ choose  ·  esc cancel").foregroundStyle(.secondary)
            } else if model.browsing {
                Text("← back  ·  → browse  ·  ⇥ send").foregroundStyle(.secondary)
            } else if let hotKeyLabel {
                Text(hotKeyLabel + "  ·  → browse  ·  ⇥ send").foregroundStyle(.secondary)
            }
            #endif
        }
        .font(.caption)
    }

    private func finishPreview() {
        scopedRoot?.stopAccessingSecurityScopedResource()
        scopedRoot = nil
        model.refocus()
    }

    private func escape() {
        if model.cancelSend() { return }
        if model.navigationLoading {
            _ = model.goBack()
        } else if model.hasQuery {
            model.query = ""
        } else if !model.goBack() {
            dismiss()
        }
    }

    private func open(_ item: SearchItem?) {
        guard let item, !opening, !model.navigationLoading else { return }
        if model.activateNavigationItem(item) { return }
        let currentQuery = model.query
        let query = model.isGlobalSearch ? currentQuery : ""
        let source = model.source
        switch item.source {
        case .sample:
            model.recordOpen(item, query: query, source: source)
            example = item
        case .calendar:
            guard let found = model.event(item) else {
                model.actionError = "This event is no longer available."
                Task { await model.reloadCalendar() }
                return
            }
            model.recordOpen(item, query: query, source: source)
            event = found
        case .contacts:
            guard let found = model.contact(item) else {
                model.actionError = "This contact is no longer available."
                Task { await model.reloadContacts() }
                return
            }
            model.recordOpen(item, query: query, source: source)
            person = found
        case .reminders:
            guard let found = model.reminder(item) else {
                model.actionError = "This reminder is no longer available."
                Task { await model.reloadReminders() }
                return
            }
            model.recordOpen(item, query: query, source: source)
            reminder = found
        case .apps:
            opening = true
            Task {
                defer { opening = false }
                if await ApplicationSource.open(item) {
                    model.recordOpen(item, query: query, source: source)
                    if model.query == currentQuery && model.source == source {
                        model.reset(refocusSearch: false)
                        dismiss()
                    }
                } else {
                    model.actionError = "Couldn’t launch \(item.title). Check that the app or shortcut is available on this device."
                }
            }
        case .files:
            opening = true
            Task {
                defer { opening = false }
                do {
                    let file = try await model.file(item)
                    let access = file.rootURL.startAccessingSecurityScopedResource()
                    guard FileManager.default.isReadableFile(atPath: file.fileURL.path) else {
                        if access { file.rootURL.stopAccessingSecurityScopedResource() }
                        throw CocoaError(.fileReadNoPermission)
                    }
                    if access { scopedRoot = file.rootURL }
                    previewURL = file.fileURL
                    model.recordOpen(item, query: query, source: source)
                } catch {
                    model.actionError = error.localizedDescription
                }
            }
        default:
            guard let url = item.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                model.actionError = "This item does not have an available link."
                return
            }
            opening = true
            openURL(url) { accepted in
                opening = false
                if accepted {
                    model.recordOpen(item, query: query, source: source)
                    if model.query == currentQuery && model.source == source {
                        if model.isGlobalSearch { model.reset(refocusSearch: false) }
                        dismiss()
                    }
                } else {
                    model.actionError = "The system could not open this link."
                }
            }
        }
    }

    private func contactSheet(_ contact: ContactDetail) -> some View {
        detailSheet(title: contact.name, symbol: "person.crop.circle") {
            if let organization = contact.organization {
                Text(organization).foregroundStyle(.secondary)
            }
            ForEach(contact.emails) { field in
                VStack(alignment: .leading, spacing: 4) {
                    Text(field.label).font(.caption).foregroundStyle(.secondary)
                    if let link = contactURL("mailto", value: field.value) {
                        Link(field.value, destination: link)
                            .accessibilityLabel("Email \(field.value)")
                    } else {
                        Text(field.value).textSelection(.enabled)
                    }
                }
            }
            ForEach(contact.phones) { field in
                VStack(alignment: .leading, spacing: 4) {
                    Text(field.label).font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        Text(field.value).textSelection(.enabled)
                        #if os(iOS)
                        if let link = contactURL("tel", value: field.value) {
                            Link("Call", destination: link)
                                .accessibilityLabel("Call \(field.value)")
                        }
                        #endif
                        if let link = contactURL("sms", value: field.value) {
                            Link("Message", destination: link)
                                .accessibilityLabel("Message \(field.value)")
                        }
                    }
                }
            }
            ForEach(contact.addresses) { field in
                VStack(alignment: .leading, spacing: 4) {
                    Text(field.label).font(.caption).foregroundStyle(.secondary)
                    Text(field.value).textSelection(.enabled)
                }
            }
        }
    }

    private func contactURL(_ scheme: String, value: String) -> URL? {
        let recipient: String
        if scheme == "mailto" {
            guard value.contains("@"), !value.contains(where: { $0.isWhitespace || ",;?#%".contains($0) }),
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
            recipient = value
        } else {
            let number = value.prefix { !",;xX#".contains($0) }
            let digits = number.utf8.filter { (48...57).contains($0) }
            guard digits.count >= 3 else { return nil }
            recipient = (value.hasPrefix("+") ? "+" : "") + String(decoding: digits, as: UTF8.self)
        }
        var parts = URLComponents()
        parts.scheme = scheme
        parts.path = recipient
        return parts.url
    }

    private func reminderSheet(_ reminder: AppleReminderDetail) -> some View {
        detailSheet(title: reminder.title, symbol: "checklist") {
            Text(reminder.list).foregroundStyle(.secondary)
            if let due = reminder.dueDate {
                Label(due.formatted(date: .abbreviated, time: reminder.isAllDay ? .omitted : .shortened),
                      systemImage: "calendar")
            }
            if reminder.priority > 0 {
                Label(reminder.priority <= 4 ? "High priority" : reminder.priority == 5 ? "Medium priority" : "Low priority",
                      systemImage: "flag")
            }
            if let notes = reminder.notes, !notes.isEmpty {
                Text(notes).textSelection(.enabled)
            }
            if let url = reminder.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                Link("Reminder link", destination: url)
            }
        }
    }

    private func detailSheet<Content: View>(
        title: String, symbol: String, @ViewBuilder content: () -> Content
    ) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    Label(title, systemImage: symbol).font(.title2.bold())
                    Spacer()
                    Button("Done") {
                        event = nil
                        person = nil
                        reminder = nil
                        example = nil
                    }
                }
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(24)
        }
        #if os(macOS)
        .frame(width: 470, height: 270)
        #endif
    }
}

#if os(macOS)
private struct MacFilePreview: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> NSView {
        guard let view = QLPreviewView(frame: .zero, style: .normal) else {
            return NSTextField(labelWithString: "Quick Look is unavailable.")
        }
        view.shouldCloseWithWindow = false
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? QLPreviewView, view.previewItem?.previewItemURL != url else { return }
        view.previewItem = url as NSURL
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        (nsView as? QLPreviewView)?.close()
    }
}
#endif
