import SwiftUI

struct FastmailSettings: View {
    @ObservedObject var model: LauncherModel
    @State private var editing = false
    @State private var token = ""
    @FocusState private var focused: Bool

    @State private var confirmDisconnect = false

    var body: some View {
        Section {
            if editing || model.fastmail.username == nil {
                editor
            } else if let username = model.fastmail.username {
                Label(username, systemImage: "checkmark.circle")
                Text(model.summary(for: .mail)).foregroundStyle(.secondary)
            }
            if model.fastmail.busy {
                ProgressView("Checking Fastmail…").controlSize(.small)
            }
            if let issue = model.fastmail.message ?? model.fastmail.searchMessage {
                Text(issue).font(.footnote).foregroundStyle(.secondary)
            }
        } footer: {
            if !editing && model.fastmail.username != nil {
                Text("Choose Fastmail in search to include older messages. Keyline encrypts recent headers on this device and loads message text for Quick Look.")
            }
        }
        .disabled(model.fastmail.busy)
        .onDisappear { token = "" }

        if !editing && model.fastmail.username != nil {
            AutomaticSearchControl(model: model, provider: .fastmail)
            Section {
                Button("Refresh Fastmail", systemImage: "arrow.clockwise") {
                    Task { await model.refreshFastmail(force: true) }
                }
                Button("Update API token", systemImage: "key") { editing = true }
                Button("Disconnect Fastmail", role: .destructive) { confirmDisconnect = true }
                    .confirmationDialog("Disconnect Fastmail?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                        Button("Disconnect", role: .destructive) { Task { await model.disconnectFastmail() } }
                    } message: {
                        Text("This removes the token and saved headers from Keyline on this device. Your mail stays in Fastmail.")
                    }
            }
            .disabled(model.fastmail.busy)
        }
    }

    @ViewBuilder
    private var editor: some View {
        Text("Search your inbox and archive with a read-only JMAP token. Keyline saves it in this device’s Keychain.")
        Link("Get a Fastmail API token", destination: URL(string: "https://app.fastmail.com/settings/security/tokens")!)
        SecureField("Fastmail API token", text: $token, prompt: Text("Paste API token"))
            .accessibilityIdentifier("fastmail-token")
            .focused($focused)
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.asciiCapable)
            #else
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
            #endif
            .autocorrectionDisabled()
            .submitLabel(.go)
            .onSubmit { submit() }
        Button(model.fastmail.username == nil ? "Connect Fastmail" : "Save token", action: submit)
            .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        if editing { Button("Cancel") { token = ""; editing = false } }
    }

    private func submit() {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.fastmail.busy, !value.isEmpty else { return }
        focused = false
        Task {
            if await model.connectFastmail(token: value) {
                token = ""
                editing = false
            }
        }
    }
}
