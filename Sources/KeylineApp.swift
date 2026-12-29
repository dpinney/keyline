import SwiftUI
import EventKit
import Contacts
#if os(macOS)
import AppKit
#else
import AppIntents
import UIKit
#endif

@main
struct KeylineApp: App {
    #if os(iOS) && targetEnvironment(simulator)
    init() { SimulatorFocus.appStarted() }
    #endif

    @StateObject private var model = LauncherModel()
    @Environment(\.scenePhase) private var scenePhase
    #if os(macOS)
    @NSApplicationDelegateAdaptor(MacLauncherDelegate.self) private var launcher
    #endif

    var body: some Scene {
        #if os(macOS)
        Window("Keyline", id: "launcher") {
            launcherContent
                .background(MacLauncherWindow(launcher: launcher, id: "launcher"))
                .onReceive(NotificationCenter.default.publisher(for: .keylineLauncherDidShow)) { _ in
                    model.refocus()
                    Task { await model.refreshPairing() }
                    Task { await model.refreshSafariBookmarks() }
                    Task { await model.refreshLiveSafariHistory() }
                    Task { await model.refreshShortcuts() }
                    Task { await model.refreshAppleMail() }
                }
        }
        .defaultSize(width: 600, height: 515)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { launcher.checkForUpdate() }
                    .disabled(launcher.checkingUpdate)
            }
            CommandMenu("Search") {
                Button("Show Keyline") { launcher.show() }
                Button("Browse Folders") { model.toggleBrowse() }
                    .keyboardShortcut("b", modifiers: .command)
                    .disabled(model.sendTitle != nil)
                Button(model.searchesFullText ? "Search Titles Only" : "Search Full Text") {
                    model.toggleFullText()
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(!model.isGlobalSearch)
                Button("Use Selection for This Abbreviation") {
                    if let item = model.selected { model.prefer(item) }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(model.selected == nil || !model.hasQuery || !model.isGlobalSearch)
                Button(model.selected.map { model.isFavorite($0) } == true ? "Remove from Favorites" : "Add to Favorites") {
                    if let item = model.selected { model.toggleFavorite(item) }
                }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(model.selected == nil || !model.isGlobalSearch)
                Button("Refresh Drive Index") { Task { await model.refreshDrive(force: true) } }
                    .disabled(model.account == nil || model.driveBusy)
            }
        }
        #else
        WindowGroup { launcherContent }
        #endif
    }

    private var launcherContent: some View {
        #if os(macOS)
        LauncherView(model: model, hotKeyLabel: launcher.hotKeyLabel, macLauncher: launcher, dismiss: launcher.hide)
            .frame(minWidth: 440, minHeight: 365)
            .modifier(LauncherLifecycle(model: model, scenePhase: scenePhase, show: launcher.show))
        #else
        LauncherView(model: model, dismiss: {
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                            to: nil, from: nil, for: nil)
        })
        .modifier(LauncherLifecycle(model: model, scenePhase: scenePhase, show: model.refocus))
        #endif
    }
}

private struct LauncherLifecycle: ViewModifier {
    @ObservedObject var model: LauncherModel
    let scenePhase: ScenePhase
    let show: () -> Void

