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
                    Task { await model.refreshLiveSafariHistory() }
                }
        }
        .defaultSize(width: 600, height: 515)
        .windowResizability(.contentMinSize)
        .commands {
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
        FileHandle.standardOutput.write(Data("Keyline Spotlight checks passed\n".utf8))
    }
    #endif

    func body(content: Content) -> some View {
        content
            .task {
                await model.start()
                #if os(macOS)
                if ProcessInfo.processInfo.environment["KEYLINE_VERIFY_SPOTLIGHT"] == "1" {
                    await verifySpotlight()
                }
                #endif
                #if DEBUG && targetEnvironment(simulator) && os(iOS)
                if CommandLine.arguments.contains("--keyline-smoke-test") {
                    await SimulatorSmoke.run(model)
                }
                #endif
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
            .task(id: scenePhase == .active && model.liveSafariHistory) {
                guard scenePhase == .active, model.liveSafariHistory else { return }
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(15))
                    } catch {
                        return
                    }
                    await model.refreshLiveSafariHistory()
                }
            }
        #endif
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
    }
}
#endif
