import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

struct DeviceSyncStatus {
    var folder: String?
    var connected: Bool { folder != nil }
    var busy = false
    var lastSync: Date?
    var indexDate: Date?
    var bookmarks = 0
    var history = 0
    var shortcuts = 0
    var macLearning: Bool?
    var notice: String?
}

extension DeviceSyncOptions {
    private static let storage = "keyline.deviceOptions.v1"
    static var saved: Self {
        guard let data = UserDefaults.standard.data(forKey: storage),
              let options = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return options
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.storage)
        }
    }
}

struct DeviceSyncSettings: View {
    @ObservedObject var model: LauncherModel
    @Binding var pairingCode: String
    let chooseFolder: () -> Void
    @State private var copied = false
    @State private var confirmDisconnect = false
    @State private var reconnecting = false

    private var status: DeviceSyncStatus { model.pairing }

    private func option(_ key: WritableKeyPath<DeviceSyncOptions, Bool>) -> Binding<Bool> {
        Binding(get: { model.deviceOptions[keyPath: key] }, set: { value in
            var updated = model.deviceOptions
            updated[keyPath: key] = value
            model.setDeviceOptions(updated)
        })
    }

    var body: some View {
        Section {
            if let folder = status.folder {
                Label(folder + " / Keyline Sync", systemImage: "lock.icloud")
                    .lineLimit(2)
                if let sync = status.lastSync {
                    LabeledContent("Last check", value: sync.formatted(date: .abbreviated, time: .shortened))
                }
                if let date = status.indexDate {
                    LabeledContent("Mac index updated") {
                        Text(date.formatted(date: .abbreviated, time: .shortened))
                    }
                }
                Button("Sync now", systemImage: "arrow.triangle.2.circlepath") {
                    Task { await model.periodicPairing(force: true) }
                }
                Button(copied ? "Pairing code copied" : "Copy pairing code", systemImage: "key") {
                    copyCode()
                }
                #if os(macOS)
                Text("On iPhone, paste the code in Device Sync and choose the same parent folder. Keep the code private.")
                    .font(.footnote).foregroundStyle(.secondary)
                #endif
            } else {
                setup
            }
            if status.busy { ProgressView("Syncing…").controlSize(.small) }
            if let notice = status.notice {
                Text(notice).foregroundStyle(.secondary).font(.footnote)
            }
        } header: {
            Text("Device Sync")
        } footer: {
            Text("Keyline encrypts the shared files on this device. Choose a private folder accessible on your Mac and iPhone.")
        }
        .disabled(status.busy)
        .onChange(of: status.connected) { _, _ in
            pairingCode = ""
            reconnecting = false
            copied = false
        }

        #if os(macOS)
        Section {
            Toggle("Safari bookmarks (\(model.bookmarkCount))", isOn: option(\.bookmarks))
            if model.platformExtras && model.deviceOptions.bookmarks && !model.liveSafariBookmarks && model.bookmarkCount == 0 {
                Button("Enable live bookmark search") {
                    Task { await model.setLiveSafariBookmarks(true) }
                }
                .disabled(model.bookmarkBusy)
            } else if model.deviceOptions.bookmarks, let issue = model.bookmarkIssue {
                Text(issue.localizedDescription).foregroundStyle(.secondary).font(.footnote)
            }
            Toggle("Safari history (\(model.safariCount))", isOn: option(\.history))
            if model.platformExtras && model.deviceOptions.history && !model.liveSafariHistory && model.safariCount == 0 {
                Button("Enable live history search") {
                    Task { await model.setLiveSafariHistory(true) }
                }
                .disabled(model.safariBusy)
            } else if model.deviceOptions.history, let issue = model.safariLiveMessage {
                Text(issue).foregroundStyle(.secondary).font(.footnote)
            }
            Toggle("Shortcut names (\(model.activeShortcuts.entries.count))", isOn: option(\.shortcuts))
        } header: {
            Text("Send to iPhone")
        } footer: {
            Text("Only indexed items are included. To refresh automatically, enable device-only sources in General and turn on live Safari or Shortcut indexing. Shortcuts must also exist on your phone.")
        }
        #else
        if status.indexDate != nil {
            Section("From your Mac") {
                LabeledContent("Safari bookmarks", value: status.bookmarks.formatted())
                LabeledContent("Safari history", value: status.history.formatted())
                LabeledContent("Shortcut names", value: status.shortcuts.formatted())
            }
        }
        #endif

        Section {
            Toggle("Sync favorites, recents and abbreviations", isOn: option(\.learning))
            if status.macLearning == false {
                Text("Enable learning sync on your Mac, too.").foregroundStyle(.secondary)
            }
        } footer: {
            Text("Merge favorites, recent opens and title abbreviations for shared items. File paths, contact details, mail contents and Full Text queries stay out of the shared files.")
        }

        if status.connected {
            Section {
                Button("Disconnect this device", role: .destructive) { confirmDisconnect = true }
                    .disabled(status.busy)
                    .confirmationDialog("Disconnect this device?", isPresented: $confirmDisconnect,
                                        titleVisibility: .visible) {
                        Button("Disconnect", role: .destructive) {
                            Task { await model.disconnectPairing() }
                        }
                    } message: {
                        Text("Removes this device’s pairing key and downloaded index. Existing learning and encrypted files in the shared folder are kept.")
                    }
            }
        }
    }

    @ViewBuilder
    private var setup: some View {
        #if os(macOS)
        Text("Choose a folder in iCloud Drive. Keyline creates a Keyline Sync folder inside it and generates a private pairing code.")
        Toggle("Reconnect with an existing code", isOn: $reconnecting)
        if reconnecting { codeField }
        Button("Choose sync folder…", systemImage: "folder.badge.plus") {
            if !reconnecting { pairingCode = "" }
            chooseFolder()
        }
        .disabled(reconnecting && !hasCode)
        #else
        Text("First, set up Device Sync in Keyline on your Mac. Paste the pairing code and choose the same iCloud Drive folder that contains Keyline Sync.")
        codeField
        Button("Choose sync folder…", systemImage: "folder") { chooseFolder() }
            .disabled(!hasCode)
        #endif
    }

    private var hasCode: Bool {
        pairingCode.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count == 43
    }

    private var codeField: some View {
        SecureField("Pairing code", text: $pairingCode)
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.asciiCapable)
            #endif
            .autocorrectionDisabled()
    }

    private func copyCode() {
        guard let code = model.pairingCode() else { return }
        #if os(macOS)
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(code, forType: .string)
        #else
        UIPasteboard.general.setItems([["public.utf8-plain-text": code]],
                                      options: [.expirationDate: Date().addingTimeInterval(120)])
        copied = true
        #endif
    }
}
