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
    var peerSources: Set<SharedSource>?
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
                if let source = model.pendingHandoffSource {
                    Text("An item from \(model.peerLabel) is waiting for a match in \(source). Check that both devices have access to the same account or folder.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Dismiss handoff") { model.dismissHandoff() }
                }
                Button("Sync now", systemImage: "arrow.triangle.2.circlepath") {
                    Task { await model.periodicPairing(force: true) }
                }
                Button(copied ? "Pairing code copied" : "Copy pairing code", systemImage: "key") {
                    copyCode()
                }
                #if os(macOS)
                Text("On iPhone, paste the code and select \(folder), the folder containing Keyline Sync. Keep the code private.")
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
            if status.connected {
                Text("Use Tab or the arrow on a shared result to continue on \(model.peerLabel). Offers expire after 24 hours. The other device must have access to the same item.")
            } else {
                Text("Keyline encrypts the shared files on this device. Use a private folder accessible on both devices.")
            }
        }
        .disabled(status.busy)
        .onChange(of: status.connected) { _, _ in
            pairingCode = ""
            reconnecting = false
            copied = false
        }
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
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
            Toggle("Shortcuts (\(model.activeShortcuts.entries.count))", isOn: option(\.shortcuts))
        } header: {
            Text("Send to iPhone")
        } footer: {
            Text("Keyline sends indexed pages, Shortcut names and Tab input types. Install the same Shortcuts on your phone.")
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
            if status.connected, model.deviceOptions.learning, let peer = status.peerSources {
                let local = model.enabledSharedSources
                let here = SharedSource.allCases.filter { peer.contains($0) && !local.contains($0) }
                let there = SharedSource.allCases.filter { local.contains($0) && !peer.contains($0) }
                if here.isEmpty && there.isEmpty {
                    Label("Same sources enabled", systemImage: "checkmark.circle")
                } else {
                    if !here.isEmpty { Text("Set up here: " + here.map(\.rawValue).joined(separator: ", ")) }
                    if !there.isEmpty { Text("Set up on \(model.peerLabel): " + there.map(\.rawValue).joined(separator: ", ")) }
                    Text("Check permissions in Sources. Choose matching folders and accounts on both devices.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Toggle("Sync favorites, recents and abbreviations", isOn: option(\.learning))
            if status.macLearning == false {
                Text("Enable learning sync on your Mac, too.").foregroundStyle(.secondary)
            }
        } footer: {
            Text("Sync shares enabled source names and ranking for matching items. Paths, contact details, mail contents, Full Text queries and destination history stay local.")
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
        Text("On your Mac, choose Device Sync → Copy pairing code. Paste it here, then select the same folder in iCloud Drive.")
        codeField
        Button("Choose sync folder…", systemImage: "folder") { chooseFolder() }
            .disabled(!hasCode)
        #endif
    }

    private var hasCode: Bool {
        SyncFolder.isPairingCode(pairingCode)
    }

    private var codeField: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                SecureField("Pairing code", text: $pairingCode)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.asciiCapable)
                    #endif
                    .autocorrectionDisabled()
                if hasCode {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                        .accessibilityLabel("Code entered")
                } else {
                    PasteButton(payloadType: String.self) { values in
                        if let value = values.first {
                            pairingCode = value.trimmingCharacters(in: .whitespacesAndNewlines)
                            #if os(iOS)
                            if hasCode { chooseFolder() }
                            #endif
                        }
                    }
                }
            }
            if !pairingCode.isEmpty && !hasCode {
                Text("Paste the complete 43-character code.").font(.footnote).foregroundStyle(.secondary)
            } else if hasCode {
                Text("Select the folder containing Keyline Sync.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func copyCode() {
        guard let code = model.pairingCode() else { return }
        #if os(macOS)
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(code, forType: .string)
        let change = NSPasteboard.general.changeCount
        if copied {
            // Avoid retaining the key in memory or erasing a later copy.
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(120))
                if NSPasteboard.general.changeCount == change { NSPasteboard.general.clearContents() }
            }
        }
        #else
        UIPasteboard.general.setItems([["public.utf8-plain-text": code]],
                                      options: [.expirationDate: Date().addingTimeInterval(120)])
        copied = true
        #endif
    }
}