    #if os(macOS)
    @MainActor
    private func capture(_ name: String, dark: Bool = false, compact: Bool = false) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("KeylinePreview")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let view = LauncherView(model: model, hotKeyLabel: "⌘Space", macLauncher: nil, dismiss: {})
            .frame(width: compact ? 440 : 600, height: compact ? 365 : 515)
        let host = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.center()
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(610))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw CocoaError(.fileReadUnknown) }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let data = rep.representation(using: .png, properties: [:]) else { throw CocoaError(.fileReadUnknown) }
        try data.write(to: folder.appendingPathComponent(name + ".png"))
        window.close()
        FileHandle.standardOutput.write(Data("Launcher previews \(folder.path)\n".utf8))
    }

    // Run with real SwiftUI state and a disposable grant, before opting the
    // hosted Mac into any Mac-only source. Never execute a user Shortcut.
    @MainActor
    private func verifySharedLauncher() async throws {
        guard !model.platformExtras, !model.useAppleMail, !model.spotlightSearching,
              !model.hasFileGrants, model.account == nil else { throw CocoaError(.fileWriteFileExists) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let title = "Hazel Fixture.txt"
        try Data("violetcanyon".utf8).write(to: root.appendingPathComponent(title))
        await model.addFolder(root)
        model.source = .files
        model.query = "violetcanyon"
        guard model.results.isEmpty, !model.spotlightSearching else { throw CocoaError(.fileReadUnknown) }
        model.toggleFullText()
        try await waitForLauncher()
        guard model.selected?.title == title, !model.spotlightSearching, let rootItem = model.folderRoots.first else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        model.toggleFullText()
        let timing = try await model.measureEdits(["h", "ha", "haz", "haze", "hazel", "h", "hf"])
        FileHandle.standardOutput.write(Data("Keyline \(timing)\n".utf8))
        guard let file = model.selected, file.title == title,
              await model.addShortcutNames("Juniper Review") == 1,
              let shortcut = model.shortcutCatalog.saved.first(where: { $0.name == "Juniper Review" }),
              model.shortcutInput(for: shortcut.name) == .off else { throw CocoaError(.fileReadCorruptFile) }
        model.setShortcutInput(.text, for: shortcut.name)
        for (filter, expected) in [("open", SendChoice.SubjectAction.open), ("ql", .quickLook)] {
            guard model.beginSend(file) else { throw CocoaError(.fileReadCorruptFile) }
            model.editorText = filter
            try await waitForLauncher()
            var target: SearchItem?
            guard let row = model.selected, model.activateNavigationItem(row, onSubject: { action, origin in
                if action == expected { target = origin }
            }) else { throw CocoaError(.fileReadCorruptFile) }
            try await waitForLauncher()
            guard target == file, model.isGlobalSearch, model.query == "hf", model.selected == file else {
                throw CocoaError(.fileReadUnknown)
            }
        }
        guard model.beginSend(file) else { throw CocoaError(.fileReadCorruptFile) }
        model.editorText = "jr"
        try await waitForLauncher()
        guard let action = model.selected, action.title == shortcut.name,
              model.hasNextStep(action), model.advanceDestination(action) else { throw CocoaError(.fileReadCorruptFile) }
        model.editorText = "title only"
        try await waitForLauncher()
        guard model.selected?.id == "send:title", model.goBack(), model.query == "jr",
              model.selected?.id == action.id, model.cancelSend(), model.query == "hf",
              model.selected?.id == file.id else { throw CocoaError(.fileReadUnknown) }
        for name in ["Hazel travel plans.txt", "Hazel contact sheet.pdf", "Hazel budget and quarterly reports 2026.xlsx"] {
            try Data().write(to: root.appendingPathComponent(name))
        }
        await model.reloadFolders()
        model.reset()
        model.query = "hazel"
        try await capture("results")
        model.source = .files
        try await capture("filtered", dark: true, compact: true)
        model.source = nil
        guard let last = model.results.last, model.results.count >= 4 else { throw CocoaError(.fileReadUnknown) }
        model.toggleFavorite(file)
        model.recordOpen(last, query: "hazel", source: nil, fullText: false)
        model.prefer(model.results[1], abbreviation: "tax")
        model.query = ""
        try await capture("home")
        try await capture("home-dark", dark: true)
        model.toggleFavorite(file)
        await model.forgetShortcut(shortcut.id)
        await model.forget(rootItem)
        model.reset()
        FileHandle.standardOutput.write(Data("Keyline shared search and Tab checks passed\n".utf8))
    }

    @MainActor
    private func waitForLauncher() async throws {
        for _ in 0..<100 {
            if !model.navigationLoading && !model.fullTextSearching { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw CocoaError(.fileReadUnknown)
    }

    // This runs only in the disposable build environment. A local fixture
    // must be searchable and resolvable with no Drive login or Spotlight hit.
    @MainActor
    private func verifyLocalDrive() async throws {
        guard !model.hasFileGrants, model.account == nil else { throw CocoaError(.fileWriteFileExists) }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GoogleDrive-Keyline-\(UUID().uuidString)", isDirectory: true)
        let folder = root.appendingPathComponent("My Drive/Reports", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = folder.appendingPathComponent("Quasar Fixture #maybee.gdoc")
        try Data().write(to: file)
        await model.addFolder(root)
        guard let grant = model.folderRoots.first, model.localDriveCount == 3 else {
            throw CocoaError(.fileReadNoPermission)
        }
        model.source = .drive
        model.query = "quasar"
        guard let row = model.selected, row.desktopDrive == true, row.title == file.lastPathComponent,
              model.results.count == 1 else { throw CocoaError(.fileReadUnknown) }
        let resolved = try await model.file(row)
        guard resolved.fileURL.resolvingSymlinksInPath().path == file.resolvingSymlinksInPath().path else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        model.source = .files
        guard model.selected?.id == row.id else { throw CocoaError(.fileReadCorruptFile) }
        guard model.spotlightScope == .home, model.spotlightSearching else { throw CocoaError(.fileReadUnknown) }
        // Changing the scope while typing must discard old Spotlight hits
        // immediately and leave Keyline's own title index usable.
        model.setSpotlightScope(.computer)
        guard model.spotlightSearching, SpotlightScope(defaults: .standard) == .computer else {
            throw CocoaError(.fileReadUnknown)
        }
        model.setSpotlightScope(.off)
        guard !model.spotlightSearching, model.spotlightStatus == nil,
              model.selected?.id == row.id else { throw CocoaError(.fileReadUnknown) }
        model.toggleFullText()
        model.query = "quasar fixture"
        guard !model.spotlightSearching, model.selected?.id == row.id else { throw CocoaError(.fileReadUnknown) }
        model.toggleFullText()
        model.query = "quasar"
        model.setSpotlightScope(.home)
        guard model.spotlightSearching, SpotlightScope(defaults: .standard) == .home else {
            throw CocoaError(.fileReadUnknown)
        }
        let probe = try await model.checkSpotlight("Quasar Fixture")
        guard probe.items.allSatisfy({ $0.url.map { SpotlightScope.home.includes($0) } == true }),
              model.selected?.id == row.id else { throw CocoaError(.fileReadUnknown) }
        FileHandle.standardOutput.write(Data("Keyline Spotlight scope checks passed\n".utf8))
        model.source = .drive
        try await verifyLateSelection(in: folder)
        await model.forget(grant)
        guard model.results.isEmpty, !model.hasFileGrants else { throw CocoaError(.fileWriteUnknown) }
        model.reset()
        FileHandle.standardOutput.write(Data("Keyline local Drive checks passed\n".utf8))
    }

    // Force a real folder refresh after moving the selection, before the
    // selected file is resolved for preview or opening.
    @MainActor
    private func verifyLateSelection(in folder: URL) async throws {
        let roadmap = folder.appendingPathComponent("Microgrid Deployment Roadmap.txt")
        try Data().write(to: folder.appendingPathComponent("Microgrid Deployment Budget.txt"))
        try Data().write(to: roadmap)
        await model.reloadFolders()
        model.query = "m"
        model.query = "microgrid"
        model.move(1)
        guard let chosen = model.selected, chosen.title == roadmap.lastPathComponent else {
            throw CocoaError(.fileReadUnknown)
        }
        for number in 0..<31 {
            try Data().write(to: folder.appendingPathComponent("Microgrid \(number).txt"))
        }
        await model.reloadFolders()
        guard model.query == "microgrid", model.results.count == 32, model.results.last?.id == chosen.id,
              let target = model.selected, target.id == chosen.id else { throw CocoaError(.fileReadCorruptFile) }
        let resolved = try await model.file(target).preparedForAccess()
        guard resolved.fileURL.resolvingSymlinksInPath().path == roadmap.resolvingSymlinksInPath().path else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        // An explicit selection must not silently move to a different file
        // while its provider is unavailable. A new arrow press can override it.
        try FileManager.default.removeItem(at: roadmap)
        await model.reloadFolders()
        guard model.missingSelection, model.selected == nil, !model.results.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try Data().write(to: roadmap)
        await model.reloadFolders()
        guard model.selected?.id == chosen.id else { throw CocoaError(.fileReadUnknown) }
        try FileManager.default.removeItem(at: roadmap)
        await model.reloadFolders()
        model.move(1)
        guard model.selected == model.results.first, !model.missingSelection else {
            throw CocoaError(.fileReadCorruptFile)
        }
        FileHandle.standardOutput.write(Data("Keyline late selection checks passed\n".utf8))
    }

    // CI drives the actual launcher in the unzipped release, without UI scripting
    // permissions. Only report completion, never log matches or user paths.
    @MainActor
    private func verifySpotlight() async {
        model.source = .files
        model.toggleBrowse()
        model.query = "k"
        guard !model.navigationLoading, model.isGlobalSearch else { return }
        for text in ["ke", "key", "keyl", "key", "ke", ""] { model.query = text }
        for (text, fullText) in [("k", false), ("mr", false), ("monthly report", false), ("#maybee", true)] {
            model.query = text
            if model.searchesFullText != fullText { model.toggleFullText() }
            guard model.spotlightSearching else { return }
            for _ in 0..<100 {
                if !model.spotlightSearching { break }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
            guard !model.spotlightSearching, model.query == text,
                  model.spotlightStatus?.contains("partial") != false else { return }
        }
        guard model.searchesFullText else { return }
        model.reset()
        guard !model.searchesFullText, !model.fullTextSearching, !model.spotlightSearching else { return }
        FileHandle.standardOutput.write(Data("Keyline Spotlight checks passed\n".utf8))
    }
    #endif

    private var syncActive: Bool {
        #if os(macOS)
        model.pairing.connected
        #else
        scenePhase == .active && model.pairing.connected
        #endif
    }

    func body(content: Content) -> some View {
        content
            .task {
                await model.start()
                #if os(macOS)
                if ProcessInfo.processInfo.environment["KEYLINE_VERIFY_SPOTLIGHT"] == "1" {
                    if ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" {
                        do {
                            try await capture("fresh")
                            try await verifySharedLauncher()
                            await model.setPlatformExtras(true)
                            guard model.platformExtras else { return }
                            try await verifyLocalDrive()
                        } catch {
                            let code = (error as NSError).code
                            FileHandle.standardError.write(Data("Launcher integration check failed (\(code))\n".utf8))
                            return
                        }
                    }
                    await verifySpotlight()
                }
                #endif
                #if DEBUG && targetEnvironment(simulator) && os(iOS)
                if CommandLine.arguments.contains("--keyline-smoke-test") {
                    await SimulatorSmoke.run(model)
                } else if CommandLine.arguments.contains("--keyline-planning-test") {
                    await SimulatorSmoke.preparePlanning(model)
                }
                #endif
            }
            .task(id: scenePhase == .active && model.fastmail.username != nil) {
                guard scenePhase == .active, model.fastmail.username != nil else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                    await model.refreshFastmail()
                }
            }
            .task(id: syncActive) {
                guard syncActive else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                    await model.periodicPairing()
                }
            }
            .onOpenURL { url in
                if let request = LauncherRequest(url: url) {
                    model.launchSearch(request.query)
                    show()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                Task { await model.foregrounded() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in
                Task { await model.refreshEventSources() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .CNContactStoreDidChange)) { _ in
                Task { await model.reloadContacts() }
            }
        #if os(macOS)
            .task(id: scenePhase == .active && model.useAppleMail) {
                guard scenePhase == .active, model.useAppleMail else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(60)) } catch { return }
                    await model.refreshAppleMail()
                }
            }
            .task(id: scenePhase == .active && (model.liveSafariHistory || model.liveSafariBookmarks)) {
                guard scenePhase == .active, model.liveSafariHistory || model.liveSafariBookmarks else { return }
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(15))
                    } catch {
                        return
                    }
                    async let bookmarks: Void = model.refreshSafariBookmarks()
                    await model.refreshLiveSafariHistory()
                    await bookmarks
                }
            }
        #endif
        #if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: .shortcutNamesChanged)) { _ in
                Task { await model.reloadShortcutNames() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .showKeyline)) { _ in
                model.launchSearch()
            }
        #endif
    }
}

