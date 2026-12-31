#if os(iOS) || os(macOS)
import SwiftUI
import Combine
import UniformTypeIdentifiers

extension Notification.Name {
    static let keylineSnippetsChanged = Notification.Name("Keyline.snippetsChanged")
}

// The editor and clipboard use one writer for index.json. Always reload before
// an edit, preserving libraries made by the former standalone app.
private actor KeyboardWriter {
    static let shared = KeyboardWriter()

    func read(edit: ((inout Catalog) throws -> Void)? = nil) throws -> LibrarySnapshot {
        let snapshot = try LibrarySnapshot.read(edit: edit)
        if edit != nil {
            Task { @MainActor in NotificationCenter.default.post(name: .keylineSnippetsChanged, object: nil) }
        }
        return snapshot
    }

    func permanentItems() throws -> [Item] {
        let items = try Catalog.decode(Catalog.snapshot(at: Catalog.storeURL())).entries
        for item in items { _ = try item.validatedBody() }
        return items
    }

    func publish(_ texts: [String], expires: [Date], titles: [String]) throws {
        try KeyboardHistory(texts, expires: expires, titles: titles).publish(by: Catalog.storeURL())
    }
}

enum KeyboardBridge {
    // Samples and temporary clips are never replicated. A concurrent local edit
    // must be merged on a fresh snapshot rather than replaced by a stale pull.
    static func syncItems() async throws -> [Item] {
        try await KeyboardWriter.shared.permanentItems()
    }

    static func replaceItems(_ items: [Item], ifUnchanged baseline: [Item]) async throws {
        guard items != baseline else { return }
        _ = try await KeyboardWriter.shared.read { catalog in
            guard catalog.entries == baseline else { throw Catalog.EditError.missing }
            guard Set(items.map(\.id)).count == items.count, items.allSatisfy({
                $0.kind != .clip && $0.kind != .history && !$0.id.hasPrefix("saved-") && !$0.id.hasPrefix("history-")
            }) else { throw Catalog.EditError.invalid }
            catalog.entries = items
        }
    }

    static func saveSnippet(text: String, title: String, alias: String = "") async throws {
        guard Engine.validText(text) else { throw Engine.Problem.invalidClip }
        try await save(text: text, kind: .snippet, title: title, alias: alias)
    }

    static func saveLink(url: URL, title: String, isFile: Bool = false) async throws {
        try await save(text: url.absoluteString, kind: isFile ? .file : .link, title: title, alias: "")
    }

    private static func save(text: String, kind: Item.Kind, title: String, alias: String) async throws {
        _ = try await KeyboardWriter.shared.read { catalog in
            try catalog.addFromApp(text: text, kind: kind, title: title, alias: alias)
        }
    }

    static func replaceHistory(_ texts: [String], expires: [Date], titles: [String] = []) async throws {
        try await KeyboardWriter.shared.publish(texts, expires: expires, titles: titles)
    }
}

private struct SnippetExport: FileDocument {
    static let readableContentTypes = [UTType.json]
    let items: [Item]

    init(_ items: [Item]) { self.items = items }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw Engine.Problem.invalidCatalog }
        items = try Catalog.imported(bytes)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try JSONEncoder().encode(items))
    }
}

private final class Editor: ObservableObject, Identifiable {
    let id: String
    let replacing: Bool
    @Published var title: String
    @Published var alias: String
    @Published var kind: Item.Kind
    @Published var value: String
    @Published var pinned: Bool
    @Published var issue: String?

    init(_ source: Item? = nil, sample: Bool = false) {
        replacing = source != nil && !sample
        id = replacing ? source!.id : UUID().uuidString
        title = source?.title ?? ""
        alias = source?.alias ?? ""
        kind = source?.kind ?? .snippet
        value = source?.value ?? ""
        pinned = source?.isPinned ?? false
    }

    var item: Item {
        Item(id: id, kind: kind, title: title.trimmingCharacters(in: .whitespacesAndNewlines),
             alias: alias.trimmingCharacters(in: .whitespacesAndNewlines),
             value: value, pinned: pinned ? true : nil)
    }

