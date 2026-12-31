import SwiftUI
#if os(macOS)
import AppKit
import QuickLookUI
#else
import QuickLook
#endif

private let launcherTeal = Color(red: 0.09, green: 0.39, blue: 0.38)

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
    @State private var recordCard: RecordCard?
    #endif
    @ObservedObject private var clipboard = ClipboardAccess.shared
    @State private var actionSubject: ActionSubject?
    @State private var settingsRequest: SettingsRequest?
    @State private var previewURL: URL?
    @State private var temporaryPreviewFolder: URL?
    @State private var previewMessageID: String?
    @State private var activeOperation: UUID?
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

    private var launcher: some View {
        VStack(alignment: .leading, spacing: spacing) {
            if model.sendTitle != nil || model.preparingDestinations { navigationBar }
            search
            // Mount the native field first. Menus and scrolling results
            // can be laid out when source restoration starts on the next pass.
            if model.ready {
                if model.isGlobalSearch && !model.preparingDestinations {
                    if !compact { searchTools }
                } else if model.sendTitle == nil && !model.preparingDestinations {
                    navigationBar
                }
                if model.preparingDestinations {
                    ProgressView("Finding destinations…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else { resultList }
                HStack(spacing: 4) {
                    if model.sendTitle == nil, let selected = model.selected, !model.preparingDestinations {
                        Button {
                            showActions(selected)
                        } label: {
                            Image(systemName: "wand.and.stars").frame(width: 40, height: 40)
                                .contentShape(Rectangle())
                        }
                        .keyboardShortcut("k", modifiers: .command)
                        .accessibilityLabel("Run action")
                        .accessibilityIdentifier("launcher-run-action")
                        .help("Run action (⌘K)")
                        .buttonStyle(.plain).foregroundStyle(accent)
                    }
                    controls
                }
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
        .onChange(of: model.navigationLoading) { _, busy in
            if busy { cancelPending() }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            guard phase == .active else { cancelPending(); return }
            #if os(iOS)
            // An app handoff or an interactive keyboard dismissal can leave
            // the existing field on screen without a first responder.
            guard clipboard.route == nil, settingsRequest == nil, previewURL == nil, recordCard == nil,
                  abbreviationItem == nil, model.planDraft == nil,
                  model.actionError == nil else { return }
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
        // Keep the search field mounted as Quick Look and sheets become ready.
        launcher.background {
            if model.ready { presentations(Color.clear) }
        }
        #else
        presentations(launcher)
        #endif
    }

    private func presentations<Content: View>(_ content: Content) -> some View {
        content
        .onChange(of: model.fastmail.namespace) { _, _ in
            if previewMessageID != nil { previewURL = nil }
        }
        .onChange(of: model.fastmail.message) { _, _ in
            if let id = previewMessageID, !model.canResolveFastmail(id) { previewURL = nil }
        }
        .sheet(item: $actionSubject, onDismiss: model.refocus) { ActionPalette(subject: $0) }
        .sheet(item: $clipboard.route, onDismiss: model.refocus) { route in
            ClipboardView(route: route).tint(accent)
        }
        .onChange(of: model.launchRequest) { _, _ in
            actionSubject = nil
            clipboard.route = nil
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
            Text("Choose an abbreviation for “\(item.title)” in \(model.source?.title ?? "All"). This replaces any existing assignment there.")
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
        let section = source ?? model.source
        settingsRequest = SettingsRequest(section: section?.isLibrary == true ? nil : section)
    }

    private var searchTools: some View {
        HStack(spacing: 4) {
            Menu {
                filterChoices
            } label: {
                HStack(spacing: 5) {
                    Text(model.source?.title ?? "All")
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.bold))
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(accent.opacity(0.10), in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .menuIndicator(.hidden)
            #if os(macOS)
            .menuStyle(.borderlessButton)
            .fixedSize()
            #endif
            .accessibilityLabel("Search filter")
            .accessibilityValue(model.source?.title ?? "All")
            .accessibilityIdentifier("search-filter")
            .help("Filter results by source")
            if model.source != nil {
                Button { selectSource(nil) } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.medium))
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Clear filter")
                .help("Search all sources")
            }
            Spacer(minLength: 0)
            headerControls
        }
    }

    @ViewBuilder
    private var launcherActions: some View {
        if model.sendTitle == nil {
            if model.browsing || model.canBrowseDrive {
                Button(model.browsing ? "Back to search" : "Browse Google Drive",
                       systemImage: model.browsing ? "magnifyingglass" : "folder") {
                    cancelPending()
                    model.toggleBrowse()
                }
                #if os(iOS)
                .keyboardShortcut("b", modifiers: .command)
                #endif
            }
        }
    }

    private func openClipboard(_ route: ClipboardRoute) {
        cancelPending()
        #if os(iOS)
        dismiss()
        #endif
        clipboard.open(route)
    }

    @ViewBuilder
    private var headerControls: some View {
        if model.navigationLoading || model.driveBusy || activeOperation != nil {
            ProgressView()
                .controlSize(.small)
                .accessibilityLabel(model.driveBusy ? "Updating Google Drive" : "Loading selection")
        }
        if model.canBrowseDrive && !model.browsing && (model.source == nil || model.source == .drive) {
            Button {
                cancelPending()
                model.toggleBrowse()
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 17))
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .accessibilityLabel("Browse Google Drive")
            .help("Browse Google Drive")
            #if os(iOS)
            .keyboardShortcut("b", modifiers: .command)
            #endif
        }
        Button { openClipboard(.history) } label: {
            Image(systemName: "clipboard")
                .font(.system(size: 17))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(accent)
        .accessibilityLabel("Clipboard History")
        .accessibilityIdentifier("clipboard-history")
        .help("Clipboard History")
        #if os(iOS)
        .keyboardShortcut("v", modifiers: [.command, .shift])
        #endif
        .contextMenu {
            Button("Search Clipboard", systemImage: "magnifyingglass") { openClipboard(.search) }
            Button("New Text Item", systemImage: "plus") { openClipboard(.newText) }
            Button("Snippet Library", systemImage: "text.book.closed") { openClipboard(.keyboard) }
            #if os(iOS)
            Button("Scan Document", systemImage: "doc.viewfinder") { openClipboard(.scan) }
            #endif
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
            Image(systemName: model.sendTitle != nil ? "arrow.turn.up.right" : "arrow.turn.down.right")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(launcherTeal, in: RoundedRectangle(cornerRadius: 8))
                .padding(.trailing, 4)
                #if DEBUG && targetEnvironment(simulator) && os(iOS)
                .accessibilityLabel("Keyline")
                .accessibilityIdentifier("keyline-smoke-\(model.smokeStatus)")
                .accessibilityValue(model.smokeTiming)
                #else
                .accessibilityHidden(true)
                #endif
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
                .accessibilityHint(model.searchesFullText ? "Switch to titles only" : "Include contents and record details in connected sources")
                #if os(macOS)
                .help(model.searchesFullText ? "Switch to titles only" : "Search file contents, messages and record details in connected sources.")
                #endif
            }
            if compact && model.ready {
                Menu {
                    if model.isGlobalSearch {
                        Menu(model.source?.title ?? "All", systemImage: "line.3.horizontal.decrease") {
                            filterChoices
                        }
                    }
                    launcherActions
                    Button("Clipboard History", systemImage: "clipboard") { openClipboard(.history) }
                    #if os(iOS)
                    Button("Keyboard Library", systemImage: "keyboard") { openClipboard(.keyboard) }
                    #endif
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

    @ViewBuilder
    private var controls: some View {
        #if os(iOS)
        if !compact && !model.preparingDestinations && !model.results.isEmpty &&
            model.selectedID != nil && !dynamicTypeSize.isAccessibilitySize {
            let single = model.results.count == 1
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
                if !compact { headerControls }
            }
        }
    }

    @ViewBuilder
    private var filterChoices: some View {
        Button("All") { selectSource(nil) }
        ForEach(SearchSource.allCases, id: \.self) { source in
            Button(source.title, systemImage: source.icon) { selectSource(source) }
        }
    }

    private func selectSource(_ source: SearchSource?) {
        cancelPending()
        model.source = source
        model.refocus()
    }

    private var resultList: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 4) {
                    if model.results.isEmpty { emptyResults }
                    ForEach(model.results) { item in
                        resultRow(item)
                            .id(item.id)
                    }
                    if model.hasMoreFastmail {
                        Button("More from Fastmail", systemImage: "chevron.down") { model.moreFastmail() }
                            .buttonStyle(.borderless)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.horizontal, 16)
                    }
                    onlineSearchOptions
                }
            }
            .scrollDismissesKeyboard(.interactively)
            #if DEBUG && (os(macOS) || targetEnvironment(simulator))
            .onChange(of: model.query) { _, text in
                DispatchQueue.main.async { model.listUpdated(for: text) }
            }
            #endif
            #if os(iOS)
            .refreshable { await model.refreshSources() }
            #endif
            // A fresh query can keep the same winner, even if the user
            // has scrolled it offscreen. Keep Return's destination visible.
            .onChange(of: scrollTarget) { old, new in
                let first = model.results.first?.id
                if let id = new.id ?? first {
                    scroll.scrollTo(id, anchor: old.context != new.context && id == first ? .top : nil)
                }
            }
        }
    }

    private func resultTint(_ source: SearchSource) -> Color {
        switch source {
        case .drive: .blue
        case .mail: .indigo
        case .contacts: accent
        case .calendar: .red
        case .clipboard: accent
        case .snippets: .indigo
        case .reminders: colorScheme == .dark ? .orange : Color(red: 0.57, green: 0.30, blue: 0.12)
        }
    }

    private func resultRow(_ item: SearchItem) -> some View {
        let selected = model.selectedID == item.id
        let learned = selected && model.learnedTarget == item.id
        let favorite = model.isGlobalSearch && model.isFavorite(item)
        let recent = model.isGlobalSearch && !model.hasQuery && !favorite && model.isRecent(item)
        let saved = model.showingHome && !favorite && !recent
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
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)
                            .truncationMode(item.source == .drive && !item.isFolder ? .middle : .tail)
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
                    if learned || saved {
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
                                + (learned || saved ? ", learned abbreviation" : ""))
            #if os(iOS)
            // A missing abbreviation deliberately leaves its replacement
            // unselected. The one remaining result can still be inspected.
            if (selected || model.results.count == 1) && model.sendTitle == nil && canSend {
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
                    beginActions(item)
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
        .background(selected ? accent.opacity(0.11) : .clear, in: RoundedRectangle(cornerRadius: 11))
        .overlay {
            if selected {
                RoundedRectangle(cornerRadius: 11)
                    .strokeBorder(accent.opacity(0.30))
                    .allowsHitTesting(false)
            }
        }
        .contextMenu {
            if model.sendTitle == nil {
                if canSend {
                    Button("Run Action…", systemImage: "wand.and.stars") { showActions(item) }
                    Button(item.source.isLibrary ? "Copy" : "Open", systemImage: "arrow.up.right.square") { open(item) }
                    Button("Quick Look", systemImage: "eye") { _ = preview(item) }
                }
                if let url = item.url, url.scheme?.lowercased() == "https",
                   url.user == nil, url.password == nil, model.canUse(item) {
                    Button("Save Link to Clipboard History", systemImage: "clipboard") {
                        if ClipStore.shared.addText(url.absoluteString, title: String(item.title.prefix(60))) {
                            openClipboard(.history)
                        } else { model.actionError = ClipStore.shared.errorMessage }
                    }
                    Button("Save Link as Snippet", systemImage: "text.book.closed") {
                        Task {
                            do {
                                try await KeyboardBridge.saveLink(url: url, title: String(item.title.prefix(60)),
                                                                  isFile: item.source == .drive)
                                openClipboard(.keyboard)
                            } catch { model.actionError = "Couldn’t save this link. Check its length and the keyboard library." }
                        }
                    }
                }
                if canEnter {
                    Button("Browse folder", systemImage: "folder") { _ = model.enterFolder(item) }
                }
            }
            if model.isGlobalSearch && !item.source.isLibrary {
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
                    beginActions(item)
                }
            }
        }
    }

    @ViewBuilder
    private var onlineSearchOptions: some View {
        let manual = model.manualOnlineSources
        if model.results.isEmpty {
            ForEach(SearchSource.allCases.filter { manual.contains($0) }, id: \.self) { source in
                Button("Search \(source.title) online", systemImage: source.icon) { selectSource(source) }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .frame(minHeight: 44)
                    .padding(.horizontal, 12)
            }
        } else if !manual.isEmpty {
            let layout = dynamicTypeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading))
                : AnyLayout(HStackLayout(spacing: 16))
            layout {
                Text("Search online").foregroundStyle(.secondary)
                if manual.contains(.drive) {
                    Button("Drive") { selectSource(.drive) }
                        .accessibilityLabel("Search Google Drive online")
                }
                if manual.contains(.mail) {
                    Button("Fastmail") { selectSource(.mail) }
                        .accessibilityLabel("Search Fastmail online")
                }
            }
            .font(.callout)
            .buttonStyle(.borderless)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 16)
        }
    }

    private var includesDrive: Bool {
        model.isGlobalSearch && (model.source == nil || model.source == .drive)
    }

    private var searchProgress: String? {
        if model.lookupInProgress {
            if model.searchesFullText { return "Searching contents…" }
            if model.source == .drive { return "Checking Drive online…" }
            if model.source == .mail { return "Checking Fastmail…" }
            return "Searching online…"
        }
        if model.initialLoad { return "Loading saved items…" }
        if includesDrive && model.driveBusy && model.driveCount == 0 { return "Building your Drive index…" }
        if model.fastmail.busy && (model.source == .mail || model.source == nil) { return "Checking Fastmail…" }
        if model.calendarBusy && model.source == .calendar { return "Loading events…" }
        return nil
    }

    private var retryDrive: some View {
        Button {
            Task { await model.refreshDrive() }
        } label: {
            Text("Drive offline · Retry")
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.driveBusy)
        .help(model.driveMessage ?? "")
        .foregroundStyle(accent)
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Where should Keyline search?")
                .font(.headline)
                .padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
            ForEach(SearchSource.accounts, id: \.self) { source in
                setupButton(source)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
    }

    private func setupButton(_ source: SearchSource) -> some View {
        Button { settings(source) } label: {
            HStack(spacing: 12) {
                Image(systemName: source.icon)
                    .frame(width: 24)
                    .foregroundStyle(resultTint(source))
                Text(source.title).font(.body.weight(.medium))
                Spacer(minLength: 6)
                if !dynamicTypeSize.isAccessibilitySize {
                    Text(model.summary(for: source))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.forward").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(surface, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("setup-\(source.rawValue)")
    }

    @ViewBuilder
    private var emptyResults: some View {
        if model.sendTitle != nil {
            emptyNote("No matching actions", detail: "Try an action, a name or a time like tomorrow at 9.")
        } else if model.browsing {
            emptyNote(model.hasQuery ? "No matches in this folder" : "This folder is empty")
        } else if let source = model.source, searchProgress == nil,
                  !model.connected(source) || model.missingAccount(source) {
            setupButton(source)
        } else if let source = model.source, source.isLibrary {
            emptyNote(model.hasQuery ? "No matches" : "No saved items")
            Button(source == .snippets ? "Open Snippet Library" : "Open Clipboard History") {
                openClipboard(source == .snippets ? .keyboard : .history)
            }
        } else if model.needsSourceSetup && !model.hasQuery {
            welcome
        } else if let progress = searchProgress {
            ProgressView(progress).controlSize(.small)
                .frame(maxWidth: .infinity, minHeight: 84)
        } else if includesDrive && model.driveOffline {
            emptyNote("Google Drive is offline", detail: model.driveCount == 0 ? nil : "You can still search saved titles.")
            retryDrive
        } else if let issue = model.lookupStatus ?? mailIssue {
            emptyNote(issue)
        } else if model.manualOnlineSources.contains(.drive), model.driveCount == 0,
                  model.driveMessage != nil, !model.canReconnectDrive {
            emptyNote("Drive titles aren’t ready yet")
        } else if includesDrive, let notice = model.driveMessage {
            emptyNote(notice)
            Button("Check Google Drive") { settings(.drive) }
        } else if model.showingHome {
            emptyNote("Search by title or initials", detail: "Favorites and recent results will appear here.")
        } else if !model.manualOnlineSources.isEmpty {
            emptyNote("No saved matches")
        } else if model.hasQuery {
            emptyNote("No matches", detail: model.searchesFullText ? nil : "Try a shorter name or turn on Full Text.")
        } else if let source = model.source {
            emptyNote("No results in \(source.title)", detail: "Check your account or access in Settings.")
            Button("Check \(source.title)") { settings(source) }
        } else {
            emptyNote("Search connected sources", detail: "Full Text checks contents online in Google Drive and Fastmail.")
        }
    }

    private func emptyNote(_ title: String, detail: String? = nil) -> some View {
        VStack(spacing: 6) {
            Text(title).font(.headline)
            if let detail { Text(detail).font(.callout).foregroundStyle(.secondary) }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 12)
        .padding(.vertical, 18)
    }

    private var mailIssue: String? {
        guard model.isGlobalSearch, model.source == nil || model.source == .mail else { return nil }
        return model.fastmail.searchMessage ?? model.fastmail.message
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if preparing != nil {
                Text("Preparing preview…").foregroundStyle(.secondary)
                Button("Cancel") { cancelPending() }
            } else if pendingAction != nil {
                Text("Finding your saved match…").foregroundStyle(.secondary)
                Button("Cancel") { cancelPending() }
            } else if model.missingSelection {
                if model.lookupInProgress {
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
            } else if model.sendTitle != nil {
                #if os(iOS)
                Text(model.destinationHint).foregroundStyle(.secondary)
                #else
                Text("Type to filter").foregroundStyle(.secondary)
                #endif
            } else if model.results.isEmpty {
                // The empty state already explains progress and recovery.
                EmptyView()
            } else if let progress = searchProgress {
                ProgressView().controlSize(.small).accessibilityLabel(progress)
            } else if includesDrive && model.driveOffline {
                retryDrive
            } else if let message = model.lookupStatus {
                Text(message).foregroundStyle(.secondary)
            } else if let message = mailIssue {
                Button("Check Fastmail") { settings(.mail) }
                    .buttonStyle(.plain)
                    .help(message)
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
            } else if includesDrive, let message = model.driveMessage, model.source != .drive || model.account != nil {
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
                let action = selected.source.isLibrary ? "↵ copy" : "↵ open"
                let send = model.canSend(selected) ? "  ·  ⇥ actions" : ""
                Text("⇧↵ Quick Look  ·  \(action)\(send)").foregroundStyle(.secondary)
            }
            #endif
        }
        .font(.caption)
    }

    private func finishPreview() {
        if let temporaryPreviewFolder { try? FileManager.default.removeItem(at: temporaryPreviewFolder) }
        temporaryPreviewFolder = nil
        previewMessageID = nil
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
        // Ignore repeated shortcuts while a result is being prepared.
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
              scenePhase == .active, settingsRequest == nil, abbreviationItem == nil else { return }
        _ = perform(pending.action, on: item)
    }

    private func perform(_ action: SelectionAction, on item: SearchItem) -> Bool {
        switch action {
        case .open: open(item); return true
        case .preview: return preview(item)
        case .send:
            cancelPending()
            return model.sendTitle == nil ? beginActions(item) : model.advanceDestination(item)
        case .browse:
            cancelPending()
            if model.hasNextStep(item) { return model.advanceDestination(item) }
            return model.enterFolder(item)
        }
    }

    @discardableResult
    private func beginActions(_ item: SearchItem) -> Bool {
        if item.source.isLibrary { showActions(item); return true }
        return model.beginSend(item)
    }

    private func showActions(_ item: SearchItem) {
        guard model.sendTitle == nil, model.canUse(item) else {
            model.actionError = "This item is no longer available."
            return
        }
        cancelPending()
        if let entry = model.libraryEntry(item) {
            actionSubject = ActionSubject(item: item, text: entry.text.isEmpty ? item.title : entry.text)
        } else {
            actionSubject = ActionSubject(item: item)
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
        if !model.canSend(item) && model.enterFolder(item) { return }
        openResult(item)
    }

    private func performSubjectAction(_ action: SendChoice.SubjectAction, item: SearchItem) {
        switch action {
        case .open:
            openResult(item)
        case .quickLook:
            _ = preview(item)
        }
    }

    private func openResult(_ item: SearchItem) {
        if item.source.isLibrary {
            if !model.copyLibraryItem(item) { model.actionError = "This item changed. Select it again." }
            return
        }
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
        if [.contacts, .calendar, .reminders].contains(item.source) {
            preparing = (task, context)
        }
    }

    private func openInDefaultApp(_ item: SearchItem, context: SearchContext) async throws {
        switch item.source {
        case .clipboard, .snippets: throw RecordHandoff.Failure.unavailable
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
        case .drive, .mail:
            guard model.canUse(item), let url = ActionInput(item).link else {
                throw RecordHandoff.Failure.unavailable
            }
            try await PlatformHandoff.open(url)
        }
    }

    @discardableResult
    private func preview(_ item: SearchItem) -> Bool {
        if item.source.isLibrary { showActions(item); return true }
        guard activeOperation == nil, !model.navigationLoading, model.sendTitle == nil, previewURL == nil else { return false }
        guard model.canUse(item) else { return false }
        cancelPending()
        let context = searchContext
        let operation = UUID()
        activeOperation = operation
        let task = Task {
            defer { finishOperation(operation) }
            do {
                try Task.checkCancellation()
                guard searchContext == context else { return }
                if item.source == .mail {
                    let text = try await model.fastmailPreview(item)
                    try Task.checkCancellation()
                    guard activeOperation == operation, searchContext == context, model.canResolveFastmail(item.id) else { return }
                    previewURL = try makeMetadataPreview(item, body: text)
                    previewMessageID = item.id
                } else {
                    previewURL = try makeMetadataPreview(item)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, activeOperation == operation else { return }
                model.actionError = error.localizedDescription
            }
        }
        preparing = (task, context)
        return true
    }

    private func makeMetadataPreview(_ item: SearchItem, body: String? = nil) throws -> URL {
        let folder = try PreviewFiles.create()
        let filename = body == nil ? PreviewFiles.metadataFilename(item.title) : "Fastmail Message.txt"
        let url = folder.appendingPathComponent(filename)
        var lines = [item.title, item.detail]
        if let body { lines.append(body) }
        if body == nil, let link = item.url, ["http", "https"].contains(link.scheme ?? "") {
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
            if let notes = event.notes { lines.append(notes) }
        }

        do {
            let bytes = Data(lines.filter { !$0.isEmpty }.joined(separator: "\n\n").utf8)
            #if os(iOS)
            try bytes.write(to: url, options: [.atomic, .completeFileProtection])
            #else
            try bytes.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            #endif
            temporaryPreviewFolder = folder
            return url
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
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