#if os(iOS)
private extension Notification.Name {
    static let showKeyline = Notification.Name("Keyline.open")
    static let shortcutNamesChanged = Notification.Name("Keyline.shortcutNamesChanged")
}

// Pair with Get My Shortcuts → Get Name. Only the titles are passed to
// Keyline. Running this action never launches a shortcut from the list.
struct AddKeylineShortcutNames: AppIntent {
    static var title: LocalizedStringResource = "Add Shortcut Names to Keyline"
    static var description = IntentDescription("Add names from Get My Shortcuts and Get Name to the local search index.")

    @Parameter(title: "Names")
    var names: [String]

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Int> {
        var catalog = ShortcutCatalog.load()
        let count = try catalog.add(names)
        if count > 0 {
            try catalog.save()
            NotificationCenter.default.post(name: .shortcutNamesChanged, object: nil)
        }
        return .result(value: count)
    }
}

struct SearchKeyline: AppIntent {
    static var title: LocalizedStringResource = "Open Keyline Search"
    static var openAppWhenRun: Bool = true

    @MainActor
    func perform() async throws -> some IntentResult {
        NotificationCenter.default.post(name: .showKeyline, object: nil)
        return .result()
    }
}

struct KeylineShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SearchKeyline(),
                    phrases: ["Open \(.applicationName) search", "Search with \(.applicationName)"],
                    shortTitle: "Open Keyline Search",
                    systemImageName: "magnifyingglass")
    }
}
#endif