    func sharesAlias(with entries: [Item]) -> Bool {
        let candidate = item.alias
        return !candidate.isEmpty && entries.contains {
            $0.id != id && $0.alias.localizedCaseInsensitiveCompare(candidate) == .orderedSame
        }
    }

    var invalid: String? {
        if item.title.isEmpty || value.isEmpty { return "Add a title and a value to save." }
        if item.title.utf8.count > 256 { return "Shorten the title to 256 bytes." }
        if item.alias.utf8.count > 64 { return "Shorten the alias to 64 bytes." }
        if !Engine.validText(value) { return "Use 1–2,048 bytes of visible text." }
        if (try? item.validatedBody()) == nil { return "Enter an HTTPS link without spaces or credentials." }
        return nil
    }
}

// File reads, JSON parsing and indexing stay off the main thread. Only one edit
// can run at a time. A failed write leaves the on-screen library unchanged.
private struct LibrarySnapshot {
    var catalog: Catalog
    var index: Engine

    static func read(edit: ((inout Catalog) throws -> Void)? = nil) throws -> Self {
        let location = try Catalog.storeURL()
        var catalog = try Catalog.decode(Catalog.snapshot(at: location))
        let previousCount = catalog.clips.count
        catalog.removeExpired()
        try edit?(&catalog)
        let entries: [Item]
        if catalog.entries.isEmpty {
            guard let url = Bundle.main.url(forResource: "fixtures", withExtension: "json") else {
                throw Engine.Problem.invalidCatalog
            }
            entries = try JSONDecoder().decode([Item].self, from: Data(contentsOf: url)).filter { $0.kind != .clip }
        } else { entries = catalog.entries }
        let index = try Engine(items: entries)
        if edit != nil || catalog.clips.count != previousCount { try catalog.write(to: location) }
        return Self(catalog: catalog, index: index)
    }
}

@MainActor
private final class LibraryState: ObservableObject {
    @Published var tab = 0
    @Published private(set) var library = Catalog()
    @Published private(set) var index: Engine?
    @Published private(set) var busy = false
    @Published var editor: Editor?
    @Published var search = ""
    @Published var draft = ""
    @Published var preview = ""
    @Published var picking = false
    @Published var exporting = false
    @Published var pending: [Item] = []
    @Published var notice: String?
    @Published var confirmingImport = false
    @Published var confirmingErase = false
    @Published var confirmingClips = false
    @Published var deleting: Item?

    var samples: Bool { library.entries.isEmpty }
    var ready: Bool { index != nil && !busy }
    var rows: [Item] {
        guard var index else { return [] }
        index.type(search)
        return index.results(limit: Catalog.entryLimit)
    }

    func load() {
        guard !busy else { return }
        busy = true
        Task {
            do {
                let next = try await KeyboardWriter.shared.read()
                library = next.catalog
                index = next.index
            } catch {
                library = Catalog()
                index = nil
                notice = "Couldn’t read the local library. Unlock your device and retry. No items were replaced."
            }
            busy = false
        }
    }

    func update(_ edit: @escaping (inout Catalog) throws -> Void, didSave: @escaping () -> Void = {}) {
        guard ready else { return }
        busy = true
        Task {
            do {
                let next = try await KeyboardWriter.shared.read(edit: edit)
                library = next.catalog
                index = next.index
                didSave()
            } catch {
                library.removeExpired()
                let message = "Couldn’t save changes. Check storage and the limits of 5,000 items and 4 MB."
                if let editor { editor.issue = message } else { notice = message }
            }
            busy = false
        }
    }

    func readImport(_ file: URL) {
        guard ready else { return }
        busy = true
        Task {
            do {
                pending = try await Task.detached(priority: .userInitiated) {
                    let scoped = file.startAccessingSecurityScopedResource()
                    defer { if scoped { file.stopAccessingSecurityScopedResource() } }
                    return try Catalog.imported(Catalog.readLimited(file, limit: Catalog.byteLimit))
                }.value
                confirmingImport = true
            } catch {
                notice = "No items changed. Check the JSON format, HTTPS links and limits of 5,000 items and 4 MB."
            }
            busy = false
        }
    }
}

