import SwiftUI
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

struct LauncherSettings: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: LauncherModel
    #if os(macOS)
    let launcher: MacLauncherDelegate?
    @State private var selection: SettingsPane
    #else
    @State private var path: [SettingsPane]
    #endif

    @State private var showingHistory: Bool
    @State private var importType: SettingsImport = .folder
    @State private var showingImporter = false
    @State private var exporting = false
    @State private var confirmingHistoryReset = false
    @State private var learningDocument: LearningDocument?
    @State private var errorMessage: String?

    #if os(macOS)
    init(model: LauncherModel, launcher: MacLauncherDelegate?, initialSection: SearchSource?) {
        self.model = model
        self.launcher = launcher
        _selection = State(initialValue: SettingsPane(source: initialSection) ?? .files)
        _showingHistory = State(initialValue: initialSection == .safari)
    }
    #else
    init(model: LauncherModel, initialSection: SearchSource?) {
        self.model = model
        _path = State(initialValue: SettingsPane(source: initialSection).map { [$0] } ?? [])
        _showingHistory = State(initialValue: initialSection == .safari)
    }
    #endif

    var body: some View {
        settings
            .fileImporter(isPresented: $showingImporter, allowedContentTypes: importType.contentTypes,
                          allowsMultipleSelection: importType == .documents, onCompletion: receiveImport)
            .fileExporter(isPresented: $exporting, document: learningDocument,
                          contentType: .json, defaultFilename: "Keyline-Learning.json") { result in
                if case .failure(let error) = result, (error as? CocoaError)?.code != .userCancelled {
                    errorMessage = error.localizedDescription
                }
            }
            .alert("Keyline settings", isPresented: Binding(
                get: { (errorMessage ?? model.actionError) != nil },
                set: { if !$0 { errorMessage = nil; model.actionError = nil } }
            )) {
                Button("OK") { errorMessage = nil; model.actionError = nil }
            } message: {
                Text(errorMessage ?? model.actionError ?? "")
            }
    }

    #if os(macOS)
    private var settings: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Keyline settings").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Divider()
            HStack(spacing: 0) {
                List(selection: Binding<SettingsPane?>(
                    get: { selection }, set: { if let pane = $0 { selection = pane } }
                )) { navigation }
                .listStyle(.sidebar)
                .frame(width: 236)
                Divider()
                detail(selection)
            }
        }
        .frame(width: 725, height: 592)
    }
    #else
    private var settings: some View {
        NavigationStack(path: $path) {
            List { navigation }
                .listStyle(.insetGrouped)
                .navigationTitle("Keyline settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { done }
                .navigationDestination(for: SettingsPane.self) { pane in
                    detail(pane)
                        .navigationTitle(pane.title)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { done }
                }
        }
    }

    private var done: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") { dismiss() }
        }
    }
    #endif

    private var navigation: some View {
        ForEach(SettingsGroup.allCases, id: \.self) { group in
            Section {
                ForEach(group.panes, id: \.self) { pane in
                    #if os(macOS)
                    if pane != .updates || launcher != nil {
                        rowLabel(pane)
                            .tag(pane)
                            .accessibilityIdentifier("settings-\(pane.rawValue)")
                    }
                    #else
                    if pane == .device {
                        Toggle(isOn: Binding(
                            get: { model.platformExtras },
                            set: { enabled in Task { await model.setPlatformExtras(enabled) } }
                        )) { rowLabel(pane) }
                        .disabled(model.changingSources || model.bookmarkBusy || model.safariBusy)
                        .accessibilityIdentifier("settings-device")
                    } else {
                        NavigationLink(value: pane) { rowLabel(pane) }
                            .accessibilityIdentifier("settings-\(pane.rawValue)")
                    }
                    #endif
                }
            } header: {
                Text(group.title)
                    #if os(macOS)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    #endif
                    .textCase(nil)
                    .accessibilityIdentifier("settings-group-\(group)")
            }
            .headerProminence(.increased)
        }
    }

    private func rowLabel(_ pane: SettingsPane) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(pane.title).foregroundStyle(.primary)
                Text(summary(pane)).font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
        } icon: {
            Image(systemName: pane.icon).foregroundStyle(.tint)
        }
    }

    private func summary(_ pane: SettingsPane) -> String {
        switch pane {
        case .files: fileSummary
        case .mail: mailSummary
        case .personal: "Calendar, Contacts & Reminders"
        case .sync:
            model.pairing.connected ? "Paired with \(model.peerLabel)" : "Pair with your \(model.peerLabel)"
        case .drive:
            model.account != nil ? "\(model.driveCount.formatted()) indexed"
                : model.googleConfigured ? "Sign in with Google" : "Requires a Google client ID"
        case .safari: "Bookmarks and browsing history"
        case .shortcuts: "Add shortcuts by name"
        case .apps: "Custom links and shortcuts"
        #if os(macOS)
        case .device: "Spotlight, Apple Mail and more"
        case .general: "Hotkey, suggestions and learning"
        case .updates: "Version and automatic updates"
        #else
        case .device: "Google Maps and Chrome"
        case .general: "Suggestions and learning"
        #endif
        }
    }

    private var fileSummary: String {
        let folders = model.folderRoots.count
        let pins = model.pinnedFiles.count
        guard folders > 0 else {
            return pins > 0 ? "\(pins.formatted()) pinned" : "Choose folders or pin files"
        }
        let label = folders == 1 ? "1 folder" : "\(folders.formatted()) folders"
        return pins > 0 ? "\(label) · \(pins.formatted()) pinned" : label
    }

    private var mailSummary: String {
        guard model.mailUsername != nil || model.fastmail.username != nil else { return "Fastmail and iCloud Mail" }
        let count = model.mailCount + model.fastmail.count
        return count == 1 ? "1 message" : "\(count.formatted()) messages"
    }

    private func show(_ pane: SettingsPane) {
        #if os(macOS)
        selection = pane
        #else
        path.append(pane)
        #endif
    }

    private func detail(_ pane: SettingsPane) -> some View {
        Form {
            switch pane {
            case .files: FileAccessSettings(model: model, pick: pick)
            case .personal: PersonalAccessSettings(model: model)
            case .mail: MailAccountSettings(model: model)
            case .sync:
                DeviceSyncSettings(model: model, show: show)
            case .drive: GoogleDriveSettings(model: model) { show(.files) }
            case .safari:
                SafariImportSettings(model: model, showingHistory: $showingHistory,
                                     errorMessage: $errorMessage, pick: pick) { show(.device) }
            case .apps: AppLauncherSettings(model: model)
            case .shortcuts: ShortcutSettings(model: model)
            case .general: general
            #if os(macOS)
            case .updates:
                if let launcher { UpdateSettings(launcher: launcher) }
            case .device:
                MacSourceSettings(model: model, addFolder: { pick(.folder) }, manageFolders: { show(.files) })
            #else
            case .device: EmptyView() // The iPhone switch is directly in the list.
            #endif
            }
        }
        .id(pane)
        .formStyle(.grouped)
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
    }

    private var cloudAvailable: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "KeylineICloudLearningEnabled") as? String) == "YES"
    }

    @ViewBuilder
    private var general: some View {
        #if os(macOS)
        if let launcher { MacShortcutSettings(launcher: launcher) }
        #endif
        Section("Search") {
            Toggle("Show example files", isOn: Binding(
                get: { model.showExamples },
                set: { enabled in Task { await model.setExamples(enabled) } }
            ))
        }
        Section {
            Toggle("Suggest frequent destinations", isOn: Binding(
                get: { model.suggestsDestinations }, set: model.setSuggestsDestinations
            ))
            .accessibilityIdentifier("tab-suggestions")
            if model.hasDestinationHistory {
                Button("Clear destination history…", role: .destructive) { confirmingHistoryReset = true }
                    .confirmationDialog("Clear destination history on this device?",
                                        isPresented: $confirmingHistoryReset, titleVisibility: .visible) {
                        Button("Clear history", role: .destructive) { model.resetDestinationHistory() }
                    } message: {
                        Text("Your favorites and learned abbreviations will stay the same.")
                    }
            }
        } header: {
            Text("Send To")
        } footer: {
            Text("Tab or the send arrow shows frequent choices first for each kind of item. History stays on this device.")
        }
        Section {
            if cloudAvailable {
                Toggle("Sync learning with iCloud", isOn: Binding(
                    get: { model.syncLearning },
                    set: model.setSyncLearning
                ))
            }
            Button("Export learning", systemImage: "square.and.arrow.up") {
                do {
                    learningDocument = LearningDocument(bytes: try model.exportLearning())
                    exporting = true
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            Button("Import learning", systemImage: "square.and.arrow.down") { pick(.learning) }
        } header: {
            Text("Learning")
        } footer: {
            Text("Transfer favorites, recents and abbreviations manually. Use Device Sync to keep shared items up to date.")
        }
    }

    private func pick(_ type: SettingsImport) {
        #if os(macOS)
        if type == .folder || type == .copyFolder {
            MacFolderPicker.choose(writable: type == .copyFolder) { url in
                selection = .files
                Task { await model.addFolder(url, writable: type == .copyFolder) }
            }
            return
        }
        #endif
        importType = type
        showingImporter = true
    }

    private func receiveImport(_ result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            guard let url = urls.first else { return }
            switch importType {
            case .documents:
                Task { await model.addFiles(urls) }
            case .learning:
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
                try model.importLearning(bytes)
            case .bookmarks:
                Task { await model.importSafariBookmarks(url) }
            case .safari:
                Task { await model.importSafariHistory(url) }
            case .folder, .copyFolder:
                let writable = importType == .copyFolder
                Task { await model.addFolder(url, writable: writable) }
            }
        } catch CocoaError.userCancelled {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

enum SettingsImport {
    case folder, copyFolder, documents, learning, bookmarks, safari

    var contentTypes: [UTType] {
        switch self {
        case .folder, .copyFolder: [.folder]
        case .documents: [.data, .package]
        case .learning: [.json]
        case .bookmarks: [.html, .zip, .propertyList]
        case .safari: [.json, .zip]
        }
    }
}

struct LearningDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let bytes: Data

    init(bytes: Data) { self.bytes = bytes }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.bytes = bytes
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: bytes)
    }
}

