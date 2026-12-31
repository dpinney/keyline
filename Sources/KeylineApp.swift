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

    #if os(iOS)
    @UIApplicationDelegateAdaptor(KeylineApplicationDelegate.self) private var delegate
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
                    Task { await model.foregrounded() }
                }
        }
        .defaultSize(width: 600, height: 515)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                if !launcher.usesTestFlight {
                    Button("Check for Updates…") { launcher.checkForUpdate() }
                        .disabled(launcher.checkingUpdate)
                }
            }
            CommandMenu("Clipboard") {
                Button("Clipboard History") {
                    launcher.show()
                    ClipboardAccess.shared.open(.history)
                }
                .keyboardShortcut("v", modifiers: [.command, .shift])
                Button("New Text Item") {
                    launcher.show()
                    ClipboardAccess.shared.open(.newText)
                }
                .keyboardShortcut("n", modifiers: .command)
                Button("Snippet Library") {
                    launcher.show()
                    ClipboardAccess.shared.open(.keyboard)
                }
                Button("Quick Clips") { launcher.showClips() }
                if launcher.quickClipShortcutAvailable {
                    Text("Global shortcut   ⌃⌥V")
                }
            }
            CommandMenu("Search") {
                Button("Show Keyline") { launcher.show() }
                Button("Browse Google Drive") { model.toggleBrowse() }
                    .keyboardShortcut("b", modifiers: .command)
                    .disabled(model.sendTitle != nil || !model.canBrowseDrive)
                Button(model.searchesFullText ? "Search Titles Only" : "Search Full Text") {
                    model.toggleFullText()
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                .disabled(!model.isGlobalSearch)
                Button("Use Selection for This Abbreviation") {
                    if let item = model.selected { model.prefer(item) }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(model.selected?.source.isLibrary != false || !model.hasQuery || !model.isGlobalSearch)
                Button(model.selected.map { model.isFavorite($0) } == true ? "Remove from Favorites" : "Add to Favorites") {
                    if let item = model.selected { model.toggleFavorite(item) }
                }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(model.selected?.source.isLibrary != false || !model.isGlobalSearch)
                Button("Refresh Sources") { Task { await model.refreshSources() } }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(model.sendTitle != nil)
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

    func body(content: Content) -> some View {
        content
            .task {
                Task { @MainActor in
                    await Task.yield()
                    ClipboardAccess.shared.activate()
                }
                await model.start()
                #if os(macOS)
                let environment = ProcessInfo.processInfo.environment
                if environment["GITHUB_ACTIONS"] == "true", environment["KEYLINE_VERIFY_CLOUD"] == "1" {
                    guard model.ready, SearchSource.accounts == [.drive, .mail, .calendar, .contacts, .reminders]
                    else { return }
                    #if DEBUG
                    do {
                        let timing = try await CloudSmoke.run(model)
                        FileHandle.standardOutput.write(Data("Keyline \(timing)\n".utf8))
                    } catch {
                        FileHandle.standardError.write(Data("Cloud launcher check failed (\(error))\n".utf8))
                        return
                    }
                    #else
                    guard model.needsSourceSetup, model.results.isEmpty else { return }
                    #endif
                    FileHandle.standardOutput.write(Data("Keyline cloud launcher ready\n".utf8))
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
            .task(id: scenePhase == .active && (model.fastmail.username != nil || model.account != nil)) {
                guard scenePhase == .active, model.fastmail.username != nil || model.account != nil else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(300)) } catch { return }
                    async let files: Void = model.refreshDrive()
                    await model.refreshFastmail()
                    await files
                }
            }
            .onOpenURL { url in
                if url.scheme == "keyline", url.host == "clipboard" {
                    show()
                    ClipboardAccess.shared.open(.history)
                } else if let request = LauncherRequest(url: url) {
                    model.launchSearch(request.query)
                    show()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active else { return }
                ClipboardAccess.shared.activate()
                Task { await model.foregrounded() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in
                Task { await model.refreshEventSources() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .CNContactStoreDidChange)) { _ in
                Task { await model.reloadContacts() }
            }
        #if os(iOS)
            .onReceive(NotificationCenter.default.publisher(for: .showKeyline)) { _ in
                model.launchSearch()
            }
        #endif
    }
}

#if os(iOS)
private extension Notification.Name {
    static let showKeyline = Notification.Name("Keyline.open")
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
        AppShortcut(intent: OpenKeylineHistory(),
                    phrases: ["Open clipboard history in \(.applicationName)"],
                    shortTitle: "Clipboard History", systemImageName: "clock.arrow.circlepath")
    }
}
#endif