struct KeyboardLibraryView: View {
    @Environment(\.scenePhase) private var phase
    @StateObject private var state = LibraryState()

    var body: some View {
        TabView(selection: $state.tab) {
            LibraryList(state: state)
                .tabItem { Label("Library", systemImage: "text.book.closed") }.tag(0)
            ClipsView(state: state)
                .tabItem { Label("Clips", systemImage: "paperclip") }.tag(1)
            SetupView(state: state)
                .tabItem { Label("Set up", systemImage: "keyboard") }.tag(2)
        }
        .alert("Keyline Keyboard", isPresented: Binding(get: { state.notice != nil }, set: { if !$0 { state.notice = nil } })) {
            Button("OK") { state.notice = nil }
        } message: { Text(state.notice ?? "") }
        .overlay { if phase != .active { Rectangle().fill(.background).ignoresSafeArea() } }
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 440)
        .formStyle(.grouped)
        #endif
        .onAppear { state.load() }
        .onReceive(NotificationCenter.default.publisher(for: .keylineSnippetsChanged)) { _ in
            state.load()
        }
        .onChange(of: phase) { _, value in
            if value == .active, !state.picking, !state.exporting, state.editor == nil { state.load() }
            if value == .background { state.preview = ""; state.draft = ""; state.search = "" }
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { now in
            if phase == .active, state.ready, !state.picking, !state.confirmingImport, state.library.clips.contains(where: { $0.expires <= now }) { state.load() }
        }
    }
}

