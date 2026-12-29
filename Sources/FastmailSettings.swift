import SwiftUI

struct FastmailSettings: View {
    @ObservedObject var model: LauncherModel
    @State private var editing = false
    @State private var token = ""
    @FocusState private var focused: Bool

    var body: some View {
        Section {
            if editing {
                editor
            } else if let username = model.fastmail.username {
                Label(username, systemImage: "envelope")
                Text("\(model.fastmail.count.formatted()) recent headers across folders")
                    .font(.footnote).foregroundStyle(.secondary)
                Text("Choose Mail to search older messages. Keyline encrypts recent headers on this device and fetches message text only for Quick Look.")
                    .font(.footnote).foregroundStyle(.secondary)
                AutomaticSearchControl(model: model, provider: .fastmail)
                Button("Refresh Fastmail", systemImage: "arrow.clockwise") {
                    Task { await model.refreshFastmail(force: true) }
                }
                Button("Update API token", systemImage: "key") { editing = true }
                Button("Disconnect Fastmail", role: .destructive) {
                    Task { await model.disconnectFastmail() }
                }
            } else {
                Button("Connect Fastmail…", systemImage: "envelope.badge") { editing = true }
            }
            if model.fastmail.busy {
                ProgressView("Checking Fastmail…").controlSize(.small)
            }
            if let issue = model.fastmail.message ?? model.fastmail.searchMessage {
                Text(issue).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Fastmail")
        }
        .disabled(model.fastmail.busy)
        .onDisappear { token = "" }
    }

    @ViewBuilder
    private var editor: some View {
        Link("Manage Fastmail API tokens", destination: URL(string: "https://app.fastmail.com/settings/security/tokens")!)
        Text("Create a JMAP token for Keyline with Read-only access. Paste it here to save it in this device’s Keychain.")
            .font(.footnote).foregroundStyle(.secondary)
        SecureField("Fastmail API token", text: $token)
            .focused($focused)
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.asciiCapable)
            #endif
            .autocorrectionDisabled()
            .submitLabel(.go)
            .onSubmit { submit() }
        Button(model.fastmail.username == nil ? "Connect Fastmail" : "Save token", action: submit)
            .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        Button("Cancel") { token = ""; editing = false }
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
