import SwiftUI
import EventKit
import Contacts
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
import SafariServices
#endif

struct LauncherSettings: View {
    @ObservedObject var model: LauncherModel
    #if os(macOS)
    var launcher: MacLauncherDelegate?
    #endif

    @Environment(\.dismiss) private var dismiss
    @State private var importType: ImportType = .folder
    @State private var showingImporter = false
    @State private var pairingCode = ""
    @State private var exporting = false
    @State private var confirmingHistoryReset = false
    @State private var learningDocument: LearningDocument?
    @State private var errorMessage: String?
    @State private var editingApp = false
    @State private var appName = ""
    @State private var appDestination = ""
    @State private var savingApp = false
    @State private var mailUsername = ""
    @State private var mailPassword = ""

    @State private var editingMail = false
    @State private var clientInput = ""
    @State private var changingClient = false
    @State private var importingClient = false
    @State private var clientError: String?
    @State private var selection: Pane?
    @State private var showingHistory: Bool
    @FocusState private var focused: Entry?

    private enum Entry { case client, username, password }
    private enum Pane: String {
        case general, sync, files, drive, mail, safari, personal, apps, shortcuts
        #if os(macOS)
        case spotlight, updates
        #endif

        init?(source: SearchSource?) {
            switch source {
            case .files: self = .files
            case .drive: self = .drive
            case .mail: self = .mail
            case .bookmark, .safari: self = .safari
            case .contacts, .calendar, .reminders: self = .personal
            case .apps: self = .apps
            case .shortcuts: self = .shortcuts
            case .sample: self = .general
            case nil: return nil
            }
        }

        var title: String {
            switch self {
            case .files: "Folders & Pins"
            case .drive: "Google Drive"
            case .mail: "Mail"
            case .safari: "Safari"
            case .personal: "Apple Sources"
            case .apps: "Apps"
            case .shortcuts: "Shortcuts"
            case .sync: "Device Sync"
            case .general: "General"
            #if os(macOS)
            case .spotlight: "Spotlight"
            case .updates: "Updates"
            #endif
            }
        }

        var icon: String {
            switch self {
            case .files: "folder"
            case .drive: "externaldrive"
            case .mail: "envelope"
            case .safari: "safari"
            case .personal: "person.crop.circle"
            case .apps: "square.grid.2x2"
            case .shortcuts: "square.stack.3d.up"
            case .sync: "lock.icloud"
            case .general: "slider.horizontal.3"
            #if os(macOS)
            case .spotlight: "magnifyingglass"
            case .updates: "arrow.down.circle"
            #endif
            }
        }
    }

    #if os(macOS)
    init(model: LauncherModel, launcher: MacLauncherDelegate?, initialSection: SearchSource?) {
        self.model = model
        self.launcher = launcher
        _selection = State(initialValue: Pane(source: initialSection) ?? .general)
        _showingHistory = State(initialValue: initialSection == .safari)
    }
    #else
    init(model: LauncherModel, initialSection: SearchSource?) {
        self.model = model
        _selection = State(initialValue: Pane(source: initialSection))
        _showingHistory = State(initialValue: initialSection == .safari)
    }
    #endif

    private func select(_ next: Pane?) {
        focused = nil
        if next != .mail {
            mailPassword = ""
            editingMail = false
        }
        if next != .sync { pairingCode = "" }
        selection = next
    }