private struct LibraryList: View {
    @ObservedObject var state: LibraryState
    var body: some View {
        NavigationStack {
            List {
                if state.index == nil {
                    if state.busy { ProgressView("Loading library") }
                    else { Button("Retry loading library") { state.load() } }
                } else {
                    if state.search.isEmpty && state.samples {
                        Section {
                            Button { state.tab = 2 } label: {
                                HStack(spacing: 14) {
                                    Image(systemName: "keyboard").font(.title)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("Set up Keyline").font(.headline)
                                        Text("Add an alias for instant lookup.").font(.subheadline).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.caption.bold())
                                }.padding(.vertical, 6)
                            }
                            Button { state.editor = Editor() } label: { Label("Add your first item", systemImage: "plus") }
                            Button { state.picking = true } label: { Label("Import JSON from Files", systemImage: "square.and.arrow.down") }
                        }
                        .disabled(!state.ready)
                    }
                    entries
                }
            }
            .navigationTitle("Keyboard library")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            #if os(iOS)
            .searchable(text: $state.search, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Title, alias, text or URL")
            #else
            .searchable(text: $state.search, prompt: "Title, alias, text or URL")
            #endif
            .onChange(of: state.search) { _, text in
                if text.count > 64 { state.search = String(text.prefix(64)) }
            }
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { KeyboardDoneButton() }
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button { state.picking = true } label: { Label("Import JSON from Files", systemImage: "square.and.arrow.down") }
                        Button { state.tab = 2 } label: { Label("Setup and formats", systemImage: "questionmark.circle") }
                        if !state.samples {
                            Button { state.exporting = true } label: { Label("Export snippets and links", systemImage: "square.and.arrow.up") }
                            Button(role: .destructive) { state.confirmingErase = true } label: { Label("Erase library", systemImage: "trash") }
                        }
                    } label: { Label("Library options", systemImage: "ellipsis.circle") }
                    .disabled(!state.ready)
                }
                ToolbarItem(placement: .primaryAction) {
                    if state.busy { ProgressView() }
                    else {
                        Button { state.editor = Editor() } label: { Label("Add item", systemImage: "plus") }
                            .disabled(!state.ready)
                    }
                }
            }
            .sheet(item: $state.editor) { editor in ItemForm(state: state, draft: editor) }
            .fileExporter(isPresented: $state.exporting, document: SnippetExport(state.library.entries),
                          contentType: .json, defaultFilename: "Keyline-Snippets") { result in
                if case .failure = result { state.notice = "Couldn’t export your keyboard library. Your items are unchanged." }
            }
            .fileImporter(isPresented: $state.picking, allowedContentTypes: [.json]) { result in
                do { state.readImport(try result.get()) }
                catch { state.notice = "Couldn’t open that file. No items changed." }
            }
            .confirmationDialog("Replace the library with \(state.pending.count) items? Existing items and pins will be removed. Saved clips stay.",
                                isPresented: $state.confirmingImport, titleVisibility: .visible) {
                Button("Import \(state.pending.count) items", role: .destructive) {
                    let items = state.pending
                    state.pending = []
                    if !items.isEmpty { state.update({ $0.entries = items }) { state.search = "" } }
                }
                Button("Cancel", role: .cancel) { state.pending = [] }
            }
            .confirmationDialog("Delete all \(state.library.entries.count) items and restore samples? Saved clips stay.",
                                isPresented: $state.confirmingErase, titleVisibility: .visible) {
                Button("Erase library", role: .destructive) { state.update({ $0.entries = [] }) { state.search = "" } }
            }
            .confirmationDialog("Delete \(state.deleting?.title ?? "item")?",
                                isPresented: Binding(get: { state.deleting != nil }, set: { if !$0 { state.deleting = nil } }),
                                titleVisibility: .visible, presenting: state.deleting) { item in
                Button("Delete", role: .destructive) { state.update { $0.entries.removeAll { $0.id == item.id } } }
            }
        }
    }

    private var entries: some View {
        let rows = state.rows
        return Section {
            if rows.isEmpty {
                Text("No matches. Try a shorter search.").foregroundStyle(.secondary)
            }
            ForEach(rows) { item in
                Button { state.editor = Editor(item, sample: state.samples) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: item.kind.symbol)
                            .foregroundStyle(.tint).frame(width: 24)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(item.title).font(.headline).lineLimit(1)
                                if !item.alias.isEmpty && item.alias != item.title {
                                    Text(item.alias).font(.subheadline.monospaced()).lineLimit(1).foregroundStyle(.tint)
                                }
                            }
                            Text(item.preview).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer(minLength: 0)
                        if item.isPinned { Image(systemName: "pin.fill").foregroundStyle(.orange).accessibilityLabel("Pinned") }
                    }
                    .padding(.vertical, 3)
                    .contentShape(Rectangle())
                    .privacySensitive()
                }
                .buttonStyle(.plain)
                .accessibilityHint(state.samples ? "Use as a template" : "Edit item")
                .swipeActions(edge: .leading) {
                    if !state.samples {
                        Button { state.update { try $0.togglePin(item.id) } } label: {
                            Label(item.isPinned ? "Unpin" : "Pin", systemImage: item.isPinned ? "pin.slash" : "pin.fill")
                        }.tint(.orange)
                    }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    if !state.samples {
                        Button(role: .destructive) { state.deleting = item } label: { Label("Delete", systemImage: "trash") }
                    }
                }
            }
        } header: {
            Text("\(state.samples ? "Samples" : "Your items") · \(rows.count)")
        } footer: {
            Text(state.samples ? "Tap a sample to make your own. Adding or importing items hides the samples."
                 : "Tap to edit. Swipe right to pin or left to delete. Pinned items appear first within each match level.")
        }
        .disabled(!state.ready)
    }
}

