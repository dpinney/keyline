import SwiftUI
import UniformTypeIdentifiers

struct LauncherSettings: View {
    @ObservedObject var model: LauncherModel
    #if os(macOS)
    var launcher: MacLauncherDelegate?
    #endif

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

    private var cloudAvailable: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "KeylineICloudLearningEnabled") as? String) == "YES"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Keyline settings").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 17)

            Form {
                files
                drive
                mail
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
            .formStyle(.grouped)
        }
        #if os(macOS)
        .frame(width: 510, height: 590)
        #endif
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

    private var files: some View {
        Section("Files") {
            #if os(iOS)
            Text("Choose a folder in iCloud Drive or On My iPhone. If a provider only offers individual files, pin the ones you use.")
                .font(.footnote).foregroundStyle(.secondary)
            #else
            Text("Spotlight searches indexed files. Grant access to a folder or pin a file to use Quick Look on protected documents.")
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
            if !model.folderRoots.isEmpty {
                #if os(iOS)
                Text("\(model.folderCount.formatted()) folder entries" + (model.showingCachedFiles ? " · Includes cached titles" : ""))
                    .font(.footnote).foregroundStyle(.secondary)
                #endif
                Button(model.folderBusy ? "Refreshing Files…" : "Refresh Files", systemImage: "arrow.clockwise") {
                    Task { await model.reloadFolders() }
                }
                .disabled(model.folderBusy)
            }
            if let warning = model.folderWarning {
                Text(warning).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var mail: some View {
        Section("iCloud Mail") {
            if let username = model.mailUsername {
                Label(username, systemImage: "envelope")
                Text("\(model.mailCount.formatted()) inbox messages indexed")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Refresh Inbox", systemImage: "arrow.clockwise") {
                    Task { await model.refreshMail(force: true) }
                }
                .disabled(model.mailBusy)
                Button("Disconnect Mail", role: .destructive) {
                    Task { await model.disconnectMail() }
                }
                .disabled(model.mailBusy)
            } else {
                TextField("iCloud Mail username", text: $mailUsername)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.emailAddress)
                    #endif
                    .autocorrectionDisabled()
                SecureField("App-specific password", text: $mailPassword)
                Button("Connect iCloud Mail", systemImage: "envelope") {
                    let account = mailUsername
                    let password = mailPassword
                    mailPassword = ""
                    Task { await model.connectMail(username: account, appPassword: password) }
                }
                .disabled(model.mailBusy || mailUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || mailPassword.isEmpty)
                Link("Create an app-specific password", destination: URL(string: "https://account.apple.com/")!)
                    .font(.footnote)
            }
            if model.mailBusy {
                ProgressView("Reading iCloud Mail headers").controlSize(.small)
            }
            if let message = model.mailMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary)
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

    private var drive: some View {
        Section("Google Drive") {
            if let account = model.account {
                Label(account.email ?? "Connected", systemImage: "checkmark.circle")
                if let updated = model.driveUpdatedAt {
                    Text("\(model.driveCount.formatted()) items · Updated \(updated.formatted(date: .abbreviated, time: .shortened))")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Button("Refresh index", systemImage: "arrow.clockwise") {
                    Task { await model.refreshDrive(force: true) }
                }
                .disabled(model.driveBusy)
                Button("Disconnect Drive", role: .destructive) { Task { await model.disconnectDrive() } }
                    .disabled(model.driveBusy)
                if model.driveMessage != nil {
                    Button("Reconnect Google Drive", systemImage: "person.crop.circle") {
                        Task { await model.connectDrive() }
                    }
                    .disabled(model.driveBusy)
                }
            } else if model.googleConfigured {
                Button("Connect Google Drive", systemImage: "person.crop.circle") {
                    Task { await model.connectDrive() }
                }
                .disabled(model.driveBusy)
            } else {
                Text("Google sign-in needs a configured build. You can still pin files available through the system picker.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if model.driveBusy {
                ProgressView(model.driveCount == 0 ? "Building local index" : "Checking for changes")
                    .controlSize(.small)
            }
            if model.driveCoveragePartial {
                Text("Google returned partial Shared Drive coverage.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let message = model.driveMessage {
                Text(message).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
    }

    private func receiveImport(_ result: Result<[URL], Error>) {
        do {
            let urls = try result.get()
            guard let url = urls.first else { return }
            if importType == .documents {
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
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private enum ImportType {
        case folder, copyFolder, documents, learning, safari

        var contentTypes: [UTType] {
            switch self {
            case .folder, .copyFolder: [.folder]
            case .documents: [.data, .package]
            case .learning: [.json]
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
