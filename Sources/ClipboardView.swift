import SwiftUI
import UniformTypeIdentifiers
import ImageIO
#if os(iOS)
import AVFoundation
import Vision
import VisionKit
#else
import AppKit
#endif

enum ClipboardRoute: String, Identifiable {
    case history, search, newText, scan, keyboard
    var id: String { rawValue }
}

private extension ClipKind {
    var label: String {
        switch self {
        case .text: "Text"
        case .link: "Link"
        case .file: "File"
        case .richText: "Rich text"
        case .image: "Image"
        }
    }

    var symbol: String {
        switch self {
        case .text: "text.alignleft"
        case .link: "link"
        case .file: "doc"
        case .richText: "textformat"
        case .image: "photo"
        }
    }

    var tint: Color {
        switch self {
        case .text: .teal
        case .link: .blue
        case .file: .orange
        case .richText: .indigo
        case .image: .purple
        }
    }
}

private struct ClipSearch: Equatable {
    let terms: [String]
    let revision: Int

    func matches(in clips: [HistoryClip]) async -> Set<UUID> {
        let job = Task.detached(priority: .userInitiated) { () -> Set<UUID> in
            var ids = Set<UUID>()
            for clip in clips {
                guard !Task.isCancelled else { return [] }
                if clip.matches(terms) { ids.insert(clip.id) }
            }
            return ids
        }
        return await withTaskCancellationHandler { await job.value } onCancel: { job.cancel() }
    }
}

private enum ClipShelf: Equatable { case all, pinned, board(String) }
private enum ClipSheet: Identifiable {
    case newText, settings, keyboard, preview(UUID), edit(HistoryClip)
    var id: String {
        switch self {
        case .newText: return "newText"
        case .settings: return "settings"
        case .keyboard: return "keyboard"
        case .preview(let id): return "preview-" + id.uuidString
        case .edit(let clip): return "edit-" + clip.id.uuidString
        }
    }
}

struct ClipboardView: View {
    let route: ClipboardRoute
    @ObservedObject private var store = ClipStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var phase
    @FocusState private var searching: Bool
    @State private var query = ""
    @State private var revision = 0
    @State private var completedSearch: ClipSearch?
    @State private var matches = Set<UUID>()
    @State private var copyAfterSearch: ClipSearch?
    @State private var shelf = ClipShelf.all
    @State private var type: ClipKind?
    @State private var source: String?
    @State private var shown: ClipSheet?
    @State private var focusedID: UUID?
    @State private var selecting = false
    @State private var selected: [UUID] = []
    @State private var newBoardFor: UUID?
    @State private var deleting: HistoryClip?
    @State private var notice: String?
    @State private var launched = false
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var scanning = false
    #endif

    private var tint: Color {
        scheme == .dark ? Color(red: 0.52, green: 0.85, blue: 0.80) : Color(red: 0.09, green: 0.39, blue: 0.38)
    }

    private var compactSearch: Bool {
        #if os(iOS)
        verticalSizeClass == .compact && searching
        #else
        false
        #endif
    }

    private var search: ClipSearch {
        ClipSearch(terms: query.split(whereSeparator: \.isWhitespace).map(String.init), revision: revision)
    }
    private var waiting: Bool { !search.terms.isEmpty && search != completedSearch }

    private var rows: [HistoryClip] {
        let filtering = !search.terms.isEmpty
        guard !waiting else { return [] }
        return store.results("").filter { clip in
            if filtering && !matches.contains(clip.id) { return false }
            if let type, clip.kind != type { return false }
            if let source, clip.source != source { return false }
            switch shelf {
            case .all: return true
            case .pinned: return clip.pinned
            case .board(let name): return clip.board == name
            }
        }
    }

