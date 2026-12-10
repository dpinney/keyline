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
                drive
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
                    Button("Add a browse folder", systemImage: "folder.badge.plus") {
                        importType = .folder
                        showingImporter = true
                    }
                    Button("Add a copy destination", systemImage: "folder.badge.gearshape") {
                        importType = .copyFolder
                        showingImporter = true
                    }
                    Text("Choose a folder again as a copy destination to enable writing there.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    ForEach(Array(model.folderNames.enumerated()), id: \.offset) { _, name in
                        Label(name, systemImage: "folder").font(.footnote)
                    }
                    if let warning = model.folderWarning {
                        Text(warning).font(.footnote).foregroundStyle(.secondary)
                    }
                    if !model.folderNames.isEmpty {
                        Button("Remove indexed folders", role: .destructive) {
                            Task { await model.removeFolders() }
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
            allowedContentTypes: [importType == .learning ? .json : .folder],
            allowsMultipleSelection: false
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
                Text("Set the OAuth client and signing configuration in Configuration/Local.xcconfig, then rebuild.")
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
            guard let url = try result.get().first else { return }
            if importType == .learning {
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
                try model.importLearning(bytes)
            } else {
                let writable = importType == .copyFolder
                Task { await model.addFolder(url, writable: writable) }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private enum ImportType {
        case folder, copyFolder, learning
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
