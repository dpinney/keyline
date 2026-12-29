#if os(macOS)
import AppKit
import SwiftUI

/// All optional local indexes are controlled here. Turning off the master
/// switch keeps each provider's preferences, grants and manual imports.
struct MacSourceSettings: View {
    @ObservedObject var model: LauncherModel
    let addFolder: () -> Void
    let manageFolders: () -> Void

    var body: some View {
        Section {
            Toggle("Include Mac-only sources", isOn: Binding(
                get: { model.platformExtras },
                set: { enabled in Task { await model.setPlatformExtras(enabled) } }
            ))
            .accessibilityIdentifier("mac-sources")
            .disabled(model.changingSources || model.bookmarkBusy || model.safariBusy)
        } footer: {
            Text("Adds Spotlight, installed apps, Open With and local Drive discovery. Apple Mail, live Safari and Shortcuts have separate switches.")
        }
        if model.platformExtras {
            Group {
                SpotlightSettings(model: model)
                Section {
                    AppleMailSettings(model: model)
                    LiveSafariSettings(model: model)
                    automaticShortcuts
                } header: {
                    Text("Local app data")
                } footer: {
                    Text("Mail and Safari may require Full Disk Access. If macOS offers folder access, choose only the Mail or Safari folder.")
                }
                localFiles
                Section("Installed apps") {
                    Button("Refresh installed apps", systemImage: "arrow.clockwise") {
                        Task { await model.reloadApplications() }
                    }
                }
            }
            .disabled(model.changingSources)
        }
    }

    @ViewBuilder
    private var automaticShortcuts: some View {
        Toggle("Index my shortcuts", isOn: Binding(
            get: { model.shortcutCatalog.automatic },
            set: { value in Task { await model.setShortcutIndexing(value) } }
        ))
        if model.shortcutCatalog.automatic {
            if model.shortcutBusy {
                ProgressView("Reading shortcut names…").controlSize(.small)
            } else if let checked = model.shortcutCatalog.refreshedAt {
                Text("\(model.shortcutCatalog.library.count.formatted()) found · Checked \(checked.formatted(date: .abbreviated, time: .shortened))")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let message = model.shortcutMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
            Button("Refresh Shortcuts", systemImage: "arrow.clockwise") {
                Task { await model.refreshShortcuts(force: true) }
            }
            .disabled(model.shortcutBusy)
        }
    }

    private var localFiles: some View {
        Section {
            if let count = model.localDriveCount, !model.folderBusy {
                Label("\(count.formatted()) local Drive titles", systemImage: "folder")
            }
            Button("Add Folder or Alias…", systemImage: "folder.badge.plus", action: addFolder)
            Button("Manage local folders", systemImage: "folder", action: manageFolders)
        } header: {
            Text("Google Drive for desktop")
        } footer: {
            Text("Choose My Drive in Finder to search local titles without setting up the Google API. Selecting your home folder or disk also discovers Drive accounts.")
        }
    }
}

private struct LiveSafariSettings: View {
    @ObservedObject var model: LauncherModel

    var body: some View {
        Toggle("Search live Safari bookmarks", isOn: Binding(
            get: { model.liveSafariBookmarks },
            set: { enabled in Task { await model.setLiveSafariBookmarks(enabled) } }
        ))
        .disabled(model.bookmarkBusy)
        if model.liveSafariBookmarks {
            if let issue = model.bookmarkIssue {
                Text(issue.localizedDescription).foregroundStyle(.secondary)
                if issue == .permission,
                   let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                    Link("Open Full Disk Access settings", destination: url)
                }
                Text("To use an export, turn this off and open Safari Imports.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Label("\(model.bookmarkCount.formatted()) indexed", systemImage: "bookmark.fill")
                Text("Keyline checks Safari for changes when you open the launcher and every 15 seconds while active.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button("Refresh bookmarks", systemImage: "arrow.clockwise") {
                Task { await model.refreshSafariBookmarks(force: true) }
            }
            .disabled(model.bookmarkBusy)
        }

        Toggle("Search live Safari history", isOn: Binding(
            get: { model.liveSafariHistory },
            set: { enabled in Task { await model.setLiveSafariHistory(enabled) } }
        ))
        .disabled(model.safariBusy)

        if model.liveSafariHistory {
            if model.safariBusy && model.safariCount == 0 && model.safariLiveMessage == nil {
                ProgressView("Reading Safari history").controlSize(.small)
            } else if model.safariCount > 0 || model.safariLiveMessage == nil {
                Label("\(model.safariCount.formatted()) pages indexed", systemImage: "clock.arrow.circlepath")
            }
            if let message = model.safariLiveMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
            if model.safariNeedsPermission,
               let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                Link("Open Full Disk Access settings", destination: settings)
                Text("Add Keyline.app in Privacy & Security. If macOS offers folder-specific access, select Safari’s history folders.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button("Refresh Safari history", systemImage: "arrow.clockwise") {
                Task { await model.refreshLiveSafariHistory(force: true) }
            }
            .disabled(model.safariBusy)
        }
    }
}

private struct AppleMailSettings: View {
    @ObservedObject var model: LauncherModel