private struct ItemForm: View {
    @Environment(\.scenePhase) private var phase
    @ObservedObject var state: LibraryState
    @ObservedObject var draft: Editor

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Kind", selection: $draft.kind) {
                        Text("Snippet").tag(Item.Kind.snippet)
                        Text("Link").tag(Item.Kind.link)
                        Text("File").tag(Item.Kind.file)
                    }.pickerStyle(.segmented)
                    TextField("Title", text: $draft.title).accessibilityLabel("Title")
                    TextField("Short alias (optional)", text: $draft.alias)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .accessibilityLabel("Short alias, optional")
                    Toggle(isOn: $draft.pinned) { Label("Pin near the top", systemImage: "pin") }
                } footer: {
                    Text("Pick a short alias you can type on a QWERTY keyboard, such as qr.")
                }
                Section {
                    TextField(draft.kind == .snippet ? "Text to insert" : "https://example.com/", text: $draft.value, axis: .vertical)
                        #if os(iOS)
                        .keyboardType(draft.kind == .snippet ? .default : .URL)
                        #endif
                        .lineLimit(3...10)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        #endif
                        .privacySensitive()
                } header: {
                    Text(draft.kind == .snippet ? "Snippet" : "HTTPS address")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("\(draft.value.utf8.count) / 2,048 bytes").monospacedDigit()
                        if let issue = draft.invalid { Text(issue) }
                        if draft.sharesAlias(with: state.library.entries) {
                            Text("Another item uses this alias. Both will be searchable.")
                        }
                        Text(draft.kind == .snippet ? "Anyone using this keyboard can see the text. Avoid passwords and personal secrets." :
                            "Paste a sharing link. Keyline inserts the address and leaves file permissions unchanged.")
                    }
                }
                if let issue = draft.issue { Text(issue).foregroundStyle(.red) }
            }
            .disabled(state.busy)
            .navigationTitle(draft.replacing ? "Edit item" : "New item")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .interactiveDismissDisabled(state.busy)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { state.editor = nil }.disabled(state.busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let item = draft.item
                        let replacing = draft.replacing
                        state.update({ try $0.upsert(item, replacing: replacing) }) {
                            state.editor = nil
                            state.search = ""
                        }
                    }.disabled(!state.ready || draft.invalid != nil)
                }
            }
        }
        .overlay { if phase != .active { Rectangle().fill(.background).ignoresSafeArea() } }
    }
}

private struct KeyboardDoneButton: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View { Button("Done") { dismiss() } }
}

private struct ClipsView: View {
    @ObservedObject var state: LibraryState
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        PasteButton(payloadType: String.self) { values in
                            if let first = values.first { state.preview = first }
                        }
                        Spacer()
                        Button("Discard") { state.preview = "" }.buttonStyle(.borderless).disabled(state.preview.isEmpty)
                    }
                    TextField("Paste or type text to save", text: $state.preview, axis: .vertical)
                        .lineLimit(2...6)
                        .autocorrectionDisabled()
                        .privacySensitive()
                    Button {
                        let text = state.preview
                        state.update({ try $0.save(text) }) { state.preview = "" }
                    } label: { Label("Save for 10 minutes", systemImage: "timer") }
                    .disabled(!state.ready || !Engine.validText(state.preview))
                } footer: {
                    Text("\(state.preview.utf8.count) / 2,048 bytes. Your draft clears when you leave the app. These clips expire separately from clipboard history.")
                }.disabled(state.busy)
                Section {
                    if state.library.clips.isEmpty { Text("No saved clips").foregroundStyle(.secondary) }
                    ForEach(state.library.clips) { clip in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(clip.value).lineLimit(3).privacySensitive()
                                Text(clip.expires, style: .timer).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                state.update { $0.clips.removeAll { $0.id == clip.id } }
                            } label: { Label("Delete saved clip", systemImage: "trash").labelStyle(.iconOnly).frame(width: 44, height: 44) }
                            .buttonStyle(.borderless)
                        }
                    }
                    if !state.library.clips.isEmpty {
                        Button("Clear saved clips", role: .destructive) { state.confirmingClips = true }
                    }
                } header: {
                    Text("Saved clips · \(state.library.clips.count)/20")
                } footer: {
                    Text("Clip + on the keyboard saves selected text separately in memory for up to 10 minutes. Use the keyboard trash buttons to remove those clips.")
                }.disabled(!state.ready)
            }
            .navigationTitle("Clips")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { KeyboardDoneButton() } }
            .scrollDismissesKeyboard(.interactively)
            .confirmationDialog("Delete all saved clips?", isPresented: $state.confirmingClips, titleVisibility: .visible) {
                Button("Clear saved clips", role: .destructive) { state.update { $0.clips = [] } }
            }
        }
    }
}

