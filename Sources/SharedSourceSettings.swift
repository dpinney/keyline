import SwiftUI
import EventKit
import Contacts
#if os(iOS)
import UIKit
#endif

struct FileAccessSettings: View {
    @ObservedObject var model: LauncherModel
    let pick: (SettingsImport) -> Void

    var body: some View {
        Section {
            Text("Choose the same iCloud Drive folder on your Mac and iPhone. You can also pin files. Local folders stay on this device.")
                .font(.footnote).foregroundStyle(.secondary)
            Button("Add Folder", systemImage: "folder.badge.plus") { pick(.folder) }
                .accessibilityIdentifier("settings-add-folder")
            Button("Pin Files", systemImage: "pin") { pick(.documents) }
                .accessibilityIdentifier("settings-pin-files")
            Button("Add a writable folder", systemImage: "folder.badge.gearshape") {
                pick(.copyFolder)
            }
        } header: {
            Text("Search by filename")
        } footer: {
            Text("Full Text looks inside supported documents. Use Actions to copy or move files to writable folders.")
        }
        if model.hasFileGrants {
            Section {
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
                if !model.folderRoots.isEmpty {
                    Text("\(model.folderCount.formatted()) folder entries" + (model.showingCachedFiles ? " · Includes cached titles" : ""))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Button(model.refreshingFiles ? "Refreshing Files…" : "Refresh Files", systemImage: "arrow.clockwise") {
                    Task { await model.refreshFiles() }
                }
                .disabled(model.refreshingFiles)
            } header: {
                Text("Added on this device")
            } footer: {
                Text("Removing access leaves the originals in place.")
            }
        }
        if let warning = model.folderWarning {
            Text(warning).font(.footnote).foregroundStyle(.secondary)
        }
    }
}

struct AutomaticSearchControl: View {
    @ObservedObject var model: LauncherModel
    let provider: OnlineAccount

    private var explanation: String {
        switch provider {
        case .drive: "If a filename is missing or Drive is still indexing, All sends your search to Google after you pause."
        case .iCloudMail: "To find older subjects, All sends your search to iCloud Mail after you pause."
        case .fastmail: "To find older subjects, All sends your search to Fastmail after you pause."
        }
    }

    var body: some View {
        Toggle("Search online from All", isOn: Binding(
            get: { model.automaticallySearches(provider) },
            set: { model.setAutomaticSearch($0, for: provider) }
        ))
        .accessibilityIdentifier("automatic-\(provider.rawValue)")
        Text(explanation + " Two characters minimum. This device only.")
            .font(.footnote).foregroundStyle(.secondary)
    }
}

struct MailAccountSettings: View {
    @ObservedObject var model: LauncherModel
    @State private var mailUsername = ""
    @State private var mailPassword = ""
    @State private var editingMail = false
    @FocusState private var focused: Entry?
    private enum Entry { case username, password }

    var body: some View {
        FastmailSettings(model: model)
        if model.mailUsername != nil || editingMail {
            cloudMail
                .onDisappear { mailPassword = "" }
        } else {
            Section("iCloud Mail") {
                Button("Connect iCloud Mail…", systemImage: "icloud") {
                    editingMail = true
                }
                .disabled(model.mailBusy)
                Text(model.mailMessage ?? "Search Inbox, Sent and Archive.")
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
                AutomaticSearchControl(model: model, provider: .iCloudMail)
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
}

struct PersonalAccessSettings: View {
    @ObservedObject var model: LauncherModel

    var body: some View {
        let events = model.calendarAccess
        let people = CNContactStore.authorizationStatus(for: .contacts)
        let reminders = EKEventStore.authorizationStatus(for: .reminder)
        return Section {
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
        } header: {
            Text("Access on this device")
        } footer: {
            Text("Use the same accounts on your Mac and iPhone and grant access on each device. Local calendars, lists and contacts stay on that device.")
        }
    }
}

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