    var body: some View {
        content(rows)
            .tint(tint)
            .sheet(item: $shown) { sheet in
                switch sheet {
                case .newText: ClipEditor(clip: nil, saved: resetFilters)
                case .settings: ClipPreferences()
                case .keyboard:
                    KeyboardLibraryView()
                case .preview(let id): ClipPreview(id: id)
                case .edit(let clip): ClipEditor(clip: clip)
                }
            }
            .modifier(ClipBoardPrompt(id: $newBoardFor))
            .alert("Delete this item?", isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }
            ), presenting: deleting) { clip in
                Button("Cancel", role: .cancel) {}
                Button("Delete Item", role: .destructive) { store.delete(clip) }
            } message: { clip in Text(verbatim: clip.title) }
            #if os(iOS)
            .fullScreenCover(isPresented: $scanning) { ClipScanner(saved: resetFilters) }
            .overlay { if phase != .active { Color(uiColor: .systemBackground).ignoresSafeArea() } }
            #else
            .frame(minWidth: 680, idealWidth: 780, minHeight: 460, idealHeight: 600)
            #endif
            .task {
                guard !launched else { return }
                launched = true
                switch route {
                case .newText: shown = .newText
                case .search: searching = true
                case .scan:
                    #if os(iOS)
                    startScan()
                    #endif
                case .keyboard:
                    shown = .keyboard
                case .history:
                    #if os(macOS)
                    searching = true
                    #endif
                }
            }
            .onChange(of: store.boards) { _, boards in
                if case .board(let name) = shelf, !boards.contains(name) { shelf = .all }
            }
            .onChange(of: store.clips.map(\.id)) { _, ids in
                let live = Set(ids)
                selected.removeAll { !live.contains($0) }
            }
            .onReceive(store.$clips.dropFirst()) { _ in revision &+= 1 }
            .onChange(of: query) { _, _ in focusedID = nil }
            .task(id: search) {
                let request = search
                if copyAfterSearch != request { copyAfterSearch = nil }
                guard !request.terms.isEmpty else { return }
                let snapshot = store.clips
                if snapshot.reduce(0, { $0 + $1.text.utf8.count }) > 1_000_000 {
                    do { try await Task.sleep(for: .milliseconds(75)) } catch { return }
                }
                let result = await request.matches(in: snapshot)
                guard !Task.isCancelled, request == search else { return }
                matches = result
                completedSearch = request
                if copyAfterSearch == request, let first = rows.first { copy(first) }
                copyAfterSearch = nil
            }
            .task(id: notice) {
                guard notice != nil else { return }
                do { try await Task.sleep(for: .seconds(1.6)) } catch { return }
                notice = nil
            }
    }

    private func content(_ clips: [HistoryClip]) -> some View {
        let current = clips.first(where: { $0.id == focusedID }) ?? clips.first
        return VStack(spacing: 0) {
            if !compactSearch { header }
            searchBar
            if !compactSearch { shelves }
            Divider()
            if let message = store.errorMessage {
                HStack {
                    Text(message).font(.callout).foregroundStyle(.red)
                    Spacer()
                    Button("Dismiss") { store.errorMessage = nil }
                }.padding(12)
            }
            HStack(spacing: 0) {
                if waiting { ProgressView("Searching…") }
                else if clips.isEmpty { emptyState } else {
                    clipList(clips, current: current?.id)
                    #if os(macOS)
                    if let current, !selecting {
                        Divider()
                        ClipPreview(id: current.id, editInParent: { shown = .edit($0) }).id(current.id)
                            .frame(minWidth: 300, maxWidth: .infinity)
                    }
                    #endif
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(alignment: .bottom) {
                if let notice {
                    Text(notice).font(.callout.weight(.medium))
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .background(.regularMaterial, in: Capsule()).shadow(radius: 2, y: 1)
                        .padding(.bottom, 10).allowsHitTesting(false)
                        .accessibilityAddTraits(.isStaticText)
                }
            }
            Divider()
            if selecting { selectionBar } else {
                if !compactSearch {
                    if !store.queue.isEmpty { queueBar }
                    bottomBar
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 16) {
            Text(selecting ? "\(selected.count) selected" : "Clipboard")
                .font(.title2.bold()).lineLimit(1).minimumScaleFactor(0.75)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if selecting {
                Button("Cancel") { endSelection() }.keyboardShortcut(.cancelAction)
            } else {
                Button { shown = .newText } label: {
                    Label("New Text Item", systemImage: "plus").labelStyle(.iconOnly)
                }
                .frame(minWidth: 32, minHeight: 40).help("New Text Item").keyboardShortcut("n", modifiers: .command)
                .accessibilityIdentifier("clipboard-new")
                Menu {
                    Button("Select Items", systemImage: "checkmark.circle") { selecting = true }
                        .disabled(store.clips.isEmpty)
                    Button("Clipboard Settings", systemImage: "gearshape") { shown = .settings }
                    Button("Snippet Library", systemImage: "text.book.closed") { shown = .keyboard }
                    #if os(iOS)
                    Button("Scan Document", systemImage: "doc.viewfinder", action: startScan)
                    #endif
                } label: {
                    Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }.menuStyle(.borderlessButton).fixedSize()
                Button("Done") { dismiss() }.fontWeight(.semibold).keyboardShortcut(.cancelAction)
            }
        }
        .padding(.horizontal, 18).frame(minHeight: 54).padding(.vertical, 2)
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Button { searching = true } label: {
                    Label("Search clipboard", systemImage: "magnifyingglass").labelStyle(.iconOnly)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .keyboardShortcut("f", modifiers: .command)
                TextField("Search clipboard", text: $query)
                    .textFieldStyle(.plain).focused($searching)
                    .autocorrectionDisabled().accessibilityIdentifier("clipboard-search")
                    #if os(iOS)
                    .textInputAutocapitalization(.never).submitLabel(.search)
                    #else
                    .onKeyPress(.upArrow) { moveSelection(-1) }
                    .onKeyPress(.downArrow) { moveSelection(1) }
                    .onSubmit {
                        guard !selecting else { return }
                        if waiting { copyAfterSearch = search }
                        else if let clip = rows.first(where: { $0.id == focusedID }) ?? rows.first { copy(clip) }
                    }
                    #endif
                if !query.isEmpty {
                    Button { query = ""; searching = true } label: {
                        Label("Clear search", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12).frame(minHeight: 40)
            .background(.primary.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
            if compactSearch { Button("Done") { searching = false } }
            Menu {
                Picker("Type", selection: $type) {
                    Text("All Types").tag(nil as ClipKind?)
                    ForEach(ClipKind.allCases, id: \.self) {
                        Label($0.label, systemImage: $0.symbol).tag(Optional($0))
                    }
                }
                let sources = Set(store.clips.compactMap(\.source)).sorted()
                if !sources.isEmpty {
                    Picker("Source", selection: $source) {
                        Text("All Sources").tag(nil as String?)
                        ForEach(sources, id: \.self) { Text($0).tag(Optional($0)) }
                    }.pickerStyle(.menu)
                }
                Divider()
                Button("Reset Filters", action: resetFilters)
            } label: {
                Label("Filter clipboard", systemImage: type == nil && source == nil
                      ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    .font(.title3).labelStyle(.iconOnly).frame(minWidth: 36, minHeight: 40)
            }.menuStyle(.borderlessButton).fixedSize()
        }.padding(.horizontal, 16)
    }

    private var shelves: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                shelfButton(.all, "History", "clock")
                shelfButton(.pinned, "Pinned", "pin")
                ForEach(store.boards, id: \.self) { name in
                    shelfButton(.board(name), name, "rectangle.stack")
                }
                if let type {
                    Button { self.type = nil } label: { Label(type.label, systemImage: "xmark.circle") }
                }
                if let source {
                    Button { self.source = nil } label: { Label(source, systemImage: "xmark.circle") }
                }
            }.padding(.horizontal, 16).padding(.vertical, 9)
        }.fixedSize(horizontal: false, vertical: true)
    }

    private func shelfButton(_ value: ClipShelf, _ title: String, _ symbol: String) -> some View {
        Button { shelf = value } label: {
            Label(title, systemImage: symbol).font(.subheadline.weight(.medium)).lineLimit(1)
                .padding(.vertical, 7).padding(.horizontal, 12)
                .foregroundStyle(shelf == value ? tint : Color.secondary)
                .background(shelf == value ? tint.opacity(0.14) : .clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(shelf == value ? .isSelected : [])
    }

    @ViewBuilder private var emptyState: some View {
        if !query.isEmpty || type != nil || source != nil {
            ContentUnavailableView {
                Label("No matching items", systemImage: "magnifyingglass")
            } actions: { Button("Clear Filters", action: resetFilters) }
        } else if shelf == .pinned {
            ContentUnavailableView("No pins yet", systemImage: "pin",
                                   description: Text("Pin an item in History to keep it here."))
        } else {
            ContentUnavailableView {
                Label("Clipboard History", systemImage: "doc.on.clipboard")
            } description: {
                #if os(iOS)
                Text("Use Paste to save a copy here, scan a page or add text with +.")
                #else
                Text(store.monitoring ? "Copy text, links, files or images to see them here." :
                    "Save the current clipboard or turn on automatic capture in Clipboard Settings.")
                #endif
            } actions: {
                #if os(macOS)
                if !store.monitoring { Button("Clipboard Settings") { shown = .settings } }
                #endif
            }
        }
    }

    #if os(macOS)
    private func moveSelection(_ step: Int) -> KeyPress.Result {
        let clips = rows
        guard !selecting, !clips.isEmpty else { return .ignored }
        let index = clips.firstIndex { $0.id == focusedID } ?? 0
        focusedID = clips[min(clips.count - 1, max(index + step, 0))].id
        return .handled
    }
    #endif

    private func clipList(_ clips: [HistoryClip], current: UUID?) -> some View {
        ScrollViewReader { scroll in
            listContents(clips, current: current)
                .onChange(of: focusedID) { _, id in
                    if let id { scroll.scrollTo(id) }
                }
                .onChange(of: shelf) { _, _ in
                    if let id = clips.first?.id { scroll.scrollTo(id, anchor: .top) }
                }
        }
    }

    private func listContents(_ clips: [HistoryClip], current: UUID?) -> some View {
        List {
            ForEach(clips) { clip in
                HStack(spacing: 6) {
                    Button {
                        if selecting { toggleSelection(clip.id) }
                        else {
                            #if os(macOS)
                            focusedID = clip.id
                            #else
                            shown = .preview(clip.id)
                            #endif
                        }
                    } label: {
                        ClipRow(clip: clip, selecting: selecting, order: selected.firstIndex(of: clip.id),
                                queued: store.queue.contains(clip.id))
                    }.buttonStyle(.plain)
                    if !selecting {
                        Button { copy(clip) } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                                .labelStyle(.iconOnly).frame(minWidth: 40, minHeight: 44)
                                .contentShape(Rectangle())
                        }.buttonStyle(.borderless).help("Copy").accessibilityLabel("Copy \(clip.title)")
                    }
                }
                .id(clip.id)
                .onDrag { clip.dragItem() }
                .contextMenu {
                    Button("Copy", systemImage: "doc.on.doc") { copy(clip) }
                    if !clip.text.isEmpty {
                        Button("Copy as Plain Text", systemImage: "textformat") { copy(clip, plain: true) }
                    }
                    Button("Edit", systemImage: "pencil") { shown = .edit(clip) }
                    ClipOrganizeActions(clip: clip, newBoardFor: $newBoardFor)
                    Button("Delete", systemImage: "trash", role: .destructive) { deleting = clip }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button("Delete", systemImage: "trash", role: .destructive) { deleting = clip }
                }
                .swipeActions(edge: .leading) {
                    Button(clip.pinned ? "Unpin" : "Pin", systemImage: clip.pinned ? "pin.slash" : "pin") {
                        store.togglePin(clip)
                    }.tint(.orange)
                }
                #if os(macOS)
                .listRowBackground(current == clip.id && !selecting ? tint.opacity(0.14) : Color.clear)
                #endif
            }
        }
        .listStyle(.plain)
        .scrollDismissesKeyboard(.interactively)
        .accessibilityIdentifier("clipboard-list")
        #if os(macOS)
        .frame(minWidth: 320, maxWidth: .infinity)
        #endif
    }

    private var bottomBar: some View {
        HStack(spacing: 14) {
            #if os(iOS)
            PasteButton(supportedContentTypes: [.image, .rtf, .text, .url]) { providers in
                resetFilters()
                store.paste(providers)
            }
            .accessibilityHint("Add the current clipboard to history")
            Spacer()
            Button { startScan() } label: { Label("Scan", systemImage: "doc.viewfinder") }
            Spacer()
            Button { shown = .keyboard } label: { Label("Keyboard", systemImage: "keyboard") }
            #else
            Button("Save Clipboard", systemImage: "clipboard") {
                if store.capture() { resetFilters(); announce("Saved to history") }
            }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            Spacer()
            Button("Snippets", systemImage: "text.book.closed") { shown = .keyboard }
            if store.monitoring {
                Button("Pause Capture", systemImage: "pause.circle") { store.monitoring = false }
            } else {
                Button("Capture Off", systemImage: "pause.circle") { shown = .settings }
            }
            Button { shown = .settings } label: { Label("Settings", systemImage: "gearshape").labelStyle(.iconOnly) }
            #endif
        }
        .font(.callout).lineLimit(1).minimumScaleFactor(0.8)
        .padding(.horizontal, 16).frame(minHeight: 54).padding(.vertical, 3)
    }

    private var queueBar: some View {
        HStack {
            Button("Copy Next (\(store.queue.count))", systemImage: "list.number") {
                if store.copyNext() { announce("Copied next item") }
            }
            Spacer()
            Button {
                if store.copyNext(plain: true) { announce("Copied as plain text") }
            } label: { Label("Copy Next Plain", systemImage: "textformat").labelStyle(.iconOnly) }
            .help("Copy next as plain text")
            Button("Clear Queue") { store.clearQueue() }
        }
        .font(.callout).padding(.horizontal, 16).frame(minHeight: 42)
        .background(.thinMaterial)
    }

    private var selectionBar: some View {
        let chosen = selected.compactMap { id in store.clips.first { $0.id == id } }
        return HStack {
            Button("Copy Together", systemImage: "text.append") {
                if store.copyTogether(chosen) { announce("Copied \(chosen.count) items"); endSelection() }
            }
            .disabled(chosen.isEmpty || chosen.contains { $0.text.isEmpty })
            Spacer()
            Button("Add to Queue", systemImage: "list.number") {
                for clip in chosen where !store.queue.contains(clip.id) { store.toggleQueued(clip) }
                endSelection()
            }.disabled(chosen.isEmpty)
        }
        .font(.callout).padding(.horizontal, 16).frame(minHeight: 56)
    }

    private func copy(_ clip: HistoryClip, plain: Bool = false) {
        if store.copy(clip, plain: plain) { announce(plain ? "Copied as plain text" : "Copied") }
    }

    private func announce(_ message: String) {
        notice = message
        AccessibilityNotification.Announcement(message).post()
    }

    private func resetFilters() {
        query = ""; type = nil; source = nil; shelf = .all; focusedID = nil
    }

    private func toggleSelection(_ id: UUID) {
        if let pos = selected.firstIndex(of: id) { selected.remove(at: pos) } else { selected.append(id) }
    }

    private func endSelection() { selecting = false; selected = [] }

    #if os(iOS)
    private func startScan() {
        guard VNDocumentCameraViewController.isSupported else {
            store.errorMessage = "Document scanning is unavailable on this device."
            return
        }
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        guard status != .denied && status != .restricted else {
            store.errorMessage = "Allow camera access for Keyline in Settings to scan a document."
            return
        }
        scanning = true
    }
    #endif
}

private extension HistoryClip {
    // Materialize only when the user drags. Never hand out access to a referenced file.
    func dragItem() -> NSItemProvider {
        if let imageData, let src = CGImageSourceCreateWithData(imageData as CFData, nil),
           let type = CGImageSourceGetType(src) {
            return NSItemProvider(item: imageData as NSData, typeIdentifier: type as String)
        }
        let provider = NSItemProvider(object: text as NSString)
        if let rtf {
            provider.registerDataRepresentation(forTypeIdentifier: UTType.rtf.identifier, visibility: .all) { callback in
                callback(rtf, nil)
                return nil
            }
        }
        return provider
    }
}

private struct ClipRow: View {
    let clip: HistoryClip
    let selecting: Bool
    let order: Int?
    let queued: Bool

    var body: some View {
        HStack(spacing: 12) {
            if selecting {
                if let order {
                    Text("\(order + 1)").font(.caption.bold()).foregroundStyle(.white)
                        .frame(width: 26, height: 26).background(.tint, in: Circle())
                        .accessibilityLabel("Selected \(order + 1)")
                } else { Image(systemName: "circle").font(.title2).foregroundStyle(.secondary) }
            } else if let data = clip.imageData {
                ClipImage(id: clip.id, data: data, thumbnail: true)
                    .frame(width: 40, height: 40).clipShape(RoundedRectangle(cornerRadius: 9))
            } else {
                Image(systemName: clip.kind.symbol).foregroundStyle(clip.kind.tint)
                    .font(.headline).frame(width: 40, height: 40)
                    .background(clip.kind.tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityLabel(clip.kind.label)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: clip.title).font(.body.weight(.medium)).lineLimit(2)
                HStack(spacing: 5) {
                    if clip.pinned { Image(systemName: "pin.fill").foregroundStyle(.orange).accessibilityLabel("Pinned") }
                    if queued { Image(systemName: "list.number").accessibilityLabel("Queued") }
                    if let label = clip.board ?? clip.source {
                        Text(label).lineLimit(1).truncationMode(.middle)
                        Text("·")
                    }
                    Text(clip.created, style: .relative).lineLimit(1).layoutPriority(1)
                }.font(.caption).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 6).contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

// A row should never decompress an entire screenshot just to display its icon.
private struct ClipImage: View {
    let id: UUID
    let data: Data
    let thumbnail: Bool
    @State private var decoded: CGImage?
    @State private var failed = false

    var body: some View {
        Group {
            if let decoded {
                Image(decorative: decoded, scale: 1)
                    .resizable().aspectRatio(contentMode: thumbnail ? .fill : .fit)
                    .accessibilityLabel("Saved image")
            } else if failed { Image(systemName: "photo.badge.exclamationmark") }
            else { ProgressView().controlSize(.small) }
        }
        .task(id: id) {
            let bytes = data
            let pixels = thumbnail ? 128 : 1800
            let result = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard let source = CGImageSourceCreateWithData(bytes as CFData, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: pixels
                ] as CFDictionary)
            }.value
            guard !Task.isCancelled else { return }
            decoded = result
            failed = result == nil
        }
    }
}

private struct ClipOrganizeActions: View {
    let clip: HistoryClip
    @Binding var newBoardFor: UUID?
    @ObservedObject private var store = ClipStore.shared

    var body: some View {
        Button(clip.pinned ? "Unpin" : "Pin", systemImage: clip.pinned ? "pin.slash" : "pin") {
            store.togglePin(clip)
        }
        Menu("Pinboard", systemImage: "rectangle.stack") {
            Button("New Pinboard…", systemImage: "plus") { newBoardFor = clip.id }
            ForEach(store.boards, id: \.self) { board in
                Button(board, systemImage: clip.board == board ? "checkmark" : "rectangle.stack") {
                    store.setBoard(board, for: clip)
                }
            }
            if clip.board != nil { Button("Remove from Pinboard") { store.setBoard(nil, for: clip) } }
        }
        Button(store.queue.contains(clip.id) ? "Remove from Queue" : "Add to Queue", systemImage: "list.number") {
            store.toggleQueued(clip)
        }
    }
}

private struct ClipBoardPrompt: ViewModifier {
    @Binding var id: UUID?
    @State private var board = ""
    @ObservedObject private var store = ClipStore.shared

    func body(content: Content) -> some View {
        let name = board.trimmingCharacters(in: .whitespacesAndNewlines)
        content.alert("New Pinboard", isPresented: Binding(
            get: { id != nil }, set: { if !$0 { id = nil; board = "" } }
        ), presenting: id) { target in
            TextField("Pinboard name", text: $board)
            Button("Cancel", role: .cancel) {}
            Button("Add") {
                if let clip = store.clips.first(where: { $0.id == target }) { store.setBoard(name, for: clip) }
            }.disabled(name.isEmpty || name.utf8.count > 80)
        } message: { _ in Text("Items on a pinboard stay in history until you remove them.") }
    }
}

private struct ClipPreview: View {
    let id: UUID
    var editInParent: ((HistoryClip) -> Void)? = nil
    @ObservedObject private var store = ClipStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var editing: HistoryClip?
    @State private var actionSubject: ActionSubject?
    @State private var findings: [ClipIntelligence.Finding] = []
    @State private var newBoardFor: UUID?
    @State private var deleting = false
    @State private var notice: String?

    var body: some View {
        Group {
            if let clip = store.clips.first(where: { $0.id == id }) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Label(clip.kind.label, systemImage: clip.kind.symbol).font(.headline)
                        Spacer()
                        Button { store.togglePin(clip) } label: {
                            Label(clip.pinned ? "Unpin" : "Pin", systemImage: clip.pinned ? "pin.fill" : "pin")
                                .labelStyle(.iconOnly)
                        }
                        .help(clip.pinned ? "Unpin" : "Pin")
                        share(clip)
                        Menu {
                            Button("Edit", systemImage: "pencil") {
                                if let editInParent { editInParent(clip) } else { editing = clip }
                            }
                            ClipOrganizeActions(clip: clip, newBoardFor: $newBoardFor)
                            if !clip.actionableText.isEmpty, clip.kind != .file {
                                Button("Save Snippet", systemImage: "text.book.closed") { saveSnippet(clip) }
                                    .disabled(clip.actionableText.utf8.count > 2048)
                            }
                            Button("Delete", systemImage: "trash", role: .destructive) { deleting = true }
                        } label: {
                            Label("More", systemImage: "ellipsis.circle").labelStyle(.iconOnly).frame(minWidth: 40, minHeight: 40)
                        }.fixedSize()
                        #if os(iOS)
                        Button("Done") { dismiss() }.fontWeight(.semibold)
                        #endif
                    }.padding(.horizontal, 18).padding(.vertical, 8)
                    Divider()
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            if !clip.name.isEmpty { Text(verbatim: clip.name).font(.title3.bold()) }
                            if let data = clip.imageData { ClipImage(id: id, data: data, thumbnail: false) }
                            if !clip.text.isEmpty {
                                Text(verbatim: clip.text).textSelection(.enabled).lineSpacing(3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            intelligence(clip)
                            Divider()
                            Group {
                                if let board = clip.board { Label(board, systemImage: "rectangle.stack") }
                                if let source = clip.source { Label(source, systemImage: "app") }
                                Label(clip.created.formatted(date: .abbreviated, time: .shortened), systemImage: "clock")
                                if clip.kind == .file { Text("This is a reference to the original file.") }
                            }.font(.callout).foregroundStyle(.secondary)
                        }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if let message = notice ?? store.errorMessage {
                        Text(message).font(.callout).foregroundStyle(.secondary).padding(.horizontal, 18)
                    }
                    HStack {
                        Button("Copy", systemImage: "doc.on.doc") { copy(clip, plain: false) }
                            .buttonStyle(.borderedProminent)
                        if !clip.text.isEmpty {
                            Button(clip.kind == .image ? "Copy Caption" : "Copy Plain Text") { copy(clip, plain: true) }
                                .buttonStyle(.bordered)
                        }
                    }
                    .padding(16)
                }
                .sheet(item: $editing) { snapshot in ClipEditor(clip: snapshot) }
                .sheet(item: $actionSubject) { ActionPalette(subject: $0) }
                .confirmationDialog("Delete this item?", isPresented: $deleting, titleVisibility: .visible) {
                    Button("Delete Item", role: .destructive) {
                        if store.delete(clip) {
                            #if os(iOS)
                            dismiss()
                            #endif
                        }
                    }
                }
            } else {
                ContentUnavailableView("Item no longer available", systemImage: "clipboard")
                #if os(iOS)
                Button("Done") { dismiss() }
                #endif
            }
        }
        .modifier(ClipBoardPrompt(id: $newBoardFor))
        .task(id: notice) {
            guard let notice else { return }
            AccessibilityNotification.Announcement(notice).post()
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            self.notice = nil
        }
        #if os(iOS)
        .overlay { if phase != .active { Color(uiColor: .systemBackground).ignoresSafeArea() } }
        #endif
    }

    private func copy(_ clip: HistoryClip, plain: Bool) {
        if store.copy(clip, plain: plain) { notice = plain ? "Copied as plain text" : "Copied" }
    }

    @ViewBuilder private func share(_ clip: HistoryClip) -> some View {
        if let data = clip.imageData {
            #if os(iOS)
            if let image = UIImage(data: data) { shareImage(Image(uiImage: image)) }
            #else
            if let image = NSImage(data: data) { shareImage(Image(nsImage: image)) }
            #endif
        } else if !clip.text.isEmpty {
            ShareLink(item: clip.text) { Label("Share", systemImage: "square.and.arrow.up").labelStyle(.iconOnly) }
        }
    }

    private func shareImage(_ image: Image) -> some View {
        ShareLink(item: image, preview: SharePreview("Image", image: image)) {
            Label("Share Image", systemImage: "square.and.arrow.up").labelStyle(.iconOnly)
        }
    }

    @ViewBuilder
    private func intelligence(_ clip: HistoryClip) -> some View {
        if clip.kind == .image && store.recognizesImages && clip.recognizedText == nil {
            if store.recognitionFailures.contains(clip.id) {
                Text("Couldn’t recognize or save the text. The image is still available.").font(.callout)
                Button("Retry Text Recognition") { store.retryRecognition(clip.id) }
            } else {
                ProgressView("Recognizing text…").controlSize(.small)
            }
        }
        if let text = clip.recognizedText, !text.isEmpty, text != clip.text {
            Divider()
            HStack {
                Label("Text in image", systemImage: "text.viewfinder").font(.headline)
                Spacer()
                Button("Copy Text") { if store.copyText(text) { notice = "Copied text" } }
            }
            Text(verbatim: text).textSelection(.enabled)
        }
        if clip.kind != .file, !clip.actionableText.isEmpty {
            Button("Actions", systemImage: "wand.and.stars") {
                actionSubject = ActionSubject(text: clip.actionableText, title: clip.title)
            }
            .keyboardShortcut("k", modifiers: .command)
            .buttonStyle(.bordered)
            .task(id: clip.actionableText) {
                findings = []
                let text = clip.actionableText
                let detected = await Task.detached(priority: .utility) { ClipIntelligence.findings(in: text) }.value
                if !Task.isCancelled { findings = detected }
            }
            ForEach(findings, id: \.self) { match in
                HStack {
                    VStack(alignment: .leading) {
                        Text(match.kind.rawValue).font(.caption).foregroundStyle(.secondary)
                        Text(verbatim: match.value).lineLimit(3).textSelection(.enabled)
                    }
                    Spacer()
                    Button {
                        if store.copyText(match.value) { notice = "Copied " + match.kind.rawValue.lowercased() }
                    } label: { Label("Copy " + match.kind.rawValue, systemImage: "doc.on.doc").labelStyle(.iconOnly) }
                    Button {
                        actionSubject = ActionSubject(text: match.value)
                    } label: { Label("Actions for " + match.kind.rawValue, systemImage: "wand.and.stars").labelStyle(.iconOnly) }
                }
            }
        }
    }

    private func saveSnippet(_ clip: HistoryClip) {
        Task {
            do {
                try await KeyboardBridge.saveSnippet(text: clip.actionableText, title: String(clip.title.prefix(60)))
                notice = "Saved to Snippet Library"
            } catch { notice = "Couldn’t save the snippet. Check its length and available storage." }
        }
    }
}

private struct ClipEditor: View {
    let clip: HistoryClip?
    var saved: () -> Void
    @ObservedObject private var store = ClipStore.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @FocusState private var focused: Bool
    @State private var name: String
    @State private var value: String
    @State private var error: String?

    init(clip: HistoryClip?, saved: @escaping () -> Void = {}) {
        self.clip = clip
        self.saved = saved
        _name = State(initialValue: clip?.name ?? "")
        _value = State(initialValue: clip?.text ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Text(clip == nil ? "New Text Item" : "Edit Item").font(.headline)
                Spacer()
                Button("Save", action: save).fontWeight(.semibold).keyboardShortcut("s", modifiers: .command)
                    .disabled(name.utf8.count > 256 || value.utf8.count > 1_000_000 ||
                              (clip?.kind != .image && value.isEmpty))
                    .accessibilityIdentifier("clipboard-save")
            }
            TextField("Title (optional)", text: $name).textFieldStyle(.roundedBorder)
            if clip?.kind == .file {
                Text(value).textSelection(.enabled).foregroundStyle(.secondary)
                Spacer()
            } else {
                if clip?.kind == .image { Text("Searchable caption").font(.subheadline) }
                TextEditor(text: $value).focused($focused)
                    .autocorrectionDisabled().font(.body)
                    .accessibilityLabel("Item text").accessibilityIdentifier("clipboard-editor")
                    .padding(6).overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.3)))
            }
            if name.utf8.count > 256 || value.utf8.count > 1_000_000 {
                Text("Use up to 256 bytes for the title and 1 MB for the text.").foregroundStyle(.red)
            } else if clip?.kind == .richText && value != clip?.text {
                Text("Editing the text removes its formatting.").foregroundStyle(.secondary)
            }
            if let error { Text(error).foregroundStyle(.red) }
        }
        .padding(18)
        .onAppear { focused = true }
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 470, minHeight: 320, idealHeight: 400)
        #else
        .overlay { if phase != .active { Color(uiColor: .systemBackground).ignoresSafeArea() } }
        #endif
    }

    private func save() {
        let success: Bool
        if let clip { success = store.edit(clip, title: name, text: value) }
        else { success = store.addText(value, title: name) }
        if success { saved(); dismiss() } else { error = store.errorMessage ?? "Couldn’t save the item." }
    }
}

