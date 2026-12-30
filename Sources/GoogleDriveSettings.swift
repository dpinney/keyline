import SwiftUI

struct GoogleDriveSettings: View {
    @ObservedObject var model: LauncherModel
    @State private var confirmDisconnect = false

    var body: some View {
        Section {
            if let account = model.account {
                Label(account.email ?? "Connected", systemImage: "checkmark.circle")
                if let updated = model.driveUpdatedAt {
                    LabeledContent(model.driveCount == 1 ? "1 item" : "\(model.driveCount.formatted()) items") {
                        Text(updated.formatted(.relative(presentation: .named)))
                    }
                }
            } else {
                Text("Search file and folder names across My Drive and shared drives. Keyline asks for read-only access to file information.")
            }
            if model.driveBusy {
                ProgressView(model.signingIn ? "Signing in…" : "Updating titles…").controlSize(.small)
            } else if model.account == nil {
                if model.googleConfigured {
                    Button("Sign in with Google", systemImage: "person.crop.circle") {
                        Task { await model.connectDrive() }
                    }
                    .accessibilityIdentifier("drive-connect")
                } else {
                    Text("Google sign-in is unavailable in this build.")
                }
            } else if model.canReconnectDrive {
                Button("Reconnect Google Drive", systemImage: "person.crop.circle") {
                    Task { await model.connectDrive() }
                }
            }
            if let notice = model.driveMessage ?? model.googleWarning {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
            } else if model.driveCoveragePartial {
                Text("Some shared drives could not be indexed. Use the Google Drive filter to search online.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } footer: {
            if model.account != nil {
                Text("Choose Google Drive in search to check online, even while titles are updating.")
            }
        }

        if model.account != nil {
            AutomaticSearchControl(model: model, provider: .drive)
            Section {
                if model.driveOffline {
                    Button("Retry connection", systemImage: "arrow.clockwise") {
                        Task { await model.refreshDrive() }
                    }
                } else {
                    Button("Rebuild Drive index", systemImage: "arrow.clockwise") {
                        Task { await model.refreshDrive(force: true) }
                    }
                }
                Button("Disconnect Google Drive", role: .destructive) { confirmDisconnect = true }
                    .confirmationDialog("Disconnect Google Drive?", isPresented: $confirmDisconnect, titleVisibility: .visible) {
                        Button("Disconnect", role: .destructive) { Task { await model.disconnectDrive() } }
                    } message: {
                        Text("This removes saved Drive titles from Keyline on this device. Your files stay in Google Drive.")
                    }
            }
            .disabled(model.driveBusy)
        }
    }
}