#if os(macOS)
@MainActor
enum MacFolderPicker {
    // Resolve Finder aliases before the system creates the security extension.
    static func choose(writable: Bool, onPick: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = true
        panel.directoryURL = FolderCatalog.accountHome
        panel.prompt = writable ? "Add Destination" : "Add Folder"
        panel.message = writable ? "Choose a folder where Keyline can save copies."
            : "Choose a folder or Finder alias to index filenames."
        let handle: (NSApplication.ModalResponse) -> Void = { response in
            if response == .OK, let url = panel.url { onPick(url) }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: handle)
        } else {
            panel.begin(completionHandler: handle)
        }
    }
}

private struct MacShortcutSettings: View {
    @ObservedObject var launcher: MacLauncherDelegate

    var body: some View {
        Section("Keyboard shortcut") {
            Picker("Show Keyline", selection: Binding(
                get: { launcher.preferredShortcut }, set: launcher.useShortcut
            )) {
                ForEach(MacLauncherShortcut.allCases) { shortcut in
                    Text(shortcut.label).tag(shortcut)
                }
            }
            if let error = launcher.hotKeyError {
                Text(error).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

private struct UpdateSettings: View {
    @ObservedObject var launcher: MacLauncherDelegate
    private var installed: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        guard let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return version }
        return "\(version) (\(build))"
    }

    var body: some View {
        Section("Updates") {
            LabeledContent("Installed version", value: installed)
            if launcher.canUpdate {
                Toggle("Install updates automatically", isOn: Binding(
                    get: { launcher.automaticUpdates }, set: { launcher.setAutomaticUpdates($0) }
                ))
                Button("Check for Updates…") { launcher.checkForUpdate() }
                    .disabled(launcher.checkingUpdate)
                Text(launcher.updateStatus)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if launcher.automaticUpdates && !launcher.checkingUpdate {
                    if let next = launcher.nextAutomaticCheck {
                        LabeledContent("Next check after", value: next.formatted(date: .abbreviated, time: .shortened))
                    }
                    Text("Keyline checks and restarts while the launcher is hidden.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else {
                Button("Get the Mac installer for automatic updates…") { launcher.checkForUpdate() }
            }
        }
        if launcher.canUpdate {
            Section {
                Button("Remove old update token…") { launcher.checkForUpdate("account") }
                    .disabled(launcher.checkingUpdate)
                Link("Download Mac installer", destination: URL(string: "https://github.com/dpinney/keyline/releases/latest/download/Keyline-Mac-Installer.zip")!)
            } header: {
                Text("Verified releases")
            } footer: {
                Text("Updates verify the public build and download. No GitHub login is needed. For a manual update, quit Keyline and run the installer over your existing copy.")
            }
        }
    }
}
#endif


#if os(macOS) && DEBUG
extension LauncherSettings {
    init(model: LauncherModel, qaPane: SettingsPane) {
        self.model = model
        launcher = MacLauncherDelegate()
        _selection = State(initialValue: qaPane)
        _showingHistory = State(initialValue: false)
    }

    @MainActor
    static func capture(_ model: LauncherModel) async throws {
        guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("KeylineSettingsPreview")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let panes: [SettingsPane] = model.platformExtras ? [.device, .files, .sync, .shortcuts] : SettingsPane.allCases
        NSApp.activate()
        for pane in panes {
            let host = NSHostingView(rootView: LauncherSettings(model: model, qaPane: pane)
                .background(Color(nsColor: .windowBackgroundColor)))
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: model.platformExtras ? .darkAqua : .aqua)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.center()
            window.makeKeyAndOrderFront(nil)
            try await Task.sleep(for: .milliseconds(600))
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.fileReadUnknown) }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard let data = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileReadUnknown) }
            let suffix = model.platformExtras ? "-enabled.png" : ".png"
            try data.write(to: folder.appendingPathComponent(pane.rawValue + suffix))
            window.close()
        }
        FileHandle.standardOutput.write(Data(("Settings previews " + folder.path + "\n").utf8))
    }
}
#endif