private struct ClipPreferences: View {
    @ObservedObject private var store = ClipStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var clearing = false
    @State private var includingPins = false
    @State private var shortening = false
    @State private var newLimit = 30

    var body: some View {
        NavigationStack {
            Form {
                #if os(macOS)
                Section {
                    Toggle("Save new copies automatically", isOn: $store.monitoring)
                    TextField("Excluded apps", text: $store.excludedApps, axis: .vertical)
                        .lineLimit(1...4).autocorrectionDisabled()
                } header: { Text("Capture") } footer: {
                    Text("Capture runs while Keyline is open. Separate app names or bundle IDs with commas. Keyline skips marked private items and common password managers. Other sensitive content can still be saved.")
                }
                #else
                Section {
                    Toggle("Show history in Keyline Keyboard", isOn: $store.shareWithKeyboard)
                } header: { Text("Keyboard") } footer: {
                    Text("Anyone using the keyboard can see up to 100 recent text items and links of 2,048 bytes or less. Images and file references stay out of the keyboard. Keyline only reads the iPhone clipboard when you tap Paste.")
                }
                #endif
                Section {
                    Picker("Keep recent items for", selection: Binding(get: { store.retentionDays }, set: chooseLimit)) {
                        Text("24 hours").tag(1)
                        Text("7 days").tag(7)
                        Text("30 days").tag(30)
                        Text("90 days").tag(90)
                        Text("No time limit").tag(0)
                    }
                    LabeledContent("History", value: "\(store.clips.count) of 500 items")
                } header: { Text("Storage") } footer: {
                    Text("At 500 items or 64 MB, the oldest items are removed first. Pins and pinboard items are kept until you remove them.")
                }
                Section {
                    Toggle("Recognize text in images", isOn: $store.recognizesImages)
                } footer: {
                    Text("Keyline reads saved images on this device. Turning this off stops new recognition. Existing text stays with its image.")
                }
                PastePreferences(store: store)
                Section("Sync Across Devices") { ClipSyncSettings() }
                Section {
                    Button("Clear Recent Items", role: .destructive) { includingPins = false; clearing = true }
                        .disabled(!store.clips.contains { !$0.protected })
                    Button("Delete All Items and Pins", role: .destructive) { includingPins = true; clearing = true }
                        .disabled(store.clips.isEmpty)
                } footer: { Text("This leaves the system clipboard and saved keyboard snippets intact.") }
                if let message = store.errorMessage { Text(message).foregroundStyle(.red) }
            }
            .formStyle(.grouped)
            .navigationTitle("Clipboard Settings")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
            .alert("Shorten history?", isPresented: $shortening) {
                Button("Cancel", role: .cancel) {}
                Button("Remove Older Items", role: .destructive) { store.retentionDays = newLimit }
            } message: { Text("Older items outside the new time limit will be deleted now. Pins and pinboards stay.") }
            .alert(includingPins ? "Delete all history and pins?" : "Delete recent items?", isPresented: $clearing) {
                Button("Cancel", role: .cancel) {}
                Button("Delete", role: .destructive) { store.clear(includingPinned: includingPins) }
            } message: {
                Text(includingPins ? "This includes every pinboard and cannot be undone." : "Pins and pinboard items will stay.")
            }
        }
        #if os(macOS)
        .frame(minWidth: 430, idealWidth: 500, minHeight: 430, idealHeight: 550)
        #endif
    }

