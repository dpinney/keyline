import SwiftUI
#if os(macOS)
import AppKit
#elseif os(iOS)
import SafariServices
#endif

struct SafariImportSettings: View {
    @ObservedObject var model: LauncherModel
    @Binding var showingHistory: Bool
    @Binding var errorMessage: String?
    let pick: (SettingsImport) -> Void
    let manageDevice: () -> Void

    private var live: Bool {
        #if os(macOS)
        showingHistory ? model.liveSafariHistory : model.liveSafariBookmarks
        #else
        false
        #endif
    }

    var body: some View {
        Picker("Safari data", selection: $showingHistory) {
            Text("Bookmarks").tag(false)
            Text("History").tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        Section {
            if live {
                Text(showingHistory
                     ? "Keyline reads live history on this Mac. Turn off live history before importing a copy."
                     : "Keyline reads live bookmarks on this Mac. Turn off live bookmarks before importing a copy.")
                Button("Manage Mac-Only Sources", action: manageDevice)
            } else {
                manualImport
            }
        } header: {
            Text(showingHistory ? "Safari History" : "Bookmarks and Favorites")
        } footer: {
            if !live {
                Text("Import again to refresh a copy. A paired Mac can share updates through Device Sync.")
            }
        }
    }

    @ViewBuilder
    private var manualImport: some View {
        if showingHistory { safariImport } else { bookmarkImport }
    }

    @ViewBuilder
    private var bookmarkStatus: some View {
        if model.bookmarkBusy && model.bookmarkCount == 0 {
            ProgressView("Reading bookmarks…").controlSize(.small)
        } else {
            Label("\(model.bookmarkCount.formatted()) indexed", systemImage: "bookmark.fill")
        }
    }

    @ViewBuilder
    private var bookmarkImport: some View {
        if model.pairing.bookmarks > 0 {
            Label("\(model.pairing.bookmarks.formatted()) from Mac", systemImage: "lock.icloud")
        }
        if model.bookmarkCount > 0 || model.bookmarkBusy { bookmarkStatus }
        #if os(iOS)
        Text("In Settings → Apps → Safari → Export, choose Bookmarks and save the ZIP to Files.")
            .font(.footnote).foregroundStyle(.secondary)
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            Button("Export from Safari", systemImage: "square.and.arrow.up") {
                Task {
                    do { try await SFSafariSettings.openExportBrowsingDataSettings() }
                    catch { errorMessage = "Open Settings → Apps → Safari → Export to save your bookmarks." }
                }
            }
        }
        #endif
        #else
        Text("In Safari, choose File → Export and select only Bookmarks.")
            .font(.footnote).foregroundStyle(.secondary)
        #endif
        Button("Import Safari bookmarks", systemImage: "square.and.arrow.down") {
            pick(.bookmarks)
        }
        .disabled(model.bookmarkBusy)
        Text("Accepts Safari ZIP, HTML or plist files.")
            .font(.footnote).foregroundStyle(.secondary)
        if model.bookmarkCount > 0 {
            Button("Clear imported bookmarks", role: .destructive) {
                Task { await model.clearSafariBookmarks() }
            }
            .disabled(model.bookmarkBusy)
        }
    }

    @ViewBuilder
    private var safariImport: some View {
        if model.pairing.history > 0 {
            Label("\(model.pairing.history.formatted()) from Mac", systemImage: "lock.icloud")
        }
        if model.safariCount > 0 {
            Label("\(model.safariCount.formatted()) pages indexed", systemImage: "clock.arrow.circlepath")
        }
        Button("Import Safari history", systemImage: "square.and.arrow.down") {
            pick(.safari)
        }
        .disabled(model.safariBusy)
        Text("Export History from Safari and select its ZIP or History.json.")
            .font(.footnote)
            .foregroundStyle(.secondary)
        if model.safariCount > 0 {
            Button("Clear imported history", role: .destructive) {
                Task { await model.clearSafariHistory() }
            }
            .disabled(model.safariBusy)
        }
    }
}

struct ShortcutSettings: View {
    @ObservedObject var model: LauncherModel
    @State private var input = ""
    @State private var adding = false
    @State private var status: String?
    #if os(macOS)
    @State private var copied = false
    #endif