private struct SetupView: View {
    @ObservedObject var state: LibraryState
    var body: some View {
        NavigationStack {
            Form {
                #if os(macOS)
                Section("Using snippets") {
                    Text("Give each snippet a short alias. Type it in Keyline’s search field, then press Return to copy. Use Command-K for actions.")
                    Text("Open Clipboard History to organize your clips and build a paste queue.")
                }
                #else
                Section {
                    Label("Open Settings → General → Keyboard → Keyboards.", systemImage: "1.circle")
                    Label("Tap Add New Keyboard, then choose Keyline.", systemImage: "2.circle")
                    Label("Tap the field below. Hold the globe and choose Keyline.", systemImage: "3.circle")
                } footer: {
                    Text("Leave Full Access off. Keyline searches a local copy on this phone.")
                }
                Section {
                    TextField("Practice here", text: $state.draft, axis: .vertical)
                        .lineLimit(2...5).autocorrectionDisabled().privacySensitive()
                    Button("Clear practice text") { state.draft = "" }.disabled(state.draft.isEmpty)
                } header: { Text("Try an insertion") }
                footer: {
                    Text(state.samples ? "Type qr in Keyline. Tap Quick reply to insert the sample here. Switch back with the globe." :
                            "Type an alias or part of a title in Keyline. Tap a result to insert it here. Switch back with the globe.")
                }
                #endif
                Section("Using Keyline") {
                    #if os(iOS)
                    DisclosureGroup("Search and edit a draft") {
                        Text("Results scroll. Tap the filter icon for files, links, snippets or clips. Tap 123 for digits and punctuation. Hold backspace to erase only your search. The arrows move the host cursor. Date inserts today as YYYY-MM-DD.")
                    }
                    DisclosureGroup("Use clipboard history") {
                        Text("Turn on keyboard sharing in Clipboard History. Tap the filter on the keyboard, then History. Keyline includes up to 100 recent text items, each up to 2,048 bytes. Images and longer text stay in the app.")
                    }
                    #endif
                    DisclosureGroup("Use a Drive link") {
                        Text("In Drive, copy a file’s sharing link. Tap + in Library, choose File, set a title and paste the link. In Mail, Messages or Slack, use the alias to insert it. Check recipient access in Drive.")
                    }
                    DisclosureGroup("Import a JSON library") {
                        Text("Open Library → More (…) → Import JSON from Files. Review the count before replacing your items. Editing the original file won’t update the imported copy.")
                        Text(#"{"qr":"Thanks for checking."}"#).font(.caption.monospaced()).textSelection(.enabled)
                        Text(#"[{"title":"Guide","alias":"gd","url":"https://example.invalid/guide"}]"#).font(.caption.monospaced()).textSelection(.enabled)
                        Text("Use up to 5,000 items and 4 MB. Files and links require HTTPS.")
                    }
                    #if os(iOS)
                    DisclosureGroup("Moving from Keyline Keyboard") {
                        Text("Keep the old app installed until you see your snippets and pins here. Keyline uses the same library on this device. Choose Export snippets and links in the Library menu to save a copy. Then switch to the keyboard supplied by Keyline.")
                    }
                    DisclosureGroup("Troubleshoot") {
                        Text("Some apps block custom keyboards. Password and certain phone fields use the system keyboard. If you see Samples only, unlock your phone, open Keyline, then switch keyboards again.")
                    }
                    #endif
                }
            }
            .navigationTitle("Set up")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar { ToolbarItem(placement: .cancellationAction) { KeyboardDoneButton() } }
            .scrollDismissesKeyboard(.interactively)
        }
    }
}

#endif