    private var cloudAvailable: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "KeylineICloudLearningEnabled") as? String) == "YES"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                #if os(iOS)
                if let selection {
                    Button { select(nil) } label: {
                        Label("Back", systemImage: "chevron.left").labelStyle(.iconOnly)
                            .frame(width: 36, height: 44).contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("settings-back")
                    Text(selection.title).font(.headline).accessibilityAddTraits(.isHeader)
                } else {
                    heading
                }
                #else
                heading
                #endif
                Spacer()
                Button("Done") { dismiss() }
                    #if os(iOS)
                    .frame(minHeight: 44)
                    #endif
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Divider()
            #if os(macOS)
            HStack(spacing: 0) {
                List(selection: Binding<Pane?>(get: { selection }, set: { value in
                    if let value { select(value) }
                })) {
                    navigation
                }
                .listStyle(.sidebar)
                .frame(width: 190)
                Divider()
                detail(selection ?? .general)
            }
            #else
            if let selection {
                detail(selection)
            } else {
                List { navigation }.listStyle(.insetGrouped)
            }
            #endif
        }
        #if os(macOS)
        .frame(width: 680, height: 548)
        #endif
        .onDisappear {
            mailPassword = ""
            clientInput = ""
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: importType.contentTypes,
            allowsMultipleSelection: importType == .documents
        ) { result in
            receiveImport(result)
        }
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

    private var heading: some View {
        Text("Keyline settings").font(.title2.bold()).accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private var navigation: some View {
        Section {
            row(.general)
            row(.sync)
            #if os(macOS)
            if launcher != nil { row(.updates) }
            #endif
        }
        Section("Files") {
            row(.files)
            row(.drive)
            #if os(macOS)
            if model.platformExtras { row(.spotlight) }
            #endif
        }
        Section("Sources") {
            row(.mail)
            row(.safari)
            row(.personal)
            row(.apps)
            row(.shortcuts)
        }
    }

    @ViewBuilder
    private func row(_ pane: Pane) -> some View {
        #if os(macOS)
        Label(pane.title, systemImage: pane.icon)
            .frame(minHeight: 23)
            .tag(pane)
        #else
        Button { select(pane) } label: {
            HStack {
                Image(systemName: pane.icon).frame(width: 24).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(pane.title).foregroundStyle(.primary)
                    Text(summary(pane)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("settings-\(pane.rawValue)")
        #endif
    }

    #if os(iOS)
    private func summary(_ pane: Pane) -> String {
        switch pane {
        case .files: model.hasFileGrants ? "\((model.folderCount + model.pinnedFiles.count).formatted()) indexed" : "iCloud Drive and On My iPhone"
        case .drive: model.account == nil ? "Not connected" : driveItemCount
        case .mail: model.mailUsername == nil && model.fastmail.username == nil
            ? "Fastmail and iCloud Mail" : "\((model.mailCount + model.fastmail.count).formatted()) messages"
        case .safari: model.searchableBookmarks + model.searchableHistory > 0
            ? "\(model.searchableBookmarks.formatted()) bookmarks · \(model.searchableHistory.formatted()) pages"
            : "Bookmarks and browsing history"
        case .personal: "Calendar, Contacts and Reminders"
        case .apps: "App links and custom launchers"
        case .shortcuts: model.shortcutCount > 0 ? "\(model.shortcutCount.formatted()) indexed" : "Search and run Apple Shortcuts"
        case .sync: model.pairing.connected ? "Paired with Mac" : "Pair with your Mac"
        case .general: "Search, suggestions and learning"
        }
    }
    #endif

    private func detail(_ pane: Pane) -> some View {
        Form {
            switch pane {
            case .files: files
            case .drive: drive
            case .mail: mail
            case .safari:
                Picker("Safari data", selection: $showingHistory) {
                    Text("Bookmarks").tag(false)
                    Text("History").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                if showingHistory { safariHistory } else { bookmarks }
            case .personal: personal
            case .apps: apps
            case .shortcuts: ShortcutSettings(model: model)
            case .sync:
                DeviceSyncSettings(model: model, pairingCode: $pairingCode) {
                    pick(.deviceFolder)
                }
            case .general: general
            #if os(macOS)
            case .updates:
                if let launcher { UpdateSettings(launcher: launcher) }
            case .spotlight: SpotlightSettings(model: model, addFolder: { pick(.folder) })
            #endif
            }
        }
        .id(pane)
        .formStyle(.grouped)
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
    }

    private var personal: some View {
        let events = model.calendarAccess
        let people = CNContactStore.authorizationStatus(for: .contacts)
        let reminders = EKEventStore.authorizationStatus(for: .reminder)
        return Section("Apple sources") {
            AppleSourceRow(name: "Calendar", icon: "calendar", pane: "Calendars",
                           count: events == .fullAccess ? model.calendarCount : nil,
                           denied: events == .denied || events == .writeOnly, restricted: events == .restricted) {
                await model.enableCalendar()
            }
            AppleSourceRow(name: "Contacts", icon: "person.crop.circle", pane: "Contacts",
                           count: model.contactsAllowed ? model.contactsCount : nil,
                           denied: people == .denied, restricted: people == .restricted) {
                await model.enableContacts()
            }
            #if os(iOS)
            if #available(iOS 18.0, *), people == .limited, let settings = URL(string: UIApplication.openSettingsURLString) {
                Link("Manage limited Contacts access", destination: settings)
            }
            #endif
            AppleSourceRow(name: "Reminders", icon: "checklist", pane: "Reminders",
                           count: model.remindersAllowed ? model.remindersCount : nil,
                           denied: reminders == .denied, restricted: reminders == .restricted) {
                await model.enableReminders()
            }
        }
    }

    @ViewBuilder
    private var general: some View {
        #if os(macOS)
        if let launcher { MacShortcutSettings(launcher: launcher) }
        #endif
        Section("Search") {
            Toggle("Include device-only sources", isOn: Binding(
                get: { model.platformExtras },
                set: { enabled in Task { await model.setPlatformExtras(enabled) } }
            ))
            .disabled(model.changingSources || model.bookmarkBusy || model.safariBusy)
            #if os(macOS)
            Text("Adds Spotlight filename search, Mac apps and local Drive folders. Also enables settings for Apple Mail, live Safari and Shortcuts.")
                .font(.footnote).foregroundStyle(.secondary)
            #else
            Text("Adds iPhone links for Google Maps and Chrome. Leave off to keep the same built-in launchers as your Mac.")
                .font(.footnote).foregroundStyle(.secondary)
            #endif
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

    private func pick(_ type: ImportType) {
        #if os(macOS)
        if type == .folder || type == .copyFolder {
            MacFolderPicker.choose(writable: type == .copyFolder) { url in
                select(.files)
                Task { await model.addFolder(url, writable: type == .copyFolder) }
            }
            return
        }
        #endif
        importType = type
        showingImporter = true
    }

    private var files: some View {
        Section("Folders & Pins") {
            #if os(iOS)
            Text("Search a folder in iCloud Drive or On My iPhone, or pin individual files.")
                .font(.footnote).foregroundStyle(.secondary)
            #else
            Text("Search by filename. Choose Full Text to look inside supported documents in folders you add.")
                .font(.footnote).foregroundStyle(.secondary)
            #endif
            Button("Add Folder", systemImage: "folder.badge.plus") { pick(.folder) }
                .accessibilityIdentifier("settings-add-folder")
            Button("Pin Files", systemImage: "pin") { pick(.documents) }
                .accessibilityIdentifier("settings-pin-files")
            Button("Add a copy destination", systemImage: "folder.badge.gearshape") {
                pick(.copyFolder)
            }
            if model.hasFileGrants {
                ForEach(model.folderRoots + model.pinnedFiles) { item in
                    HStack {
                        VStack(alignment: .leading) {
                            Label(item.title, systemImage: item.icon)
                            Text(item.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            Task { await model.forget(item) }
                        } label: {
                            Image(systemName: "minus.circle").frame(width: 36, height: 36)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Forget \(item.title)")
                        .help("Remove access in Keyline. The original stays in place.")
                    }
                }
                Text("Removing access leaves your files in place. To allow copies, add the folder as a copy destination.")
                    .font(.footnote).foregroundStyle(.secondary)
                if !model.folderRoots.isEmpty {
                    Text("\(model.folderCount.formatted()) folder entries" + (model.showingCachedFiles ? " · Includes cached titles" : ""))
                        .font(.footnote).foregroundStyle(.secondary)
                    #if os(macOS)
                    if model.platformExtras, let count = model.localDriveCount, !model.folderBusy {
                        Text("Google Drive for desktop · \(count.formatted()) local titles")
                            .font(.footnote).foregroundStyle(.secondary)
                        if count == 0 {
                            Text("Missing Drive files? Use Add Folder and choose My Drive directly under Google Drive in Finder.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    #endif
                }
                Button(model.refreshingFiles ? "Refreshing Files…" : "Refresh Files", systemImage: "arrow.clockwise") {
                    Task { await model.refreshFiles() }
                }
                .disabled(model.refreshingFiles)
            }
            #if os(macOS)
            if model.platformExtras {
                Text("Choosing your home folder or disk discovers Google Drive accounts. Add individual folders to index their contents by name.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            #endif
            if let warning = model.folderWarning {
                Text(warning).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var mail: some View {
        FastmailSettings(model: model)
        #if os(macOS)
        if model.platformExtras { AppleMailSettings(model: model) }
        #endif
        if model.mailUsername != nil || editingMail {
            cloudMail
        } else {
            Section("iCloud Mail") {
                Button("Connect iCloud Mail…", systemImage: "icloud") {
                    editingMail = true
                }
                .disabled(model.mailBusy)
                Text(model.mailMessage ?? "Search Inbox, Sent and Archive. Full Text sends your query to iCloud.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var cloudMail: some View {
        Section("iCloud Mail") {
            if let username = model.mailUsername, !editingMail {
                Label(username, systemImage: "envelope")
                Text("\(model.mailCount.formatted()) messages indexed across available mailboxes")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Refresh iCloud Mail", systemImage: "arrow.clockwise") {
                    Task { await model.refreshMail(force: true) }
                }
                .disabled(model.mailBusy)
                Button("Update sign-in", systemImage: "key") {
                    mailUsername = username
                    mailPassword = ""
                    editingMail = true
                    focused = .password
                }
                .disabled(model.mailBusy)
                Button("Disconnect iCloud Mail", role: .destructive) {
                    Task { await model.disconnectMail() }
                }
                .disabled(model.mailBusy)
            } else {
                Text("Use your primary iCloud Mail address and an app-specific password to search Inbox, Sent and Archive. Keep your Apple Account password private.")
                    .font(.footnote).foregroundStyle(.secondary)
                TextField("iCloud Mail address", text: $mailUsername)
                    .textContentType(.username)
                    .focused($focused, equals: .username)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.emailAddress)
                    #endif
                    .autocorrectionDisabled()
                    .submitLabel(.next)
                    .onSubmit { focused = .password }
                    .disabled(model.mailBusy)
                SecureField("App-specific password", text: $mailPassword)
                    .textContentType(.password)
                    .focused($focused, equals: .password)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.asciiCapable)
                    #endif
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit { submitMail() }
                    .disabled(model.mailBusy)
                Button(model.mailUsername == nil ? "Connect iCloud Mail" : "Save sign-in",
                       systemImage: "envelope", action: submitMail)
                    .disabled(!canSubmitMail)
                Button("Cancel") {
                    mailPassword = ""
                    editingMail = false
                    focused = nil
                }
                .disabled(model.mailBusy)
            }
            if model.mailBusy {
                ProgressView("Reading iCloud Mail headers").controlSize(.small)
            }
            if let message = model.mailMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        }
        if editingMail {
            DisclosureGroup("Get an app-specific password") {
                Link("Open Apple Account", destination: URL(string: "https://account.apple.com/")!)
                Text("Under Sign-In and Security, choose App-Specific Passwords. Generate one for Keyline and paste it above. Spaces and dashes are fine.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var canSubmitMail: Bool {
        !model.mailBusy && !mailUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !mailPassword.isEmpty
    }

    private func submitMail() {
        guard canSubmitMail else { return }
        focused = nil
        let username = mailUsername
        let password = mailPassword
        Task {
            if await model.connectMail(username: username, appPassword: password) {
                mailPassword = ""
                editingMail = false
            }
        }
    }

    private var bookmarks: some View {
        Section {
            #if os(macOS)
            if model.platformExtras {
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
                        Text("You can also turn off live search and import a Safari export.")
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        bookmarkStatus
                        Text("Keyline checks Safari for changes when you open the launcher and every 15 seconds while active.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button("Refresh bookmarks", systemImage: "arrow.clockwise") {
                        Task { await model.refreshSafariBookmarks(force: true) }
                    }
                    .disabled(model.bookmarkBusy)
                } else {
                    Text("Live search reads this Mac’s Safari bookmarks without changing them. macOS may ask for access.")
                        .font(.footnote).foregroundStyle(.secondary)
                    bookmarkImport
                }
            } else {
                bookmarkImport
            }
            #else
            bookmarkImport
            #endif
        } header: {
            Text("Bookmarks and Favorites")
        } footer: {
            Text("Search by title or initials in All or Bookmarks. Full Text also matches URLs and folder names.")
        }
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
        Text("Accepts Safari ZIP, HTML or plist files. Import again to refresh.")
            .font(.footnote).foregroundStyle(.secondary)
        if model.bookmarkCount > 0 {
            Button("Clear imported bookmarks", role: .destructive) {
                Task { await model.clearSafariBookmarks() }
            }
            .disabled(model.bookmarkBusy)
        }
    }

    private var safariHistory: some View {
        Section("Safari History") {
            #if os(macOS)
            if model.platformExtras {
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
                } else {
                    Text("Read Safari’s current history on this Mac. macOS may ask you to grant Full Disk Access.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    safariImport
                }
            } else {
                safariImport
            }
            #else
            safariImport
            #endif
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

    private var apps: some View {
        Section("Apps") {
            if model.appsCount > 0 {
                Text("\(model.appsCount.formatted()) app results")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            #if os(macOS)
            if model.platformExtras {
                Button("Refresh installed apps", systemImage: "arrow.clockwise") {
                    Task { await model.reloadApplications() }
                }
            }
            #else
            Text("For an app without a built-in link, create an Open App shortcut in Shortcuts and add its exact shortcut name here.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            #endif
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

    private var driveItemCount: String {
        model.driveCount == 1 ? "1 item" : "\(model.driveCount.formatted()) items"
    }

    @ViewBuilder
    private var drive: some View {
        Section("Google Drive") {
            Text("Connect an account to sync titles to this device. Full Text can also search Google’s index.")
                .font(.footnote).foregroundStyle(.secondary)
            #if os(macOS)
            if model.platformExtras {
                if let count = model.localDriveCount, count > 0 {
                    Label("\(count.formatted()) local Drive titles", systemImage: "folder")
                    Button("Manage local folders", systemImage: "folder") { select(.files) }
                } else if model.account == nil {
                    Button("Use a local Google Drive folder", systemImage: "folder.badge.plus") {
                        select(.files)
                    }
                }
            }
            #endif
            if let account = model.account {
                Label(account.email ?? "Connected", systemImage: "checkmark.circle")
                if let updated = model.driveUpdatedAt {
                    Text("\(driveItemCount) · Updated \(updated.formatted(date: .abbreviated, time: .shortened))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button("Rebuild Drive index", systemImage: "arrow.clockwise") {
                    Task { await model.refreshDrive(force: true) }
                }
                .disabled(model.driveBusy)
                if model.driveOffline {
                    Button("Retry Drive sync", systemImage: "arrow.clockwise") {
                        Task { await model.refreshDrive() }
                    }
                    .disabled(model.driveBusy)
                }
                if (model.driveMessage != nil && !model.driveOffline) || model.googleWarning != nil {
                    Button("Reconnect Google Drive", systemImage: "person.crop.circle") {
                        Task { await model.connectDrive() }
                    }
                    .disabled(model.driveBusy)
                }
                Button("Disconnect Drive", role: .destructive) { Task { await model.disconnectDrive() } }
                    .disabled(model.driveBusy)
            } else if model.googleConfigured && !changingClient {
                Button("Sign in with Google", systemImage: "person.crop.circle") {
                    Task { await model.connectDrive() }
                }
                .disabled(model.driveBusy)
                Text("Search filenames and folders offline after the first sync. Keyline asks for read-only file information.")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                clientSetup
            }
            if model.driveBusy {
                ProgressView(model.signingIn ? "Signing in…" : model.driveCount == 0 ? "Building local index" : "Checking for changes")
                    .controlSize(.small)
            }
            if model.driveCoveragePartial {
                Text("Google returned partial Shared Drive coverage.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let warning = model.googleWarning { Text(warning).font(.footnote) }
            if let message = model.driveMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        if let id = model.googleClientID, !changingClient {
            Section {
                DisclosureGroup("Public client ID") {
                    Text(id).font(.footnote.monospaced()).textSelection(.enabled)
                    ShareLink(item: id) { Label("Share ID with another device", systemImage: "square.and.arrow.up") }
                }
                if model.account == nil {
                    Button("Change client ID") {
                        changingClient = true
                        clientInput = id
                    }
                        .disabled(model.driveBusy)
                    if model.usingImportedClient {
                        Button("Remove saved client ID", role: .destructive) { saveClient(nil) }
                            .disabled(model.driveBusy)
                    }
                    if let clientError { Text(clientError).font(.footnote) }
                }
            }
        } else {
            DisclosureGroup("Create a Google client ID") {
                Text("Enable the Drive API. In Google Auth Platform, create an iOS client with this bundle ID for both iPhone and Mac.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text(Bundle.main.bundleIdentifier ?? "").font(.body.monospaced()).textSelection(.enabled)
                Link("Enable Drive API", destination: URL(string: "https://console.cloud.google.com/apis/library/drive.googleapis.com")!)
                Link("Open Google OAuth clients", destination: URL(string: "https://console.cloud.google.com/auth/clients")!)
                Text("If your Google project is in testing, add yourself as a test user. You can also use Folders & Pins without a Google client.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var clientSetup: some View {
        Text("Import the iOS client file from Google or paste its public client ID. Never enter a password or client secret here.")
            .font(.footnote).foregroundStyle(.secondary)
        Button("Import Google configuration", systemImage: "doc.badge.plus") {
            focused = nil
            pick(.google)
        }
        .disabled(importingClient || model.driveBusy)
        TextField("Google iOS client ID", text: $clientInput)
            .focused($focused, equals: .client)
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.asciiCapable)
            #endif
            .autocorrectionDisabled()
            .submitLabel(.done)
            .onSubmit { saveClient(Data(clientInput.utf8)) }
            .onChange(of: clientInput) { _, _ in clientError = nil }
            .disabled(importingClient || model.driveBusy)
        Button("Save client ID", systemImage: "checkmark") { saveClient(Data(clientInput.utf8)) }
            .disabled(importingClient || model.driveBusy || clientInput.isEmpty)
        if changingClient {
            Button("Cancel") { changingClient = false; clientInput = ""; clientError = nil }
                .disabled(importingClient)
        }
        if importingClient { ProgressView("Reading configuration…").controlSize(.small) }
        if let clientError {
            Text(clientError).font(.footnote).accessibilityIdentifier("client-error")
        }
    }

    private func saveClient(_ bytes: Data?) {
        focused = nil
        do {
            try model.configureDrive(bytes)
            changingClient = false
            clientInput = ""
            clientError = nil
        } catch {
            clientError = error.localizedDescription
        }
    }

    private func importClient(_ url: URL) {
        importingClient = true
        clientError = nil
        Task {
            defer { importingClient = false }
            do {
                let bytes = try await Task.detached(priority: .userInitiated) {
                    try GoogleClient.readConfiguration(at: url)
                }.value
                saveClient(bytes)
            } catch let error as GoogleClient.ImportError {
                clientError = error.localizedDescription
            } catch {
                clientError = "Couldn’t read this file. Download it first or paste its public iOS client ID."
            }
        }
    }

    private func receiveImport(_ result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            guard let url = urls.first else { return }
            switch importType {
            case .deviceFolder:
                let code = pairingCode
                Task { await model.pairDevices(folder: url, code: code) }
            case .google:
                importClient(url)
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

    private enum ImportType {
        case folder, copyFolder, deviceFolder, documents, learning, bookmarks, safari, google

        var contentTypes: [UTType] {
            switch self {
            case .folder, .copyFolder, .deviceFolder: [.folder]
            case .documents: [.data, .package]
            case .learning: [.json]
            case .google: [.propertyList, .json, .plainText]
            case .bookmarks: [.html, .zip, .propertyList]
            case .safari: [.json, .zip]
            }
        }
    }
}

#if os(macOS)
private struct AppleMailSettings: View {
    @ObservedObject var model: LauncherModel

    var body: some View {
        Section("Apple Mail on this Mac") {
            Toggle("Search local Apple Mail", isOn: Binding(
                get: { model.useAppleMail },
                set: { enabled in Task { await model.setAppleMail(enabled) } }
            ))
            Text("Search subjects across the accounts synced in Mail. No password needed. Full Text also checks senders and available message previews.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.useAppleMail {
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
                }.disabled(model.appleMailBusy)
            } else {
                Text("Keyline reads Mail’s index in memory. macOS may require Full Disk Access. Choose only the Mail folder when offered.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
#endif

private struct AppleSourceRow: View {
    let name: String
    let icon: String
    let pane: String
    let count: Int?
    let denied: Bool
    let restricted: Bool
    let request: @MainActor () async -> Void
    @State private var requesting = false

    private var settingsURL: URL? {
        #if os(macOS)
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)")
        #else
        URL(string: UIApplication.openSettingsURLString)
        #endif
    }

    var body: some View {
        LabeledContent {
            if let count {
                Text("\(count.formatted()) indexed").foregroundStyle(.secondary).monospacedDigit()
            } else if restricted {
                Text("Restricted").foregroundStyle(.secondary)
            } else if denied, let url = settingsURL {
                Link("Open Settings", destination: url)
                    .accessibilityLabel("Open \(name) settings")
            } else {
                Button("Allow access") {
                    requesting = true
                    Task {
                        await request()
                        requesting = false
                    }
                }
                .disabled(requesting)
                .accessibilityLabel("Allow \(name) access")
                .accessibilityIdentifier("allow-\(name)")
            }
        } label: {
            Label(name, systemImage: icon)
        }
    }
}

/// The empty Calendar filter also needs a way to refresh an authorized calendar.
struct CalendarControls: View {
    @ObservedObject var model: LauncherModel
    @State private var requesting = false

    var body: some View {
        if model.calendarAccess == .fullAccess {
            Button("Refresh Calendar", systemImage: "arrow.clockwise") {
                Task { await model.reloadCalendar() }
            }
            .disabled(model.calendarBusy)
        } else if model.calendarAccess == .notDetermined {
            Button("Allow Calendar access", systemImage: "calendar") {
                requesting = true
                Task {
                    await model.enableCalendar()
                    requesting = false
                }
            }
            .disabled(requesting)
        } else if model.calendarAccess == .restricted {
            Label("Calendar access is restricted on this device.", systemImage: "lock")
        } else {
            // A denied or write-only grant cannot read event titles.
            #if os(macOS)
            Text("In System Settings → Privacy & Security → Calendars, give Keyline Full Access.")
                .foregroundStyle(.secondary)
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") {
                Link("Open Calendar privacy settings", destination: url)
            }
            #else
            Text("In Keyline’s settings, open Calendars and choose Full Access.")
                .foregroundStyle(.secondary)
            if let url = URL(string: UIApplication.openSettingsURLString) {
                Link("Open Keyline settings", destination: url)
            }
            #endif
        }
    }
}

private struct ShortcutSettings: View {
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
            if model.platformExtras {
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
            Text("Return runs the selected shortcut. Shift+Return previews its name without running it.")
                .font(.footnote).foregroundStyle(.secondary)
            if !model.activeShortcuts.entries.isEmpty {
                Button(copied ? "Names copied" : "Copy names for iPhone", systemImage: "doc.on.doc") {
                    let names = model.activeShortcuts.entries.map(\.name).joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    copied = NSPasteboard.general.setString(names, forType: .string)
                }
                .onChange(of: model.activeShortcuts.entries) { _, _ in copied = false }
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
        Section("Send To") {
            #if os(macOS)
            Text("Right-click a shortcut in search and choose Input from Tab. Pick the kind of text it accepts.")
            #else
            Text("Touch and hold a shortcut in search and choose Input from Tab. Pick the kind of text it accepts.")
            #endif
            Text("Web links and file URLs are passed as text. Add the name 1THT to use the built-in title and link format.")
                .font(.footnote).foregroundStyle(.secondary)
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

#if os(macOS)
private struct SpotlightSettings: View {
    @ObservedObject var model: LauncherModel
    let addFolder: () -> Void
    @State private var filename = ""
    @State private var checking = false
    @State private var feedback: String?
    @State private var matches: [SearchItem] = []
    @State private var check: Task<Void, Never>?

    var body: some View {
        Section("Spotlight") {
            Picker("Search scope", selection: Binding(
                get: { model.spotlightScope },
                set: { scope in resetCheck(); model.setSpotlightScope(scope) }
            )) {
                ForEach(SpotlightScope.allCases, id: \.self) { scope in
                    Text(scope.label).tag(scope)
                }
            }
            .pickerStyle(.segmented)
            if model.spotlightScope == .home {
                Label(FolderCatalog.accountHome.path, systemImage: "house")
                    .textSelection(.enabled)
            }
            Text(model.spotlightScope == .off
                 ? "Keyline still searches folders and files you’ve added."
                 : "Spotlight matches file and folder names only. Full Text can search inside documents you’ve added to Keyline.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if model.spotlightScope != .off {
            DisclosureGroup("Test a filename") {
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
        Section("Missing a folder?") {
            Text("Add a folder or Finder alias to search it independently of Spotlight.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Add Folder or Alias…", systemImage: "folder.badge.plus", action: addFolder)
        }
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