    private func chooseLimit(_ days: Int) {
        let now = Date()
        if store.clips.contains(where: { $0.expiration(days: days) <= now }) {
            newLimit = days
            shortening = true
        } else { store.retentionDays = days }
    }
}

#if os(iOS)
// Keep the scan in memory until the user explicitly saves the reviewed text or a page.
private struct ClipScanner: View {
    let saved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var store = ClipStore.shared
    @State private var scan: VNDocumentCameraScan?
    @State private var pages: [String] = []
    @State private var editingPage = 0
    @State private var savedPages = Set<Int>()
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        Group {
            if let scan {
                VStack(spacing: 14) {
                    HStack {
                        Button(savedPages.isEmpty ? "Cancel" : "Done") { dismiss() }.disabled(saving)
                        Spacer()
                        Text("Review Scan").font(.headline)
                        Spacer()
                        Button("Save Text", action: saveText)
                            .fontWeight(.semibold)
                            .disabled(saving || pages.count != scan.pageCount || pages.allSatisfy(\.isEmpty))
                    }
                    if pages.count < scan.pageCount {
                        Spacer()
                        ProgressView("Reading page \(pages.count + 1) of \(scan.pageCount)…")
                        Spacer()
                    } else {
                        review(scan)
                    }
                    if let error { Text(error).font(.callout).foregroundStyle(.red) }
                }
                .padding(18)
                .task { await recognize(scan) }
            } else {
                ClipDocumentCamera { result, failure in
                    if let result, result.pageCount > 0 { scan = result }
                    else {
                        if let failure { store.errorMessage = failure.localizedDescription }
                        dismiss()
                    }
                }.ignoresSafeArea()
            }
        }
        .overlay { if phase == .background { Color(uiColor: .systemBackground).ignoresSafeArea() } }
    }

    private func review(_ scan: VNDocumentCameraScan) -> some View {
        let index = editingPage
        return VStack(spacing: 12) {
            HStack {
                Button { editingPage -= 1 } label: { Label("Previous page", systemImage: "chevron.left").labelStyle(.iconOnly) }
                    .disabled(index == 0 || saving)
                Spacer()
                Text("Page \(index + 1) of \(scan.pageCount)").monospacedDigit()
                Spacer()
                Button { editingPage += 1 } label: { Label("Next page", systemImage: "chevron.right").labelStyle(.iconOnly) }
                    .disabled(index + 1 == scan.pageCount || saving)
            }
            ClipScannedPage(scan: scan, index: index).id(index)
                .frame(maxHeight: 210).accessibilityLabel("Scanned page \(index + 1)")
            if pages[index].isEmpty {
                Text("No text found on this page. Add a caption or save the page image.").font(.callout).foregroundStyle(.secondary)
            }
            TextEditor(text: $pages[index]).id(index).accessibilityLabel("Recognized text")
                .padding(4).overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.3)))
                .disabled(saving)
            Button(savedPages.contains(index) ? "Page Saved" : "Save Page as Image", systemImage: "photo") {
                saveImage(scan, index: index)
            }
            .disabled(savedPages.contains(index) || saving)
            Text("Save Text combines all pages into one editable item.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func saveText() {
        let value = pages.joined(separator: "\n\n")
        if store.addText(value) { saved(); dismiss() }
        else { error = store.errorMessage }
    }

    private func saveImage(_ scan: VNDocumentCameraScan, index: Int) {
        saving = true
        let page = scan.imageOfPage(at: index)
        Task {
            let data = await Task.detached(priority: .userInitiated) {
                page.jpegData(compressionQuality: 0.85)
            }.value
            saving = false
            guard let data else { error = "This page couldn’t be converted to an image."; return }
            if store.addImage(data, text: pages[index]) { savedPages.insert(index); error = nil; saved() }
            else { error = store.errorMessage }
        }
    }

    private func recognize(_ scan: VNDocumentCameraScan) async {
        // One raster at a time. Vision runs locally and the scan remains available if OCR fails.
        while pages.count < scan.pageCount && !Task.isCancelled {
            let page = scan.imageOfPage(at: pages.count)
            let text = await Task.detached(priority: .userInitiated) { () -> String in
                autoreleasepool {
                    guard let data = page.jpegData(compressionQuality: 0.95) else { return "" }
                    let request = VNRecognizeTextRequest()
                    request.recognitionLevel = .accurate
                    request.automaticallyDetectsLanguage = true
                    do { try VNImageRequestHandler(data: data).perform([request]) }
                    catch { return "" }
                    return request.results?.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n") ?? ""
                }
            }.value
            if !Task.isCancelled { pages.append(text) }
        }
    }
}

