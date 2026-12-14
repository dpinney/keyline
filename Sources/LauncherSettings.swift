import SwiftUI
import UniformTypeIdentifiers

struct LauncherSettings: View {
    @ObservedObject var model: LauncherModel
    #if os(macOS)
    var launcher: MacLauncherDelegate?
    #endif

    var initialSection: SearchSource? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var importType: ImportType = .folder
    @State private var showingImporter = false
    @State private var exporting = false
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
    @State private var selectedTab: SettingsTab?
    @FocusState private var focused: Entry?

    private enum Entry { case client, username, password }
    private enum SettingsTab: String, CaseIterable {
        case drive = "Drive"
        case mail = "Mail"
        case files = "Files"
        case more = "More"
    }

    private var tab: SettingsTab {
        if let selectedTab { return selectedTab }
        switch initialSection {
        case nil, .drive: return .drive
        case .mail: return .mail
        case .files: return .files
        default: return .more
        }
    }

    private var cloudAvailable: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "KeylineICloudLearningEnabled") as? String) == "YES"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Keyline settings").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 17)

            Picker("Settings", selection: Binding(get: { tab }, set: { value in
                focused = nil
                if value != .mail { mailPassword = "" }
                selectedTab = value
            })) {
                ForEach(SettingsTab.allCases, id: \.self) { item in Text(item.rawValue).tag(item) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 20)
            .padding(.bottom, 10)

            Form {
                switch tab {
                case .drive: drive
                case .mail: mail
                case .files: files
                case .more: otherSettings
                }
            }
            .id(tab)
            .formStyle(.grouped)
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            #endif
        }
        #if os(macOS)
        .frame(width: 510, height: 590)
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
            if case .failure(let error) = result { errorMessage = error.localizedDescription }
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

    @ViewBuilder
    private var otherSettings: some View {
        safari
        Section("Apple sources") {
            Button("Allow Calendar access", systemImage: "calendar") {
                Task { await model.enableCalendar() }
            }
            if model.calendarCount > 0 {
                Text("\(model.calendarCount.formatted()) events indexed")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if model.contactsAllowed {
                Label("\(model.contactsCount.formatted()) contacts indexed", systemImage: "person.crop.circle")
            } else {
                Button("Allow Contacts access", systemImage: "person.crop.circle") {
                    Task { await model.enableContacts() }
                }
            }
            if model.remindersAllowed {
                Label("\(model.remindersCount.formatted()) open reminders indexed", systemImage: "checklist")
            } else {
                Button("Allow Reminders access", systemImage: "checklist") {
                    Task { await model.enableReminders() }
                }
            }
        }
        apps
        Section("Learned abbreviations") {
            Toggle("Show example files", isOn: Binding(
                get: { model.showExamples },
                set: { enabled in Task { await model.setExamples(enabled) } }
            ))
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
            Button("Import learning", systemImage: "square.and.arrow.down") {
                importType = .learning
                showingImporter = true
            }
        }
        #if os(macOS)
        if let launcher {
            Section("Mac shortcut") {
                Picker("Show Keyline", selection: Binding(
                    get: { launcher.preferredShortcut },
                    set: launcher.useShortcut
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
        #endif
    }

    private var files: some View {
        Section("Files") {
            #if os(iOS)
            Text("Choose a folder in iCloud Drive or On My iPhone. If a provider only offers individual files, pin the ones you use.")
                .font(.footnote).foregroundStyle(.secondary)
            #else
            Text("Keyline searches selected folders alongside Spotlight. For Google Drive for desktop, choose My Drive or a shared drive in Finder. No Google sign-in is needed in Keyline.")
                .font(.footnote).foregroundStyle(.secondary)
            #endif
            Button("Add Folder", systemImage: "folder.badge.plus") {
                importType = .folder
                showingImporter = true
            }
            Button("Pin Files", systemImage: "pin") {
                importType = .documents
                showingImporter = true
            }
            Button("Add a copy destination", systemImage: "folder.badge.gearshape") {
                importType = .copyFolder
                showingImporter = true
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
                Text("Removing access leaves the original files in place. Add the same folder as a copy destination to allow writing.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if model.hasFileGrants {
                if !model.folderRoots.isEmpty {
                    Text("\(model.folderCount.formatted()) folder entries" + (model.showingCachedFiles ? " · Includes cached titles" : ""))
                        .font(.footnote).foregroundStyle(.secondary)
                    #if os(macOS)
                    if let count = model.localDriveCount, !model.folderBusy {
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
            if let warning = model.folderWarning {
                Text(warning).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var mail: some View {
        Section("iCloud Mail") {
            if let username = model.mailUsername, !editingMail {
                Label(username, systemImage: "envelope")
                Text("\(model.mailCount.formatted()) inbox messages indexed")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Refresh Inbox", systemImage: "arrow.clockwise") {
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
                Button("Disconnect Mail", role: .destructive) {
                    Task { await model.disconnectMail() }
                }
                .disabled(model.mailBusy)
            } else {
                Text("Use your primary iCloud Mail address and an app-specific password. Keep your Apple Account password private.")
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
                Button(editingMail ? "Save sign-in" : "Connect iCloud Mail",
                       systemImage: "envelope", action: submitMail)
                    .disabled(!canSubmitMail)
                if editingMail {
                    Button("Cancel") {
                        mailPassword = ""
                        editingMail = false
                        focused = nil
                    }
                    .disabled(model.mailBusy)
                }
            }
            if model.mailBusy {
                ProgressView("Reading iCloud Mail headers").controlSize(.small)
            }
            if let message = model.mailMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        }
        if model.mailUsername == nil || editingMail {
            Section("Need a password?") {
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

    private var safari: some View {
        Section("Safari History") {
            #if os(macOS)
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
            #else
            safariImport
            #endif
        }
    }

    @ViewBuilder
    private var safariImport: some View {
        if model.safariCount > 0 {
            Label("\(model.safariCount.formatted()) pages indexed", systemImage: "clock.arrow.circlepath")
        }
        Button("Import Safari history", systemImage: "square.and.arrow.down") {
            importType = .safari
            showingImporter = true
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
            Button("Refresh installed apps", systemImage: "arrow.clockwise") {
                Task { await model.reloadApplications() }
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

    @ViewBuilder
    private var drive: some View {
        Section("Google Drive") {
            #if os(macOS)
            if let count = model.localDriveCount, count > 0 {
                Label("\(count.formatted()) local Drive titles", systemImage: "folder")
                if model.account == nil {
                    Text("Connect Google for cloud-only items and indexed document text.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else if model.account == nil {
                Button("Use a local Google Drive folder", systemImage: "folder.badge.plus") {
                    selectedTab = .files
                }
            }
            #endif
            if let account = model.account {
                Label(account.email ?? "Connected", systemImage: "checkmark.circle")
                if let updated = model.driveUpdatedAt {
                    Text("\(model.driveCount.formatted()) items · Updated \(updated.formatted(date: .abbreviated, time: .shortened))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button("Rebuild Drive index", systemImage: "arrow.clockwise") {
                    Task { await model.refreshDrive(force: true) }
                }
                .disabled(model.driveBusy)
                if model.driveMessage != nil || model.googleWarning != nil {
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
            Section("Public client ID") {
                Text(id).font(.footnote.monospaced()).textSelection(.enabled)
                ShareLink(item: id) { Label("Share ID with another device", systemImage: "square.and.arrow.up") }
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
            Section("First setup") {
                Text("Enable the Drive API. In Google Auth Platform, create an iOS client with this bundle ID for both iPhone and Mac.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text(Bundle.main.bundleIdentifier ?? "").font(.body.monospaced()).textSelection(.enabled)
                Link("Enable Drive API", destination: URL(string: "https://console.cloud.google.com/apis/library/drive.googleapis.com")!)
                Link("Open Google OAuth clients", destination: URL(string: "https://console.cloud.google.com/auth/clients")!)
                Text("If your Google project is in testing, add yourself as a test user. You can also pin files in the Files tab without a Google client.")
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
            importType = .google
            showingImporter = true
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
            if importType == .google {
                importClient(url)
            } else if importType == .documents {
                Task { await model.addFiles(urls) }
            } else if importType == .learning {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
                try model.importLearning(bytes)
            } else if importType == .safari {
                Task { await model.importSafariHistory(url) }
            } else {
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
        case folder, copyFolder, documents, learning, safari, google

        var contentTypes: [UTType] {
            switch self {
            case .folder, .copyFolder: [.folder]
            case .documents: [.data, .package]
            case .learning: [.json]
            case .google: [.propertyList, .json, .plainText]
            case .safari: [.json, .zip]
            }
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