    var body: some View {
        Toggle("Search local Apple Mail", isOn: Binding(
            get: { model.useAppleMail },
            set: { enabled in Task { await model.setAppleMail(enabled) } }
        ))
        .help("Search subjects in Mail on this Mac. Full Text also checks senders and message previews.")
        if model.useAppleMail {
            Text("Keyline reads the Mail index in memory. Full Text also checks senders and message previews.")
                .font(.footnote).foregroundStyle(.secondary)
            if model.appleMailBusy {
                ProgressView("Updating local Mail index…").controlSize(.small)
            } else if model.appleMailCount > 0 || model.appleMailIssue == nil {
                Label("\(model.appleMailCount.formatted()) recent messages indexed", systemImage: "envelope")
            }
            if model.appleMailOlder {
                Text("Type two or more characters to also search older subjects by phrase.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let issue = model.appleMailIssue {
                Text(issue.localizedDescription).foregroundStyle(.secondary)
            }
            if let issue = model.appleMailIssue, issue == .permission || issue == .unreadable || issue == .unavailable {
                if let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                    Link("Open Full Disk Access settings", destination: settings)
                }
                Text("Add Keyline.app. If offered, allow just ~/Library/Mail. Otherwise Full Disk Access is a broad permission. Quit and reopen Keyline after changing access.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Button("Refresh Apple Mail", systemImage: "arrow.clockwise") {
                Task { await model.refreshAppleMail(force: true) }
            }
            .disabled(model.appleMailBusy)
        }
    }
}

private struct SpotlightSettings: View {
    @ObservedObject var model: LauncherModel
    @State private var filename = ""
    @State private var checking = false
    @State private var feedback: String?
    @State private var matches: [SearchItem] = []
    @State private var check: Task<Void, Never>?

    var body: some View {
        Section {
            Picker("Search scope", selection: Binding(
                get: { model.spotlightScope },
                set: { scope in resetCheck(); model.setSpotlightScope(scope) }
            )) {
                ForEach(SpotlightScope.allCases, id: \.self) { scope in
                    Text(scope.label).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            if model.spotlightScope != .off {
                filenameCheck
            }
        } header: {
            Text("Spotlight filenames")
        } footer: {
            Text(model.spotlightScope == .off
                 ? "Keyline still searches the files and folders you’ve added."
                 : "Spotlight matches names only. Full Text can look inside documents you’ve added to Keyline.")
        }
    }

    private var filenameCheck: some View {
        DisclosureGroup("Test a filename") {
            if model.spotlightScope == .home {
                Label(FolderCatalog.accountHome.path, systemImage: "house")
                    .textSelection(.enabled)
            }
            HStack {
                TextField("Part of a filename", text: $filename)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { runCheck() }
                    .onChange(of: filename) { _, _ in resetCheck() }
                Button("Check") { runCheck() }
                    .disabled(checking || trimmed.isEmpty)
            }
            if checking {
                ProgressView("Checking Spotlight…").controlSize(.small)
            } else if let feedback {
                Text(feedback).font(.footnote).foregroundStyle(.secondary)
                ForEach(matches) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title).lineLimit(1).truncationMode(.middle)
                        Text(item.detail).font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    .textSelection(.enabled)
                    .help(item.url?.path ?? item.title)
                }
            } else {
                Text("Check the Mac’s filename index alone. This query stays on your Mac.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .onDisappear { resetCheck() }
    }

    private var trimmed: String { filename.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func resetCheck() {
        check?.cancel()
        check = nil
        checking = false
        feedback = nil
        matches = []
    }

    private func runCheck() {
        let query = trimmed
        guard !checking, !query.isEmpty else { return }
        resetCheck()
        checking = true
        check = Task { @MainActor in
            do {
                let result = try await model.checkSpotlight(query)
                guard !Task.isCancelled else { return }
                matches = Array(result.items.prefix(3))
                if result.partial {
                    feedback = "Partial Spotlight results. Try a more specific filename."
                } else if matches.isEmpty {
                    feedback = "No filename matches from Spotlight in this scope."
                } else if result.items.count > matches.count {
                    feedback = "Showing 3 of \(result.items.count) Spotlight matches."
                } else {
                    feedback = "Found in Spotlight."
                }
            } catch {
                guard !Task.isCancelled else { return }
                feedback = error.localizedDescription
            }
            checking = false
            check = nil
        }
    }
}
#endif
