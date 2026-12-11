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
    @State private var showSettings = false
    @State private var previewURL: URL?
    @State private var scopedRoot: URL?
    @State private var temporaryPreviewFolder: URL?
    @State private var opening = false
    @State private var pickingFolder = false
    @State private var pickingFiles = false
    @State private var preparing: Task<Void, Never>?
    @State private var pendingReturn: Task<Void, Never>?
    @State private var waitingForTarget = false

    private var spacing: CGFloat {
        #if os(iOS)
        8
        #else
        14
        #endif
    }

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
        VStack(alignment: .leading, spacing: spacing) {
            header
            search
            if model.isGlobalSearch { sourcePicker } else { navigationBar }
            #if os(iOS)
            if model.isGlobalSearch && !model.hasFileGrants && !model.hasQuery &&
                (model.source == .files || (model.source == nil && model.account == nil)) {
                fileOnboarding
            }
            #endif
            if model.results.isEmpty {
                emptyResults
            } else {
                resultList
            }
            footer
        }
        .padding(.horizontal, 16)
        .padding(.vertical, spacing)
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(background.ignoresSafeArea())
        .tint(accent)
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            handleSelection(result.map { [$0] }, folder: true)
        }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.data, .package],
                      allowsMultipleSelection: true) { result in
            handleSelection(result, folder: false)
        }
        .onChange(of: model.launchRequest) { _, _ in
            cancelPending()
            showSettings = false
            previewURL = nil
        }
        .onChange(of: model.query) { _, _ in cancelPending() }
        .onChange(of: model.source) { _, _ in cancelPending() }
        .onChange(of: model.searchesFullText) { _, _ in cancelPending() }
        .onDisappear { cancelPending() }
        .sheet(isPresented: $showSettings, onDismiss: model.refocus) {
            #if os(macOS)
            LauncherSettings(model: model, launcher: macLauncher)
            #else
            LauncherSettings(model: model)
            #endif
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
                #if DEBUG && targetEnvironment(simulator) && os(iOS)
                .accessibilityIdentifier("keyline-smoke-\(model.smokeStatus)")
                #endif
            Spacer()
            if model.navigationLoading || model.driveBusy || model.folderBusy || opening {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(model.driveBusy ? "Updating Google Drive" : model.folderBusy ? "Refreshing Files" : "Loading selection")
            }
            if model.sendTitle == nil {
                Menu {
                    Button("Add Folder", systemImage: "folder.badge.plus") { pickingFolder = true }
                    Button("Pin Files", systemImage: "pin") { pickingFiles = true }
                    if model.googleConfigured && model.account == nil {
                        Button("Connect Google Drive", systemImage: "person.crop.circle") {
                            Task { await model.connectDrive() }
                        }.disabled(model.driveBusy)
                    }
                    if model.hasFileGrants || model.account != nil {
                        Button("Refresh Files and Drive", systemImage: "arrow.clockwise") {
                            Task { await model.refreshFileSources() }
                        }
                    }
                } label: {
                    Image(systemName: "plus").font(.system(size: 17)).frame(width: 40, height: 40).contentShape(Rectangle())
                }
                #if os(macOS)
                .menuStyle(.borderlessButton)
                #endif
                .fixedSize()
                .accessibilityLabel("Add or refresh files")
                .help("Add or refresh files")
                Button {
                    model.toggleBrowse()
                } label: {
                    Image(systemName: model.browsing ? "magnifyingglass" : "folder")
                        .font(.system(size: 17))
                        .frame(width: 40, height: 40).contentShape(Rectangle())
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
                    .frame(width: 40, height: 40).contentShape(Rectangle())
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
                submit: submit,
                move: model.move,
                escape: escape,
                tab: { model.beginSend() },
                enterFolder: { model.enterFolder() },
                leaveFolder: model.goBack,
                cancelSend: model.cancelSend,
                preview: { preview(model.keyboardSelection) }
            )
            .frame(height: 34)
            if model.hasQuery {
                Button {
                    model.query = ""
                    model.refocus()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 30, height: 40).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
            if model.isGlobalSearch {
                Button(action: model.toggleFullText) {
                    HStack(spacing: 4) {
                        if model.searchesFullText { Image(systemName: "checkmark") }
                        Text("Full Text")
                    }
                    .font(.caption.weight(.semibold))
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .foregroundStyle(model.searchesFullText ? accent : .secondary)
                    .background(model.searchesFullText ? accent.opacity(0.12) : .clear, in: Capsule())
                    .frame(minHeight: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(model.searchesFullText ? "On" : "Off")
                .help("Include document text and other searchable fields. Drive and Mail search their connected accounts.")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(accent.opacity(0.45)))
    }

    private var fileOnboarding: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Search iCloud Drive and Files")
                .font(.subheadline.weight(.semibold))
            Text("Choose a folder and its subfolders, or pin individual documents.")
                .font(.footnote).foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("Add Folder", systemImage: "folder.badge.plus") { pickingFolder = true }
                    .buttonStyle(.borderedProminent)
                Button("Pin Files", systemImage: "pin") { pickingFiles = true }
                    .buttonStyle(.bordered)
            }
            .font(.subheadline.weight(.medium))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(surface, in: RoundedRectangle(cornerRadius: 12))
    }

    private func handleSelection(_ result: Result<[URL], Error>, folder: Bool) {
        do {
            let urls = try result.get()
            guard let first = urls.first else { return }
            Task {
                if folder { await model.addFolder(first) }
                else { await model.addFiles(urls) }
                model.refocus()
            }
        } catch {
            if (error as NSError).code != NSUserCancelledError {
                model.actionError = error.localizedDescription
            }
        }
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
                .contentShape(Rectangle())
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
            #if os(iOS)
            .refreshable { await model.refreshFileSources() }
            #endif
            .onChange(of: model.selectedID) { _, id in
                if let id { scroll.scrollTo(id) }
            }
        }
    }

    private func resultRow(_ item: SearchItem) -> some View {
        let selected = model.selectedID == item.id
        return HStack(spacing: 2) {
            Button {
                if !model.enterFolder(item) { open(item) }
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
            #if os(iOS)
            if model.sendTitle == nil && !item.isFolder && item.source == .files {
                Button { _ = preview(item) } label: {
                    Image(systemName: "eye").font(.system(size: 16))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(selected ? accent : Color.secondary)
                .accessibilityLabel("Quick Look for \(item.title)")
            }
            #endif
            if model.canSend(item) {
                Button {
                    _ = model.beginSend(item)
                } label: {
                    Image(systemName: "arrow.turn.up.right")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(selected ? accent : Color.secondary)
                .help("Send To (Tab)")
                .accessibilityLabel("Send \(item.title)")
            }
        }
        .background(selected ? accent.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 9))
        .contextMenu {
            if model.sendTitle == nil {
                Button("Quick Look", systemImage: "eye") { _ = preview(item) }
                if model.canEnterFolder(item) {
                    Button("Open in Default App", systemImage: "arrow.up.right.square") { open(item) }
                }
            }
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
            } else if model.source == .files && !model.hasQuery {
                #if os(macOS)
                Text("Search this Mac").font(.headline)
                Text("Type a filename to search Spotlight.").foregroundStyle(.secondary)
                #else
                if model.folderBusy {
                    ProgressView("Reading filenames…")
                } else if model.hasFileGrants {
                    Text(model.folderWarning ?? "These folders are empty.").foregroundStyle(.secondary)
                }
                #endif
            } else if model.source == .mail && model.mailCount == 0 {
                Text(model.mailBusy ? "Reading iCloud Mail…" : "Search iCloud Mail").font(.headline)
                if !model.mailBusy {
                    Button("Open settings") { showSettings = true }
                        .buttonStyle(.borderedProminent)
                }
            } else if model.source == .safari && model.safariCount == 0 {
                #if os(macOS)
                if model.liveSafariHistory {
                    Text(model.safariBusy ? "Reading Safari history…" : "No Safari history available").font(.headline)
                    if let message = model.safariLiveMessage {
                        Text(message).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Enable Safari history search").font(.headline)
                }
                #else
                Text("Import Safari history").font(.headline)
                #endif
                if !model.safariBusy {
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
            } else if model.fullTextSearching {
                Text("Searching contents…").font(.headline)
            } else if searchingFileIndex {
                Text("Searching Spotlight…").font(.headline)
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
            if preparing != nil {
                Text("Preparing document…").foregroundStyle(.secondary)
                Button("Cancel") { cancelPending() }
            } else if waitingForTarget {
                Text("Finding learned result…").foregroundStyle(.secondary)
                Button("Cancel") { cancelPending() }
            } else if let status = model.actionStatus {
                Text(status).foregroundStyle(accent).lineLimit(1)
            } else if model.isChoosingCopyFolder {
                Text("Choose Copy here to confirm").foregroundStyle(.secondary)
            } else if model.sendTitle != nil {
                Text("Apps, folders, and share actions").foregroundStyle(.secondary)
            } else if model.fullTextSearching {
                ProgressView().controlSize(.small).accessibilityLabel("Searching contents")
            } else if searchingFileIndex {
                ProgressView().controlSize(.small).accessibilityLabel("Searching Spotlight")
            } else if let message = model.fullTextStatus {
                Text(message).foregroundStyle(.secondary)
            } else if let message = fileIndexStatus {
                Text(message).foregroundStyle(.secondary)
            } else if model.folderWarning != nil && (model.source == nil || model.source == .files) {
                Button(model.showingCachedFiles ? "Using cached titles · Check Files" : "Check folder access") {
                    showSettings = true
                }
                .buttonStyle(.plain).foregroundStyle(accent)
            } else if model.folderBusy && model.hasFileGrants {
                Text(model.showingCachedFiles ? "Searching saved titles · Refreshing…" : "Refreshing Files…")
                    .foregroundStyle(.secondary)
            } else if model.googleConfigured && model.account == nil && model.isGlobalSearch {
                Button("Connect Drive") { showSettings = true }
                    .buttonStyle(.plain)
                    .foregroundStyle(accent)
            } else if let message = model.driveMessage {
                Button("Drive needs attention") { showSettings = true }
                    .buttonStyle(.plain)
                    .help(message)
                    .foregroundStyle(.secondary)
            } else if model.account != nil && model.source != .files {
                Text("\(model.driveCount.formatted()) Drive items")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            #if os(macOS)
            if model.sendTitle != nil {
                Text("↑↓ select  ·  ⏎ choose  ·  esc cancel").foregroundStyle(.secondary)
            } else if model.browsing {
                Text("← back  ·  → browse  ·  Space preview  ·  ↵ open").foregroundStyle(.secondary)
            } else if hotKeyLabel != nil {
                Text("Space preview  ·  ↵ open  ·  ⇥ send").foregroundStyle(.secondary)
            }
            #endif
        }
        .font(.caption)
    }

    private var searchingFileIndex: Bool {
        #if os(macOS)
        model.spotlightSearching
        #else
        false
        #endif
    }

    private var fileIndexStatus: String? {
        #if os(macOS)
        model.spotlightStatus
        #else
        nil
        #endif
    }

    private func finishPreview() {
        scopedRoot?.stopAccessingSecurityScopedResource()
        scopedRoot = nil
        if let temporaryPreviewFolder { try? FileManager.default.removeItem(at: temporaryPreviewFolder) }
        temporaryPreviewFolder = nil
        model.refocus()
    }

    private func escape() {
        if preparing != nil || waitingForTarget { cancelPending(); return }
        if model.cancelSend() { return }
        if model.navigationLoading {
            _ = model.goBack()
        } else if model.hasQuery {
            model.query = ""
        } else if !model.goBack() {
            dismiss()
        }
    }

    private func cancelPending() {
        pendingReturn?.cancel()
        pendingReturn = nil
        waitingForTarget = false
        preparing?.cancel()
        preparing = nil
    }

    private func submit() {
        if let item = model.keyboardSelection { open(item); return }
        guard let target = model.learnedTarget, model.isGlobalSearch, !waitingForTarget else { return }
        // Queue only the exact learned result. Never launch an unrelated row
        // merely because it was the first source to finish searching.
        waitingForTarget = true
        pendingReturn = Task {
            for _ in 0..<80 {
                do { try await Task.sleep(for: .milliseconds(25)) } catch { return }
                guard !Task.isCancelled else { return }
                guard model.isGlobalSearch, model.learnedTarget == target else { break }
                if let item = model.keyboardSelection {
                    if item.id == target { open(item) }
                    break
                }
            }
            waitingForTarget = false
            pendingReturn = nil
        }
    }

    private func open(_ item: SearchItem?) {
        guard let item, !opening, !model.navigationLoading else { return }
        cancelPending()
        if model.activateNavigationItem(item) { return }

        let currentQuery = model.query
        let learningQuery = model.isGlobalSearch ? currentQuery : ""
        let source = model.source
        let fullText = model.searchesFullText
        opening = true
        let task = Task {
            defer { opening = false; preparing = nil }
            do {
                try await openInDefaultApp(item)
                model.recordOpen(item, query: learningQuery, source: source, fullText: fullText)
                if model.query == currentQuery && model.source == source && model.searchesFullText == fullText {
                    if model.isGlobalSearch { model.reset(refocusSearch: false) }
                    dismiss()
                }
            } catch is CancellationError {
                return
            } catch {
                model.actionError = error.localizedDescription
            }
        }
        if item.source == .files { preparing = task }
    }

    private func openInDefaultApp(_ item: SearchItem) async throws {
        switch item.source {
        case .files:
            let file = try await model.file(item)
            try Task.checkCancellation()
            #if os(macOS)
            if item.id.hasPrefix("spotlight:") {
                preparing = nil
                try await PlatformHandoff.openSpotlightFile(HandoffPayload(url: file.fileURL, rootURL: file.rootURL))
                return
            }
            #endif
            let document = try await file.preparedForAccess()
            try Task.checkCancellation()
            preparing = nil
            try await PlatformHandoff.openInDefaultApp(HandoffPayload(url: document.fileURL, rootURL: document.rootURL))
        case .apps:
            guard await ApplicationSource.open(item) else {
                throw OpenResultError.applicationUnavailable(item.title)
            }
        case .calendar, .contacts, .reminders:
            try await PlatformHandoff.openAppleApp(item.source)
        case .mail:
            if let url = item.url {
                do {
                    try await PlatformHandoff.openInDefaultApp(HandoffPayload(url: url, rootURL: nil))
                    return
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try await PlatformHandoff.openAppleApp(.mail)
                }
            } else {
                try await PlatformHandoff.openAppleApp(.mail)
            }
        default:
            guard let url = item.url else { throw OpenResultError.noTarget(item.title) }
            try await PlatformHandoff.openInDefaultApp(HandoffPayload(url: url, rootURL: nil))
        }
    }

    @discardableResult
    private func preview(_ item: SearchItem?) -> Bool {
        guard let item, !opening, !model.navigationLoading, model.sendTitle == nil, previewURL == nil else { return false }
        cancelPending()
        opening = true
        let task = Task {
            defer { opening = false; preparing = nil }
            do {
                if item.source == .files {
                    let file = try await model.file(item).preparedForAccess()
                    try Task.checkCancellation()
                    let access = file.rootURL.startAccessingSecurityScopedResource()
                    guard FileManager.default.isReadableFile(atPath: file.fileURL.path) else {
                        if access { file.rootURL.stopAccessingSecurityScopedResource() }
                        #if os(macOS)
                        if item.id.hasPrefix("spotlight:") { throw OpenResultError.spotlightPermission }
                        #endif
                        throw CocoaError(.fileReadNoPermission)
                    }
                    if access { scopedRoot = file.rootURL }
                    previewURL = file.fileURL
                } else if let url = item.url, url.isFileURL {
                    previewURL = url
                } else {
                    previewURL = try makeMetadataPreview(item)
                }
            } catch is CancellationError {
                return
            } catch {
                #if os(macOS)
                if item.id.hasPrefix("spotlight:"), (error as NSError).code == NSFileReadNoPermissionError {
                    model.actionError = OpenResultError.spotlightPermission.localizedDescription
                    return
                }
                #endif
                model.actionError = error.localizedDescription
            }
        }
        if item.source == .files { preparing = task }
        return true
    }

    private func makeMetadataPreview(_ item: SearchItem) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("keyline-preview-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let filename = item.title.replacingOccurrences(of: "/", with: " ")
            .replacingOccurrences(of: ":", with: " ")
        let url = folder.appendingPathComponent(String(filename.prefix(80)) + ".txt")
        var lines = [item.title, item.detail]
        if let link = item.url, ["http", "https"].contains(link.scheme ?? "") {
            lines.append(link.absoluteString)
        }
        if let contact = model.contact(item), item.source == .contacts {
            lines += (contact.emails + contact.phones + contact.addresses).map(\.value)
        }
        if item.source == .reminders, let notes = model.reminder(item)?.notes {
            lines.append(notes)
        }
        if item.source == .calendar, let event = model.event(item) {
            lines.append(event.start.formatted(date: .abbreviated, time: event.isAllDay ? .omitted : .shortened))
            if let location = event.location { lines.append(location) }
        }

        do {
            try Data(lines.filter { !$0.isEmpty }.joined(separator: "\n\n").utf8).write(to: url, options: .atomic)
            temporaryPreviewFolder = folder
            return url
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private enum OpenResultError: LocalizedError {
        case noTarget(String)
        case applicationUnavailable(String)
        #if os(macOS)
        case spotlightPermission
        #endif

        var errorDescription: String? {
            switch self {
            case .noTarget(let title): "No app destination is available for \(title)."
            case .applicationUnavailable(let title): "Couldn’t launch \(title). Check that the app or shortcut is installed."
            #if os(macOS)
            case .spotlightPermission: "Add this item’s folder in Keyline Settings to allow Quick Look."
            #endif
            }
        }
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
