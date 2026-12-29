import SwiftUI
import EventKit
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
import QuickLookUI
#else
import QuickLook
import Security
#endif

private let launcherTeal = Color(red: 0.09, green: 0.39, blue: 0.38)

private extension View {
    // Filled buttons use white text even in dark mode. Keep the lighter
    // foreground accent for links and icons on a dark background.
    func launcherPrimaryButton() -> some View {
        buttonStyle(.borderedProminent).tint(launcherTeal)
    }
}

struct LauncherView: View {
    @ObservedObject var model: LauncherModel
    var hotKeyLabel: String? = nil
    #if os(macOS)
    var macLauncher: MacLauncherDelegate?
    #endif
    let dismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var sharedText: String?
    @State private var recordCard: RecordCard?
    #endif
    @State private var settingsRequest: SettingsRequest?
    @State private var previewURL: URL?
    @State private var scopedRoot: URL?
    @State private var temporaryPreviewFolder: URL?
    @State private var activeOperation: UUID?
    private enum FileChoice { case folder, copyFolder, documents }
    @State private var fileChoice: FileChoice = .folder
    @State private var pickingFiles = false
    @State private var preparing: (task: Task<Void, Never>, context: SearchContext)?
    @State private var pendingAction: PendingAction?
    @State private var abbreviationItem: SearchItem?
    @State private var abbreviationInput = ""

    private struct SettingsRequest: Identifiable {
        let section: SearchSource?
        var id: String { section?.rawValue ?? "all" }
    }

    private enum SelectionAction: Equatable { case open, preview, send, browse }

    private struct SearchContext: Equatable {
        let query: String
        let source: SearchSource?
        let fullText: Bool
        let launch: Int
    }

    private var searchContext: SearchContext {
        SearchContext(query: model.query, source: model.source, fullText: model.searchesFullText,
                      launch: model.launchRequest)
    }

    private struct PendingAction: Equatable {
        let action: SelectionAction
        let target: String
        let context: SearchContext
    }

    private struct ScrollTarget: Equatable {
        let context: SearchContext
        let id: String?
        let position: Int?
    }

    private var scrollTarget: ScrollTarget {
        let id = model.selectedID
        return ScrollTarget(context: searchContext, id: id, position: model.results.firstIndex { $0.id == id })
    }

    private var compact: Bool {
        #if os(iOS)
        verticalSizeClass == .compact
        #else
        false
        #endif
    }

    private var showFileSetup: Bool {
        // Don't flash the first-run card before restoring a returning user's grants.
        if model.initialLoad && model.source == nil && model.isGlobalSearch { return false }
        guard !model.hasFileGrants, model.incomingItem == nil || model.source != nil else { return false }
        if model.browseAtRoot && !model.hasQuery && model.sendTitle == nil { return model.results.isEmpty }
        if model.source == nil, let first = model.results.first,
           model.isFavorite(first) || model.isRecent(first) { return false }
        guard model.isGlobalSearch else { return false }
        #if os(macOS)
        if model.platformExtras && model.spotlightScope != .off { return false }
        #endif
        return (model.source == .files && model.results.isEmpty && (!model.hasQuery || model.account == nil)) ||
            (model.source == nil && !model.hasQuery && model.account == nil)
    }

    private var showDriveSetup: Bool {
        showFileSetup && model.isGlobalSearch && model.source == nil && !model.initialLoad && !model.driveBusy
    }

    private var spacing: CGFloat {
        #if os(iOS)
        compact ? 3 : 8
        #else
        14
        #endif
    }

    private var background: Color {
        colorScheme == .dark ? Color(red: 0.08, green: 0.11, blue: 0.13) : Color(red: 0.96, green: 0.97, blue: 0.97)
    }
    private var surface: Color {
        colorScheme == .dark ? Color(red: 0.12, green: 0.16, blue: 0.19) : .white
    }
    private var accent: Color {
        colorScheme == .dark ? Color(red: 0.52, green: 0.85, blue: 0.80) : launcherTeal
    }

    @ViewBuilder
    private var selectionBar: some View {
        if !model.markedFiles.isEmpty && model.sendTitle == nil {
            HStack {
                Button("Clear") { model.clearMarks() }
                Spacer()
                Menu("\(model.markedFiles.count) selected") {
                    ForEach(model.markedFiles) { file in
                        Button("Remove \(file.title)") { model.markFile(file) }
                    }
                }
                Spacer()
                Button("Actions", systemImage: "arrow.turn.up.right") {
                    _ = model.beginSend(model.markedFiles.first, batch: model.markedFiles)
                }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(model.navigationLoading)
            }
            .font(.callout)
            .frame(minHeight: 44)
        }
    }

    @ViewBuilder
    private var shareBanner: some View {
        #if os(iOS)
        if let sharedText, model.isGlobalSearch, !model.preparingDestinations {
            HStack {
                Button {
                    if model.sendText(sharedText) { self.sharedText = nil }
                } label: {
                    Label(sharedText, systemImage: "arrow.turn.up.right").lineLimit(1)
                }
                Spacer()
                Button("Dismiss", systemImage: "xmark") { self.sharedText = nil }
                    .labelStyle(.iconOnly).frame(width: 44, height: 44)
            }
            .font(.callout)
        }
        #endif
    }