private struct ClipScannedPage: View {
    let scan: VNDocumentCameraScan
    let index: Int
    @State private var page: UIImage?

    var body: some View {
        Group {
            if let page { Image(uiImage: page).resizable().scaledToFit() }
            else { ProgressView() }
        }
        .task { page = scan.imageOfPage(at: index) }
    }
}

private struct ClipDocumentCamera: UIViewControllerRepresentable {
    let finish: (VNDocumentCameraScan?, Error?) -> Void

    func makeCoordinator() -> Delegate { Delegate(finish: finish) }
    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let camera = VNDocumentCameraViewController()
        camera.delegate = context.coordinator
        return camera
    }
    func updateUIViewController(_ controller: VNDocumentCameraViewController, context: Context) {}

    final class Delegate: NSObject, VNDocumentCameraViewControllerDelegate {
        let finish: (VNDocumentCameraScan?, Error?) -> Void
        init(finish: @escaping (VNDocumentCameraScan?, Error?) -> Void) { self.finish = finish }
        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) { finish(nil, nil) }
        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFailWithError error: Error) {
            finish(nil, error)
        }
        func documentCameraViewController(_ controller: VNDocumentCameraViewController, didFinishWith scan: VNDocumentCameraScan) {
            finish(scan, nil)
        }
    }
}
#endif