    var body: some View {
        Section("Apple Shortcuts") {
            #if os(macOS)
            let entries = model.activeShortcuts.entries
            if model.platformExtras && model.shortcutCatalog.automatic {
                Text("Library indexing is on in Mac-Only Sources.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Text("Return runs the selected shortcut. Shift+Return previews its name without running it.")
                .font(.footnote).foregroundStyle(.secondary)
            if !entries.isEmpty {
                Button(copied ? "Names copied" : "Copy names for iPhone", systemImage: "doc.on.doc") {
                    let names = entries.map(\.name).joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(names, forType: .string)
                }
                .onChange(of: entries) { _, _ in copied = false }
                Text("Use Device Sync for automatic updates, or paste the names into Shortcuts settings on iPhone.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            #else
            if model.pairing.shortcuts > 0 {
                Label("\(model.pairing.shortcuts.formatted()) from Mac", systemImage: "lock.icloud")
            }
            Text("Use Device Sync to get names from your Mac, or add names here. A shortcut must exist on this iPhone to run.")
                .font(.footnote).foregroundStyle(.secondary)
            DisclosureGroup("Import from the Shortcuts app") {
                Text("Create a shortcut with these three actions, then run it whenever you add new shortcuts.")
                Text("1. Get My Shortcuts")
                Text("2. Get Name")
                Text("3. Add Shortcut Names to Keyline")
                Text("Pass the output of each action to the next. Locally added names stay on this iPhone.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            #endif
        }
        Section("Add by name") {
            TextField("One shortcut name per line", text: $input, axis: .vertical)
                .lineLimit(2...5)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .accessibilityIdentifier("shortcut-names")
                .disabled(adding)
                .onChange(of: input) { _, _ in if !input.isEmpty { status = nil } }
            Button("Add Names", systemImage: "plus.circle") {
                adding = true
                Task {
                    defer { adding = false }
                    guard let count = await model.addShortcutNames(input) else { return }
                    input = ""
                    status = count == 0 ? "Already indexed." : "Added \(count.formatted())."
                }
            }
            .disabled(adding || input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let status { Text(status).font(.footnote).foregroundStyle(.secondary) }
        }
        DisclosureGroup("Use a shortcut with Send To") {
            #if os(macOS)
            Text("Right-click a shortcut in search and choose Input from Tab. Pick the kind of text it accepts.")
            #else
            Text("Touch and hold a shortcut in search and choose Input from Tab. Pick the kind of text it accepts.")
            #endif
            Text("Web links and file URLs are passed as text. Add the name 1THT to use the built-in title and link format.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if !model.shortcutCatalog.saved.isEmpty {
            Section("Added names") {
                ForEach(model.shortcutCatalog.saved) { entry in
                    HStack {
                        Text(entry.name)
                        Spacer()
                        Button(role: .destructive) {
                            Task { await model.forgetShortcut(entry.id) }
                        } label: {
                            Image(systemName: "minus.circle").frame(width: 36, height: 36)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Forget \(entry.name)")
                    }
                }
                Text("Removing a name here keeps the original in Shortcuts.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

struct AppLauncherSettings: View {
    @ObservedObject var model: LauncherModel
    @State private var editingApp = false
    @State private var appName = ""
    @State private var appDestination = ""
    @State private var savingApp = false

    var body: some View {
        Section("Custom launchers") {
            Text("Add a launch URL or the exact name of an Open App shortcut. Set up the same launcher separately on each device.")
                .font(.footnote).foregroundStyle(.secondary)
            ForEach(model.appShortcuts) { shortcut in
                HStack {
                    Label(shortcut.name, systemImage: "app")
                    Spacer()
                    Button(role: .destructive) {
                        Task { await model.removeAppShortcut(shortcut.id) }
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove \(shortcut.name)")
                }
            }
            DisclosureGroup("Add an app launcher", isExpanded: $editingApp) {
                TextField("Name in Keyline", text: $appName)
                TextField("Shortcut name or launch URL", text: $appDestination)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    #endif
                Button("Save app launcher") {
                    let name = appName
                    let destination = appDestination
                    savingApp = true
                    Task {
                        defer { savingApp = false }
                        if await model.addAppShortcut(name: name, destination: destination) {
                            appName = ""
                            appDestination = ""
                            editingApp = false
                        }
                    }
                }
                .disabled(savingApp || appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                          || appDestination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }
}