    private var launcher: some View {
        VStack(alignment: .leading, spacing: spacing) {
            if model.sendTitle != nil || model.preparingDestinations { navigationBar }
            else if !compact { header }
            search
            // Mount the native field first. Tabs, menus and scrolling results
            // can be laid out when source restoration starts on the next pass.
            if model.ready {
                shareBanner
                if model.isGlobalSearch && !model.preparingDestinations { sourcePicker }
                else if model.sendTitle == nil && !model.preparingDestinations { navigationBar }
                if model.preparingDestinations {
                    ProgressView("Finding destinations…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else { resultList }
                selectionBar
                controls
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, spacing)
        .frame(maxWidth: 720)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(background.ignoresSafeArea())
        .tint(accent)
        .onChange(of: searchContext) { _, _ in
            // Open or Quick Look can arrive after the final keystroke but before
            // SwiftUI delivers that edit. Only cancel work for an older query.
            if let pending = pendingAction?.context ?? preparing?.context, pending != searchContext {
                cancelPending()
            }
        }
        .onChange(of: model.navigationLoading || pickingFiles) { _, busy in
            if busy { cancelPending() }
        }
        #if os(iOS)
        .task(id: scenePhase == .active && model.ready) {
            guard scenePhase == .active, model.ready else { return }
            if let pending = await Self.takeSharedText() { sharedText = pending }
        }
        #endif
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard phase == .active else { cancelPending(); return }
            #if os(iOS)
            // An app handoff or an interactive keyboard dismissal can leave
            // the existing field on screen without a first responder.
            guard settingsRequest == nil, previewURL == nil, recordCard == nil,
                  abbreviationItem == nil, !pickingFiles, model.planDraft == nil,
                  model.moveRequest == nil, model.actionError == nil else { return }
            model.refocus()
            #endif
        }
        .onChange(of: pendingAction == nil ? nil : model.selectedID) { _, _ in
            resumePendingAction()
        }
        .task(id: pendingAction) {
            guard pendingAction != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            if !Task.isCancelled { pendingAction = nil }
        }
        .onDisappear { cancelPending() }
    }

    var body: some View {
        #if os(iOS)
        // Keep the text field mounted while installing the document picker,
        // Quick Look and sheets after the initial settings read.
        launcher.background {
            if model.ready { presentations(Color.clear) }
        }
        #else
        presentations(launcher)
        #endif
    }

    private func presentations<Content: View>(_ content: Content) -> some View {
        content
        .fileImporter(isPresented: $pickingFiles,
                      allowedContentTypes: fileChoice == .documents ? [.data, .package] : [.folder],
                      allowsMultipleSelection: fileChoice == .documents, onCompletion: handleSelection)
        .onChange(of: model.launchRequest) { _, _ in
            settingsRequest = nil
            abbreviationItem = nil
            previewURL = nil
            #if os(iOS)
            recordCard = nil
            #endif
        }
        .sheet(item: $model.planDraft, onDismiss: model.planDismissed) { draft in
            PlanEditor(draft: draft, saved: model.didCreatePlan)
                .tint(accent)
        }
        .sheet(item: $settingsRequest, onDismiss: model.refocus) { request in
            #if os(macOS)
            LauncherSettings(model: model, launcher: macLauncher, initialSection: request.section)
            #else
            LauncherSettings(model: model, initialSection: request.section)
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
        .sheet(item: $recordCard, onDismiss: model.refocus) { card in card }
        .quickLookPreview($previewURL)
        .onChange(of: previewURL) { _, url in
            if url == nil { finishPreview() }
        }
        #endif
        .alert("Move original file?", isPresented: Binding(
            get: { model.moveRequest != nil }, set: { if !$0 { model.moveRequest = nil } }
        ), presenting: model.moveRequest) { request in
            Button("Move", role: .destructive) { model.confirmMove(request) }
            Button("Cancel", role: .cancel) {}
        } message: { request in
            Text("Move “\(request.item.title)” to “\(request.folder.title)”? The file will leave its current folder.")
        }
        .alert("Assign abbreviation", isPresented: Binding(
            get: { abbreviationItem != nil },
            set: { if !$0 { abbreviationItem = nil } }
        ), presenting: abbreviationItem) { item in
            TextField("Abbreviation", text: $abbreviationInput)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                #endif
            Button("Assign") { model.prefer(item, abbreviation: abbreviationInput) }
            Button("Cancel", role: .cancel) { model.refocus() }
        } message: { item in
            Text("Choose a shortcut for “\(item.title)” in \(model.source?.title ?? "All"). This replaces any existing assignment there.")
        }
        .alert("Keyline", isPresented: Binding(
            get: { model.actionError != nil },
            set: { if !$0 { model.actionError = nil } }
        )) {
            Button("OK") { model.actionError = nil }
        } message: {
            Text(model.actionError ?? "")
        }
    }

    private func settings(_ source: SearchSource? = nil) {
        cancelPending()
        settingsRequest = SettingsRequest(section: source ?? model.source)
    }

    private func connectDrive() {
        cancelPending()
        if model.googleConfigured {
            Task { await model.connectDrive() }
        } else {
            settings(.drive)
        }
    }

    #if os(iOS)
    // Read and consume just the Share extension's pending item. No polling,
    // clipboard inspection, URL callbacks or shared access to app secrets.
    nonisolated static func takeSharedText() async -> String? {
        let key: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: "Keyline.Incoming",
                                  kSecAttrAccount as String: "next"]
        var query = key
        query[kSecReturnData as String] = true
        query[kSecReturnAttributes as String] = true
        var raw: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &raw) == errSecSuccess,
              let values = raw as? [String: Any],
              let data = values[kSecValueData as String] as? Data else { return nil }
        guard SecItemDelete(key as CFDictionary) == errSecSuccess,
              let date = values[kSecAttrModificationDate as String] as? Date,
              date.timeIntervalSinceNow > -86400, data.count <= 3500 else { return nil }
        return String(data: data, encoding: .utf8)
    }
    #endif

    @ViewBuilder
    private var sourceActions: some View {
        Button("Actions for Clipboard", systemImage: "doc.on.clipboard") {
            #if os(macOS)
            let value = NSPasteboard.general.string(forType: .string)
            #else
            let value = UIPasteboard.general.string
            #endif
            if !model.sendText(value ?? "") { model.actionError = "Copy some text or a web link first (up to 8 KB)." }
        }
        .keyboardShortcut("v", modifiers: [.command, .shift])
        Button("Add Folder", systemImage: "folder.badge.plus") { pick(.folder) }
        Button("Pin Files", systemImage: "pin") { pick(.documents) }
        Button("Add a writable folder", systemImage: "folder.badge.gearshape") { pick(.copyFolder) }
        if model.account == nil {
            Button(model.googleConfigured ? "Connect Google Drive" : "Set up Google Drive",
                   systemImage: "person.crop.circle", action: connectDrive)
                .disabled(model.driveBusy)
        }
        if model.hasFileGrants || model.account != nil {
            let title = model.account == nil ? "Refresh Files" : model.hasFileGrants ? "Refresh Files and Drive" : "Refresh Drive"
            Button(title, systemImage: "arrow.clockwise") {
                Task { await model.refreshFileSources() }
            }
            .disabled(model.driveBusy || model.refreshingFiles)
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.turn.down.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(launcherTeal, in: RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            Text("Keyline")
                .font(.system(.headline, design: .monospaced))
                .lineLimit(1).minimumScaleFactor(0.75)
                .accessibilityAddTraits(.isHeader)
                #if DEBUG && targetEnvironment(simulator) && os(iOS)
                .accessibilityIdentifier("keyline-smoke-\(model.smokeStatus)")
                .accessibilityValue(model.smokeTiming)
                #endif
            Spacer()
            if model.ready { headerControls }
        }
        .frame(minHeight: 44)
    }

    @ViewBuilder
    private var headerControls: some View {
        if model.navigationLoading || model.driveBusy || model.refreshingFiles || activeOperation != nil {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(model.driveBusy ? "Updating Google Drive" : model.folderBusy ? "Refreshing Files" : "Loading selection")
        }
        if model.sendTitle == nil {
            Menu {
                sourceActions
            } label: {
                Image(systemName: "plus").font(.system(size: 17)).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            #if os(macOS)
            .menuStyle(.borderlessButton)
            #endif
            .fixedSize()
            .accessibilityLabel("Add or refresh files")
            .help("Add or refresh files")
            Button {
                cancelPending()
                model.toggleBrowse()
            } label: {
                Image(systemName: model.browsing ? "magnifyingglass" : "folder")
                    .font(.system(size: 17))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(model.browsing ? accent : .secondary)
            #if os(iOS)
            .keyboardShortcut("b", modifiers: .command)
            #endif
            .help(model.browsing ? "Back to search" : "Browse folders")
            .accessibilityLabel(model.browsing ? "Back to search" : "Browse folders")
        }
        Button {
            settings()
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 17))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .keyboardShortcut(",", modifiers: .command)
        .help("Sources and settings")
        .accessibilityLabel("Sources and settings")
    }

    private var search: some View {
        HStack(spacing: 6) {
            Image(systemName: model.sendTitle != nil ? "arrow.turn.up.right" : "magnifyingglass")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(accent)
                .accessibilityHidden(true)
            LauncherSearchField(
                text: Binding(get: { model.editorText }, set: { text in
                    if text != model.editorText {
                        cancelPending()
                        model.editorText = text
                    }
                }),
                placeholder: model.searchPlaceholder,
                focusRequest: model.focusRequest,
                submit: { _ = request(.open) },
                move: { offset in cancelPending(); model.move(offset) },
                escape: escape,
                tab: { request(.send) },
                enterFolder: { request(.browse) },
                leaveFolder: { cancelPending(); return model.goBack() },
                cancelSend: { cancelPending(); return model.cancelSend() },
                preview: { _ = request(.preview) }
            )
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 44, minHeight: 44)
            if !model.editorText.isEmpty {
                Button {
                    cancelPending()
                    model.editorText = ""
                    model.refocus()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
            if model.ready && model.isGlobalSearch && !model.preparingDestinations {
                Button(action: model.toggleFullText) {
                    HStack(spacing: 4) {
                        if dynamicTypeSize.isAccessibilitySize {
                            Image(systemName: model.searchesFullText ? "doc.text.fill" : "doc.text")
                        } else {
                            if model.searchesFullText { Image(systemName: "checkmark") }
                            Text(model.searchesFullText ? "Full Text" : "Titles")
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .foregroundStyle(model.searchesFullText ? accent : .secondary)
                    .background(model.searchesFullText ? accent.opacity(0.12) : .clear, in: Capsule())
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                #if os(iOS)
                .keyboardShortcut("f", modifiers: [.command, .shift])
                #endif
                .accessibilityLabel("Full Text")
                .accessibilityInputLabels([Text("Full Text"), Text("Titles")])
                .accessibilityValue(model.searchesFullText ? "On" : "Off")
                .accessibilityHint(model.searchesFullText ? "Switch to titles only" : "Include contents of added files and connected accounts")
                #if os(macOS)
                .help(model.searchesFullText ? "Switch to titles only" : "Include contents of added files and connected accounts. Spotlight always matches names only.")
                #endif
            }
            if compact && model.ready {
                Menu {
                    if model.sendTitle == nil {
                        Button(model.browsing ? "Back to search" : "Browse folders", systemImage: "folder") {
                            cancelPending()
                            model.toggleBrowse()
                        }
                        .keyboardShortcut("b", modifiers: .command)
                        sourceActions
                    }
                    Button("Sources and settings", systemImage: "gearshape") { settings() }
                        .keyboardShortcut(",", modifiers: .command)
                } label: {
                    Image(systemName: "ellipsis.circle").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Launcher actions")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, compact ? 1 : 5)
        .background(surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(accent.opacity(0.45)))
    }

    private var fileOnboarding: some View {
        setupCard("Search Files", icon: "folder") {
            #if os(macOS)
            Text("Index a folder’s filenames for search, browsing and Quick Look.")
                .foregroundStyle(.secondary)
            #else
            Text("Choose a folder or pin documents from Files.")
                .foregroundStyle(.secondary)
            #endif
            let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading))
                : AnyLayout(HStackLayout(spacing: 10))
            layout {
                Button("Add Folder", systemImage: "folder.badge.plus") { pick(.folder) }
                    .launcherPrimaryButton()
                Button("Pin Files", systemImage: "pin") { pick(.documents) }
                    .buttonStyle(.bordered)
            }
            if showDriveSetup {
                Divider()
                Button(model.googleConfigured ? "Sign in with Google" : "Set up Google Drive",
                       systemImage: "externaldrive", action: connectDrive)
                    .frame(minHeight: 44)
            }
        }
    }

    private func setupCard<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            content()
                .font(.footnote)
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.primary.opacity(0.06)))
    }

    private func pick(_ choice: FileChoice) {
        cancelPending()
        #if os(macOS)
        if choice != .documents {
            MacFolderPicker.choose(writable: choice == .copyFolder) { url in
                model.refocus()
                Task { await model.addFolder(url, writable: choice == .copyFolder) }
            }
            return
        }
        #endif
        fileChoice = choice
        pickingFiles = true
    }

    private func handleSelection(_ result: Result<[URL], Error>) {
        model.refocus()
        do {
            let urls = try result.get()
            guard let first = urls.first else { return }
            let choice = fileChoice
            Task {
                if choice == .documents { await model.addFiles(urls) }
                else { await model.addFolder(first, writable: choice == .copyFolder) }
            }
        } catch CocoaError.userCancelled {
            return
        } catch {
            model.actionError = error.localizedDescription
        }
    }

    @ViewBuilder
    private var controls: some View {
        #if os(iOS)
        if !compact && !model.preparingDestinations && !model.results.isEmpty &&
            (model.hasQuery || model.sendTitle != nil || !showFileSetup) && !dynamicTypeSize.isAccessibilitySize {
            let single = model.results.count == 1 && model.selected != nil
            HStack(spacing: 0) {
                if model.sendTitle != nil {
                    Button {
                        cancelPending()
                        _ = model.goBack()
                    } label: {
                        Image(systemName: "chevron.backward").frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Back one step")
                    .buttonStyle(.plain)
                }
                footer
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !single {
                    stepButton(-1, icon: "chevron.up", label: "Previous result")
                    stepButton(1, icon: "chevron.down", label: "Next result")
                }
                let choosing = model.sendTitle != nil
                Button {
                    _ = request(choosing ? .open : .send)
                } label: {
                    HStack(spacing: 7) {
                        if single {
                            Text(choosing ? "Choose" : "Actions")
                                .font(.subheadline.weight(.semibold))
                        }
                        Image(systemName: choosing ? "return" : "arrow.right.to.line")
                            .font(.system(size: 16, weight: .semibold))
                    }
                    .padding(.horizontal, single ? 13 : 0)
                    .frame(minWidth: 48, minHeight: 36)
                    .foregroundStyle(accent)
                    .background(accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
                    .frame(minWidth: 52, minHeight: 44)
                    .fixedSize()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(choosing ? "Choose action" : "Tab to actions")
                .disabled(model.navigationLoading || model.selected == nil ||
                          (!choosing && !(model.selected.map(model.canSend) ?? false)))
            }
        } else { footer }
        #else
        footer
        #endif
    }

    #if os(iOS)
    private func stepButton(_ offset: Int, icon: String, label: String) -> some View {
        Button {
            cancelPending()
            model.move(offset)
        } label: {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(label)
        .buttonStyle(.plain)
        .disabled(model.selectedID != nil &&
                  model.selectedID == (offset < 0 ? model.results.first?.id : model.results.last?.id))
    }
    #endif

    private var navigationBar: some View {
        HStack(spacing: 9) {
            Button {
                cancelPending()
                _ = model.goBack()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(accent)
            .accessibilityLabel("Back")
            .disabled(!model.canGoBack)
            if let sendTitle = model.sendTitle ?? (model.preparingDestinations ? model.selected?.title : nil) {
                Image(systemName: model.sendIcon ?? "doc")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(accent)
                    .frame(width: 32, height: 32)
                    .background(accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(sendTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Label(model.destinationTitle, systemImage: "arrow.turn.down.right")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(accent)
                        .lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 2)
                if model.navigationLoading { ProgressView().controlSize(.small) }
                Button("Cancel") { _ = model.cancelSend() }
                    .buttonStyle(.plain)
                    .foregroundStyle(accent)
                    .frame(minWidth: 44, minHeight: 44)
                    .fixedSize()
            } else {
                Text(model.browseTitle)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
    }

    private var sourcePicker: some View {
        HStack(spacing: 4) {
            sourceTabs
            Menu {
                Button("All") { selectSource(nil) }
                ForEach([SettingsGroup.cloud, .local], id: \.self) { group in
                    Section(group.title) {
                        ForEach(group.filters, id: \.self) { source in
                            Button(source.title) { selectSource(source) }
                        }
                        if group == .local && model.showExamples {
                            Button(SearchSource.sample.title) { selectSource(.sample) }
                        }
                    }
                }
            } label: {
                Image(systemName: "chevron.down.circle")
                    .font(.system(size: 16))
                    #if os(iOS)
                    .frame(width: 40, height: compact ? 36 : 44)
                    #else
                    .frame(width: 32, height: 32)
                    #endif
                    .contentShape(Rectangle())
            }
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("All search filters")
            .help("All search filters")
            #if os(macOS)
            .menuStyle(.borderlessButton)
            #endif
        }
    }

    private func selectSource(_ source: SearchSource?) {
        cancelPending()
        model.source = source
        model.refocus()
    }

    private var sourceTabs: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    sourceButton(nil).id("all")
                    ForEach(SettingsGroup.tabs(selected: model.source), id: \.self) { source in
                        sourceButton(source).id(source.rawValue)
                    }
                }
            }
            .scrollIndicators(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: model.source, initial: true) { _, source in
                scroll.scrollTo(source?.rawValue ?? "all")
            }
            .onChange(of: model.launchRequest) { _, _ in scroll.scrollTo("all") }
        }
    }

    private func sourceButton(_ source: SearchSource?) -> some View {
        let selected = source == model.source
        let label = source?.title ?? "All"
        return Button {
            selectSource(source)
        } label: {
            Text(source == .drive ? "Drive" : label)
                .font(.subheadline.weight(selected ? .semibold : .medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .foregroundStyle(selected ? accent : .secondary)
                .background(selected ? accent.opacity(0.12) : Color.clear, in: Capsule())
                #if os(iOS)
                .frame(minHeight: compact ? 36 : 44)
                #endif
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var resultList: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 4) {
                    if let incoming = model.incomingItem, model.isGlobalSearch, model.source == nil, !model.hasQuery {
                        handoffRow(incoming).id("handoff")
                    }
                    if showFileSetup {
                        fileOnboarding.padding(.bottom, 8).id("source-setup")
                    }
                    if model.results.isEmpty && !showFileSetup { emptyResults }
                    ForEach(model.results) { item in
                        resultRow(item)
                            .id(item.id)
                    }
                    onlineSearchOptions
                }
            }
            .scrollDismissesKeyboard(.interactively)
            #if os(macOS) || targetEnvironment(simulator)
            .onChange(of: model.query) { _, text in
                DispatchQueue.main.async { model.listUpdated(for: text) }
            }
            #endif
            #if os(iOS)
            .refreshable { await model.refreshFileSources() }
            #endif
            .onChange(of: model.incomingItem?.id) { _, id in
                if id != nil && model.isGlobalSearch && !model.hasQuery && model.source == nil &&
                    model.selectedID == model.results.first?.id {
                    scroll.scrollTo("handoff", anchor: .top)
                }
            }
            // A fresh query can keep the same winner, even if the user
            // has scrolled it offscreen. Keep Return's destination visible.
            .onChange(of: scrollTarget) { old, new in
                let first = model.results.first?.id
                if model.incomingItem != nil && model.isGlobalSearch && !model.hasQuery && model.source == nil &&
                    (new.id == nil || new.id == first) {
                    scroll.scrollTo("handoff", anchor: .top)
                } else if showFileSetup && (new.id == nil || (new.id == first && !model.hasQuery)) {
                    scroll.scrollTo("source-setup", anchor: .top)
                } else if let id = new.id ?? first {
                    scroll.scrollTo(id, anchor: old.context != new.context && id == first ? .top : nil)
                }
            }
        }
    }

    private func handoffRow(_ item: SearchItem) -> some View {
        HStack(spacing: 8) {
            Button(action: model.revealHandoff) {
                HStack(spacing: 11) {
                    Image(systemName: "arrow.right.square")
                        .foregroundStyle(accent)
                        .frame(width: 35, height: 35)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("From \(model.peerLabel)").font(.caption.weight(.semibold)).foregroundStyle(accent)
                        Text(item.title).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }
            .accessibilityLabel("Show \(item.title) from \(model.peerLabel)")
            Button(action: model.dismissHandoff) {
                Image(systemName: "xmark").foregroundStyle(.secondary).frame(width: 44, height: 44)
            }
            .accessibilityLabel("Dismiss handoff")
        }
        .padding(8)
        .buttonStyle(.plain)
        .background(surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(accent.opacity(0.3)).allowsHitTesting(false))
    }

    private func resultTint(_ source: SearchSource) -> Color {
        switch source {
        case .drive, .bookmark, .safari: .blue
        case .mail, .contacts, .shortcuts: .indigo
        case .calendar, .reminders: colorScheme == .dark ? .orange : Color(red: 0.57, green: 0.30, blue: 0.12)
        default: accent
        }
    }

    private func resultRow(_ item: SearchItem) -> some View {
        let selected = model.selectedID == item.id
        let learned = selected && model.learnedTarget == item.id
        let favorite = model.isGlobalSearch && model.isFavorite(item)
        let recent = model.isGlobalSearch && !model.hasQuery && !favorite && model.isRecent(item)
        let suggested = model.isSuggested(item)
        let canSend = model.canSend(item)
        let canEnter = model.canEnterFolder(item)
        let tint = resultTint(item.source)
        let detail = item.detail.isEmpty ? item.source.title : item.detail
        return HStack(spacing: 2) {
            Button {
                guard activeOperation == nil else { return }
                cancelPending()
                if !model.enterFolder(item) { open(item) }
            } label: {
                HStack(spacing: 11) {
                    Image(systemName: item.icon)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(tint)
                        .frame(width: 35, height: 35)
                        .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 9))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title)
                            .font(.body.weight(selected ? .semibold : .medium))
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                            .truncationMode(item.source == .files && !item.isFolder ? .middle : .tail)
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    if favorite || recent || suggested {
                        Image(systemName: favorite ? "star.fill" : "clock")
                            .font(.caption)
                            .foregroundStyle(favorite || suggested ? accent : .secondary)
                            .help(suggested ? "Frequently used with this type of item" : favorite ? "Favorite" : "Recently opened")
                            .accessibilityHidden(true)
                    }
                    if learned {
                        Image(systemName: "pin.fill")
                            .font(.caption)
                            .foregroundStyle(accent)
                            .accessibilityHidden(true)
                    }
                    if canEnter || model.hasNextStep(item) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(accent)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.leading, 9)
                .padding(.trailing, canSend ? 3 : 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .accessibilityLabel(item.title)
            .accessibilityValue(detail + (favorite ? ", favorite" : recent ? ", recent" : "")
                                + (suggested ? ", suggested destination" : "")
                                + (learned ? ", learned abbreviation" : ""))
            #if os(iOS)
            if model.sendTitle == nil && !item.isFolder && item.source != .apps &&
                (!dynamicTypeSize.isAccessibilitySize || selected) {
                Button { _ = preview(item) } label: {
                    Image(systemName: "eye").font(.system(size: 16))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(selected ? accent : Color.secondary)
                .accessibilityLabel("Quick Look for \(item.title)")
            }
            #endif
            if canSend {
                Button {
                    cancelPending()
                    _ = model.beginSend(item)
                } label: {
                    Image(systemName: "arrow.turn.up.right")
                        .font(.system(size: 14, weight: .medium))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(selected ? accent : Color.secondary)
                .help("Actions (Tab)")
                .accessibilityLabel("Actions for \(item.title)")
            }
        }
        .background(selected ? accent.opacity(0.11) : surface.opacity(0.65), in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 11)
                    .strokeBorder(accent.opacity(0.30))
                    .allowsHitTesting(false)
            }
        }
        .contextMenu {
            if model.sendTitle == nil {
                if item.source == .files && !item.isFolder {
                    let marked = model.markedFiles.contains { $0.id == item.id }
                    Button(marked ? "Deselect file" : "Select for sharing", systemImage: marked ? "minus.circle" : "checkmark.circle") {
                        model.markFile(item)
                    }
                }
                Button("Quick Look", systemImage: "eye") { _ = preview(item) }
                if item.id.hasPrefix("fastmail:"), let url = item.mailMessageURL, MailMessageLink.isValid(url) {
                    Link("Open in Apple Mail", destination: url)
                }
                if let name = item.shortcutName, let editor = ShortcutCatalog.editorURL(for: name) {
                    Link("Show in Shortcuts", destination: editor)
                    if name.lowercased() == "1tht" {
                        Toggle("Use 1THT for links", isOn: Binding(
                            get: { model.shortcutInput(for: name) == .text },
                            set: { model.setShortcutInput($0 ? .text : .off, for: name) }
                        ))
                    } else {
                        Menu("Input from Tab", systemImage: "arrow.right.to.line") {
                            ForEach(ShortcutInput.allCases, id: \.rawValue) { policy in
                                Button {
                                    model.setShortcutInput(policy, for: name)
                                } label: {
                                    if model.shortcutInput(for: name) == policy {
                                        Label(policy.label, systemImage: "checkmark")
                                    } else {
                                        Text(policy.label)
                                    }
                                }
                            }
                        }
                    }
                }
                if canEnter {
                    Button("Open in Default App", systemImage: "arrow.up.right.square") { open(item) }
                }
            }
            if model.isGlobalSearch {
                Button(favorite ? "Remove from Favorites" : "Add to Favorites",
                       systemImage: favorite ? "star.slash" : "star") {
                    cancelPending()
                    model.toggleFavorite(item)
                }
                if model.learnedTarget == item.id {
                    Button("Forget abbreviation", systemImage: "pin.slash") { forgetAbbreviation() }
                } else if model.hasQuery {
                    Button("Use for this abbreviation", systemImage: "pin") {
                        cancelPending()
                        model.prefer(item)
                    }
                }
                if !model.searchesFullText {
                    Button("Assign abbreviation…", systemImage: "character.cursor.ibeam") {
                        cancelPending()
                        abbreviationInput = ""
                        abbreviationItem = item
                    }
                }
            }
            if canSend {
                Button("Actions", systemImage: "arrow.turn.up.right") {
                    cancelPending()
                    _ = model.beginSend(item)
                }
            }
        }
    }

    @ViewBuilder
    private var bookmarkSetup: some View {
        if model.bookmarkBusy {
            ProgressView("Reading bookmarks…").controlSize(.small)
        } else {
            Text("Search Safari bookmarks").font(.headline)
            #if os(macOS)
            if model.liveSafariBookmarks {
                Text(model.bookmarkIssue?.localizedDescription ?? "Save a bookmark in Safari to find it here.")
                    .foregroundStyle(.secondary)
            } else if model.platformExtras {
                Text("Include bookmarks and Favorites from this Mac.").foregroundStyle(.secondary)
                Button("Search live Safari bookmarks") {
                    Task { await model.setLiveSafariBookmarks(true) }
                }
                .launcherPrimaryButton()
            }
            #else
            Text("Import your bookmarks and Favorites from a Safari export.").foregroundStyle(.secondary)
            #endif
            Button("Bookmark settings") { settings(.bookmark) }
                #if os(iOS)
                .launcherPrimaryButton()
                #endif
        }
    }

    @ViewBuilder
    private var onlineSearchOptions: some View {
        if model.isGlobalSearch, !model.searchesFullText,
           model.source == nil || model.source == .files,
           model.query.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 {
            let drive = model.account != nil && (model.driveCoveragePartial || model.driveBusy ||
                !model.results.contains { $0.source == .drive })
            let mail = model.source == nil && (model.mailUsername != nil || model.fastmail.username != nil)
            if drive || mail {
                HStack(spacing: 16) {
                    Text("Search online").foregroundStyle(.secondary)
                    if drive {
                        Button("Drive") { selectSource(.drive) }
                            .accessibilityLabel("Search Google Drive online")
                    }
                    if mail {
                        Button("Mail") { selectSource(.mail) }
                            .accessibilityLabel("Search mail online")
                    }
                }
                .font(.callout)
                .buttonStyle(.borderless)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .padding(.horizontal, 16)
            }
        }
    }

    private var lookupLabel: String {
        if model.searchesFullText { return "Searching contents…" }
        return model.source == .drive ? "Checking Drive online…" : "Checking mail subjects…"
    }

    private var emptyResults: some View {
        VStack(alignment: .leading, spacing: 9) {
            if model.sendTitle != nil {
                Text(model.navigationLoading ? "Loading actions…" : "No matching actions")
                    .font(.headline)
            } else if model.browsing {
                Text(model.hasQuery ? "No matching items" : model.browseAtRoot ? "Add a folder to get started" : "This folder is empty")
                    .font(.headline)
            } else if model.source == .files && !model.hasQuery {
                #if os(macOS)
                Text("Search Files").font(.headline)
                Text(model.platformExtras && model.spotlightScope != .off
                     ? "Search by name or initials. Add a folder to include files Spotlight misses."
                     : "Choose the same iCloud Drive folder on both devices to search its files.")
                    .foregroundStyle(.secondary)
                #else
                if model.folderBusy {
                    ProgressView("Reading filenames…")
                } else if model.hasFileGrants {
                    Text(model.folderWarning ?? "These folders are empty.").foregroundStyle(.secondary)
                }
                #endif
            } else if model.source == .mail && needsMailSetup {
                mailSetup
            } else if model.source == .bookmark && model.searchableBookmarks == 0 {
                bookmarkSetup
            } else if model.source == .safari && model.searchableHistory == 0 {
                #if os(macOS)
                if model.liveSafariHistory {
                    Text(model.safariBusy ? "Reading Safari history…" : "No Safari history available").font(.headline)
                    if let message = model.safariLiveMessage {
                        Text(message).foregroundStyle(.secondary)
                    }
                } else {
                    Text("Import Safari history").font(.headline)
                    if model.platformExtras {
                        Text("For live history, choose Mac-Only Sources in settings.").foregroundStyle(.secondary)
                    }
                }
                #else
                Text("Import Safari history").font(.headline)
                #endif
                if !model.safariBusy {
                    Button("Open settings") { settings() }
                        .launcherPrimaryButton()
                }
            } else if model.source == .calendar {
                if model.calendarAccess != .fullAccess {
                    Text("Search Calendar").font(.headline)
                    Text("Allow access to search events. New events are saved only when you choose Create.")
                        .foregroundStyle(.secondary)
                    CalendarControls(model: model).launcherPrimaryButton()
                } else if model.calendarBusy {
                    ProgressView("Reading calendar events…")
                } else {
                    Text(model.calendarCount == 0 ? "No events in this date range" : "No matching events")
                        .font(.headline)
                    Text("Keyline searches the past 90 days and the next year in Apple Calendar.")
                        .foregroundStyle(.secondary)
                    CalendarControls(model: model)
                }
            } else if model.source == .contacts && !model.contactsAllowed {
                Text("Enable Contacts search").font(.headline)
                Button("Allow Contacts access") { Task { await model.enableContacts() } }
                    .launcherPrimaryButton()
            } else if model.source == .reminders && !model.remindersAllowed {
                Text("Enable Reminders search").font(.headline)
                Button("Allow Reminders access") { Task { await model.enableReminders() } }
                    .launcherPrimaryButton()
            } else if model.source == .shortcuts && model.shortcutCount == 0 {
                Text("Search Apple Shortcuts").font(.headline)
                #if os(macOS)
                if !model.platformExtras {
                    Text("Add the names of shortcuts you use on both devices.").foregroundStyle(.secondary)
                } else if model.shortcutBusy {
                    ProgressView("Reading shortcut names…")
                } else {
                    Text(model.shortcutMessage ?? "Index your shortcuts by name. Return runs the selected shortcut.")
                        .foregroundStyle(.secondary)
                    Button(model.shortcutCatalog.automatic ? "Refresh Shortcuts" : "Index My Shortcuts") {
                        Task {
                            if model.shortcutCatalog.automatic { await model.refreshShortcuts(force: true) }
                            else { await model.setShortcutIndexing(true) }
                        }
                    }
                    .launcherPrimaryButton()
                }
                #else
                Text("Add names from the Shortcuts app, then tap a result to run it.").foregroundStyle(.secondary)
                #endif
                Button("Shortcut settings") { settings(.shortcuts) }
            } else if model.source == .apps && !model.hasQuery {
                Text("No apps indexed").font(.headline)
                Button("Open settings") { settings() }
                    .launcherPrimaryButton()
            } else if model.source == .drive && model.account == nil {
                if model.driveBusy {
                    ProgressView("Connecting Google Drive…")
                } else {
                    #if os(macOS)
                    if !model.platformExtras {
                        Text(model.driveMessage ?? "Search Drive files and folders by title, even when offline.")
                            .foregroundStyle(.secondary)
                    } else if model.folderBusy && model.hasFileGrants {
                        ProgressView("Reading local Drive titles…").controlSize(.small)
                    } else {
                        Text(model.hasQuery ? "No matching local Drive titles" : "Search Google Drive for desktop")
                            .font(.headline)
                        Text("Add My Drive in Finder to search local titles, or connect Google to include cloud-only files.")
                            .foregroundStyle(.secondary)
                        Button("Add Folder", systemImage: "folder.badge.plus") { pick(.folder) }
                    }
                    #else
                    Text(model.driveMessage ?? "Search Drive files and folders by title, even when offline.")
                        .foregroundStyle(.secondary)
                    #endif
                    Button(model.googleConfigured ? "Connect Google Drive" : "Set up Google Drive", action: connectDrive)
                        .launcherPrimaryButton()
                }
            } else if model.lookupInProgress {
                ProgressView(lookupLabel).controlSize(.small)
            } else if model.initialLoad || model.folderBusy && model.hasFileGrants && model.source == .files {
                ProgressView("Loading indexed items…").controlSize(.small)
            } else if searchingMail {
                ProgressView("Searching Mail…").controlSize(.small)
            } else if searchingFileIndex {
                ProgressView("Searching Spotlight…").controlSize(.small)
            } else {
                Text(model.driveBusy && model.driveCount == 0 ? "Building your Drive index…"
                     : model.hasQuery ? "No matching items" : "No indexed items")
                    .font(.headline)
                if model.hasQuery {
                    Text("Try initials or another part of the name.").foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if preparing != nil {
                Text("Preparing document…").foregroundStyle(.secondary)
                Button("Cancel") { cancelPending() }
            } else if pendingAction != nil {
                Text("Finding your saved match…").foregroundStyle(.secondary)
                Button("Cancel") { cancelPending() }
            } else if model.missingSelection {
                if model.lookupInProgress || searchingMail || searchingFileIndex {
                    ProgressView("Finding selection…").controlSize(.small)
                } else {
                    Text(model.results.isEmpty ? "Selection unavailable" : "Selection unavailable. Choose another result.")
                        .foregroundStyle(.secondary)
                }
            } else if model.missingLearnedTarget {
                if model.resolvingLearnedTarget {
                    ProgressView("Finding saved match…").controlSize(.small)
                } else {
                    Text("Saved match unavailable").foregroundStyle(.secondary)
                    Button("Forget abbreviation") { forgetAbbreviation() }
                        .buttonStyle(.plain)
                        .foregroundStyle(accent)
                        .padding(.vertical, 8)
                }
            } else if let status = model.actionStatus {
                Text(status).foregroundStyle(accent).lineLimit(1)
            } else if model.isChoosingCopyFolder {
                Text("Choose Copy here to confirm").foregroundStyle(.secondary)
            } else if model.sendTitle != nil {
                #if os(iOS)
                Text(model.destinationHint).foregroundStyle(.secondary)
                #else
                Text("Type to filter").foregroundStyle(.secondary)
                #endif
            } else if model.lookupInProgress {
                ProgressView().controlSize(.small).accessibilityLabel(lookupLabel)
            } else if searchingMail {
                ProgressView().controlSize(.small).accessibilityLabel("Searching Mail")
            } else if searchingFileIndex {
                ProgressView().controlSize(.small).accessibilityLabel("Searching Spotlight")
            } else if let message = model.lookupStatus {
                Text(message).foregroundStyle(.secondary)
            } else if let message = fileIndexStatus {
                Text(message).foregroundStyle(.secondary)
            } else if model.folderWarning != nil && (model.source == nil || model.source == .files) {
                Button(model.showingCachedFiles ? "Using cached titles · Check Files" : "Check folder access") {
                    settings(.files)
                }
                .buttonStyle(.plain).foregroundStyle(accent)
            } else if model.folderBusy && model.hasFileGrants {
                Text(model.showingCachedFiles ? "Searching saved titles · Refreshing…" : "Refreshing Files…")
                    .foregroundStyle(.secondary)
            } else if model.showingOnlineDriveResults {
                if let message = model.driveMessage {
                    Button("Online · Check index") { settings(.drive) }
                        .buttonStyle(.plain)
                        .help(message)
                        .foregroundStyle(accent)
                } else {
                    Text("Online results").foregroundStyle(.secondary)
                }
            } else if model.driveOffline, model.source == nil || model.source == .drive || model.source == .files {
                Button {
                    Task { await model.refreshDrive() }
                } label: {
                    Text("Drive offline · Retry")
                        #if os(iOS)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        #endif
                }
                .buttonStyle(.plain)
                .disabled(model.driveBusy)
                .help(model.driveMessage ?? "")
                .foregroundStyle(accent)
            } else if !model.driveOffline, let message = model.driveMessage, model.source != .drive || model.account != nil {
                Button("Drive needs attention") { settings(.drive) }
                    .buttonStyle(.plain)
                    .help(message)
                    .foregroundStyle(.secondary)
            } else if model.account != nil && model.source == .drive {
                Text(model.driveCount == 1 ? "1 Drive item" : "\(model.driveCount.formatted()) Drive items")
                    .foregroundStyle(.secondary)
            } else if model.hasQuery, let position = model.results.firstIndex(where: { $0.id == model.selectedID }) {
                #if os(iOS)
                Text(model.results.count == 1 ? "1 result" : "\(position + 1) of \(model.results.count)")
                    .monospacedDigit().foregroundStyle(.secondary)
                #endif
            }
            Spacer()
            #if os(macOS)
            if model.sendTitle != nil {
                Text("↑↓ select  ·  ← back  ·  ↵ choose  ·  esc cancel").foregroundStyle(.secondary)
            } else if model.browsing {
                Text("← back  ·  → browse  ·  ⇧↵ Quick Look  ·  ↵ open").foregroundStyle(.secondary)
            } else if hotKeyLabel != nil, let selected = model.selected {
                let action = selected.shortcutName == nil ? "↵ open" : "↵ run shortcut"
                let send = model.canSend(selected) ? "  ·  ⇥ actions" : ""
                Text("⇧↵ Quick Look  ·  \(action)\(send)").foregroundStyle(.secondary)
            }
            #endif
        }
        .font(.caption)
    }

    @ViewBuilder
    private var mailSetup: some View {
        if searchingMail {
            ProgressView("Reading Mail…").controlSize(.small)
        } else {
            Text("Search Mail").font(.headline)
            #if os(macOS)
            Text(!model.platformExtras ? "Connect Fastmail or iCloud Mail to search your messages." : model.appleMailIssue?.localizedDescription ?? (model.useAppleMail
                 ? "Let Mail finish syncing, then refresh Apple Mail in Mac-Only Sources."
                 : "Connect Fastmail or iCloud Mail. For local Apple Mail, choose Mac-Only Sources in settings."))
                .foregroundStyle(.secondary)
            #else
            Text("Connect Fastmail or iCloud Mail to search your messages.").foregroundStyle(.secondary)
            #endif
            Button("Mail settings") { settings(.mail) }.launcherPrimaryButton()
        }
    }

    private var needsMailSetup: Bool {
        guard model.fastmail.username == nil, model.mailUsername == nil, !model.lookupInProgress else { return false }
        #if os(macOS)
        return model.appleMailCount == 0 && !model.appleMailSearching
        #else
        return true
        #endif
    }

    private var searchingMail: Bool {
        if model.fastmail.searching { return true }
        guard model.source == .mail else { return false }
        #if os(macOS)
        if model.appleMailSearching || model.appleMailBusy { return true }
        #endif
        return model.mailBusy || model.fastmail.busy
    }

    private var searchingFileIndex: Bool {
        #if os(macOS)
        model.spotlightScope != .off && model.spotlightSearching
        #else
        false
        #endif
    }

    private var fileIndexStatus: String? {
        if let message = model.fastmail.searchMessage { return message }
        if model.source == .mail, let message = model.fastmail.message { return message }
        #if os(macOS)
        if model.source == .mail {
            return model.appleMailSearchMessage ?? model.appleMailIssue?.localizedDescription
        }
        return model.spotlightStatus
        #else
        return nil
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
        if preparing != nil || pendingAction != nil { cancelPending(); return }
        if model.cancelSend() { return }
        if model.navigationLoading {
            _ = model.goBack()
        } else if !model.query.isEmpty {
            model.query = ""
        } else if !model.goBack() {
            dismiss()
        }
    }

    private func cancelPending() {
        pendingAction = nil
        if let task = preparing?.task {
            // A provider may take time to acknowledge cancellation. Release the
            // interaction immediately and ignore any late error from this task.
            preparing = nil
            activeOperation = nil
            task.cancel()
        }
    }

    private func forgetAbbreviation() {
        cancelPending()
        model.forgetAbbreviation()
    }

    private func request(_ action: SelectionAction) -> Bool {
        guard previewURL == nil, abbreviationItem == nil, model.planDraft == nil else { return false }
        // Ignore repeated shortcuts while a document is being prepared.
        if activeOperation != nil { return action == .preview || action == .send }
        // Keyboard actions must never fall through to a temporary first row
        // while a provider is still resolving the learned result.
        if let item = model.selected { return perform(action, on: item) }
        if model.missingSelection { return true }
        guard model.isGlobalSearch, let target = model.learnedTarget, !model.navigationLoading else { return false }
        cancelPending()
        guard model.resolvingLearnedTarget else { return true }
        pendingAction = PendingAction(action: action, target: target, context: searchContext)
        return true
    }

    private func resumePendingAction() {
        guard let pending = pendingAction, let item = model.selected else { return }
        pendingAction = nil
        guard item.id == pending.target, model.learnedTarget == pending.target,
              searchContext == pending.context, model.isGlobalSearch, !model.navigationLoading,
              scenePhase == .active, settingsRequest == nil, abbreviationItem == nil, !pickingFiles else { return }
        _ = perform(pending.action, on: item)
    }

    private func perform(_ action: SelectionAction, on item: SearchItem) -> Bool {
        switch action {
        case .open: open(item); return true
        case .preview: return preview(item)
        case .send:
            cancelPending()
            return model.sendTitle == nil ? model.beginSend(item) : model.advanceDestination(item)
        case .browse:
            cancelPending()
            if model.hasNextStep(item) { return model.advanceDestination(item) }
            return model.enterFolder(item)
        }
    }

    private func finishOperation(_ id: UUID) {
        guard activeOperation == id else { return }
        activeOperation = nil
        preparing = nil
    }

    private func open(_ item: SearchItem) {
        guard activeOperation == nil, !model.navigationLoading, previewURL == nil else { return }
        cancelPending()
        if model.activateNavigationItem(item, onSubject: performSubjectAction) { return }
        openResult(item)
    }

    private func performSubjectAction(_ action: SendChoice.SubjectAction, item: SearchItem) {
        switch action {
        case .open:
            if item.source != .files || !model.enterFolder(item) { openResult(item) }
        case .quickLook:
            _ = preview(item)
        }
    }

    private func openResult(_ item: SearchItem) {
        let context = searchContext
        let learningQuery = model.isGlobalSearch ? context.query : ""
        let operation = UUID()
        activeOperation = operation
        let task = Task {
            defer { finishOperation(operation) }
            do {
                try Task.checkCancellation()
                guard searchContext == context else { return }
                try await openInDefaultApp(item, context: context)
                model.recordOpen(item, query: learningQuery, source: context.source, fullText: context.fullText)
                if searchContext == context {
                    if model.isGlobalSearch { model.reset(refocusSearch: false) }
                    dismiss()
                }
            } catch RecordHandoff.Failure.preview {
                guard !Task.isCancelled, activeOperation == operation, searchContext == context else { return }
                finishOperation(operation)
                _ = preview(item)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, activeOperation == operation else { return }
                model.actionError = error.localizedDescription
            }
        }
        if item.source == .files || item.mailRowID != nil || [.contacts, .calendar, .reminders].contains(item.source) {
            preparing = (task, context)
        }
    }

    private func openInDefaultApp(_ item: SearchItem, context: SearchContext) async throws {
        switch item.source {
        case .files:
            let file = try await model.file(item)
            try Task.checkCancellation()
            guard searchContext == context else { throw CancellationError() }
            #if os(macOS)
            if item.id.hasPrefix("spotlight:") {
                preparing = nil
                try await PlatformHandoff.openSpotlightFile(HandoffPayload(url: file.fileURL, rootURL: file.rootURL))
                return
            }
            #endif
            let document = try await file.preparedForAccess()
            try Task.checkCancellation()
            guard searchContext == context else { throw CancellationError() }
            preparing = nil
            try await PlatformHandoff.openInDefaultApp(HandoffPayload(url: document.fileURL, rootURL: document.rootURL))
        case .apps, .shortcuts:
            guard await ApplicationSource.open(item) else {
                throw OpenResultError.applicationUnavailable(item.title)
            }
        case .calendar, .contacts, .reminders:
            let record = try await RecordHandoff.resolve(item, model: model)
            try Task.checkCancellation()
            guard searchContext == context else { throw CancellationError() }
            preparing = nil
            switch record {
            case .link(let url, let bundleID):
                try await RecordHandoff.open(url, bundleID: bundleID)
            #if os(iOS)
            case .card(let card):
                recordCard = card
            #endif
            }
        case .mail:
            guard model.canOpenMail(item) else { throw OpenResultError.noTarget(item.title) }
            if item.id.hasPrefix("fastmail:") {
                guard let url = item.url else { throw OpenResultError.noTarget(item.title) }
                try await PlatformHandoff.openInDefaultApp(HandoffPayload(url: url, rootURL: nil))
                return
            }
            #if os(macOS)
            if item.mailRowID != nil {
                let url = try await model.appleMailURL(for: item)
                guard searchContext == context else { throw CancellationError() }
                preparing = nil
                try await PlatformHandoff.openInDefaultApp(HandoffPayload(url: url, rootURL: nil))
                return
            }
            #endif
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
    private func preview(_ item: SearchItem) -> Bool {
        guard activeOperation == nil, !model.navigationLoading, model.sendTitle == nil, previewURL == nil else { return false }
        guard item.source != .mail || model.canOpenMail(item) else { return false }
        cancelPending()
        let context = searchContext
        let operation = UUID()
        activeOperation = operation
        let task = Task {
            defer { finishOperation(operation) }
            do {
                try Task.checkCancellation()
                guard searchContext == context else { return }
                if item.source == .files {
                    let file = try await model.file(item).preparedForAccess()
                    try Task.checkCancellation()
                    guard searchContext == context else { return }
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
                } else if item.source != .reminders, let url = item.url, url.isFileURL {
                    previewURL = url
                } else {
                    previewURL = try makeMetadataPreview(item)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, activeOperation == operation else { return }
                #if os(macOS)
                if item.id.hasPrefix("spotlight:"), (error as NSError).code == NSFileReadNoPermissionError {
                    model.actionError = OpenResultError.spotlightPermission.localizedDescription
                    return
                }
                #endif
                model.actionError = error.localizedDescription
            }
        }
        preparing = (task, context)
        return true
    }

    private func makeMetadataPreview(_ item: SearchItem) throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("keyline-preview-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        // Bound the byte length as well as the number of characters.
        // Long emoji titles can otherwise exceed the volume's name limit.
        var filename = ""
        for character in item.title.prefix(80) {
            let part = character == "/" || character == ":" || character.isNewline || character == "\0"
                ? " " : String(character)
            guard filename.utf8.count + part.utf8.count <= 180 else { break }
            filename += part
        }
        if filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { filename = "Preview" }
        let url = folder.appendingPathComponent(filename + ".txt")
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
