import SwiftUI
import UniformTypeIdentifiers

struct GoogleDriveSettings: View {
    @ObservedObject var model: LauncherModel
    let manageFolders: () -> Void
    @State private var clientInput = ""
    @State private var changingClient = false
    @State private var chooseClient = false
    @State private var importingClient = false
    @State private var clientError: String?
    @FocusState private var focused: Bool

    private var driveItemCount: String {
        model.driveCount == 1 ? "1 item" : "\(model.driveCount.formatted()) items"
    }

    var body: some View {
        Section("Account-wide search") {
            if let account = model.account {
                Label(account.email ?? "Connected", systemImage: "checkmark.circle")
                if let updated = model.driveUpdatedAt {
                    Text("\(driveItemCount) · Updated \(updated.formatted(date: .abbreviated, time: .shortened))")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                AutomaticSearchControl(model: model, provider: .drive)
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
                if model.canReconnectDrive {
                    Button("Reconnect Google Drive", systemImage: "person.crop.circle") {
                        Task { await model.connectDrive() }
                    }
                    .disabled(model.driveBusy)
                }
                Button("Disconnect Drive", role: .destructive) { Task { await model.disconnectDrive() } }
                    .disabled(model.driveBusy)
            } else if model.googleConfigured && !changingClient {
                Text("Find filenames in My Drive and shared drives, including while your index is building.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Sign in with Google", systemImage: "person.crop.circle") {
                    Task { await model.connectDrive() }
                }
                .disabled(model.driveBusy)
                Text("Keyline requests read-only access to file information.")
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
                DisclosureGroup("Advanced") {
                    Text("Public Google client ID")
                    Text(id).font(.footnote.monospaced()).textSelection(.enabled)
                    ShareLink(item: id) { Label("Share ID with another device", systemImage: "square.and.arrow.up") }
                    if model.account == nil {
                        Button("Change client ID") {
                            changingClient = true
                            clientInput = ""
                        }
                        .disabled(model.driveBusy)
                        if model.usingImportedClient {
                            Button("Remove saved client ID", role: .destructive) { saveClient(nil) }
                                .disabled(model.driveBusy)
                        }
                        if let clientError { Text(clientError).font(.footnote) }
                    }
                }
            }
        } else {
            Section {
                Button("Open Files & Folders", systemImage: "folder", action: manageFolders)
                    .accessibilityIdentifier("drive-open-files")
                Text("If the folder appears in Files or Finder, add it directly without a Google client ID.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            DisclosureGroup("Create a Google client ID") {
                Text("Enable the Drive API. In Google Auth Platform, create an iOS client with this bundle ID for both iPhone and Mac.")
                    .font(.footnote).foregroundStyle(.secondary)
                Text(Bundle.main.bundleIdentifier ?? "").font(.body.monospaced()).textSelection(.enabled)
                Link("Enable Drive API", destination: URL(string: "https://console.cloud.google.com/apis/library/drive.googleapis.com")!)
                Link("Open Google OAuth clients", destination: URL(string: "https://console.cloud.google.com/auth/clients")!)
                Text("If your Google project is in testing, add yourself as a test user.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var clientSetup: some View {
        Text("Both devices use a Google iOS client ID. Import the configuration or paste the public ID. Never enter a password or client secret.")
            .font(.footnote).foregroundStyle(.secondary)
        Button("Import Google configuration", systemImage: "doc.badge.plus") {
            focused = false
            chooseClient = true
        }
        .disabled(importingClient || model.driveBusy)
        .fileImporter(isPresented: $chooseClient, allowedContentTypes: [.propertyList, .json, .plainText]) { result in
            do { importClient(try result.get()) }
            catch CocoaError.userCancelled { return }
            catch { clientError = error.localizedDescription }
        }
        TextField("Google iOS client ID", text: $clientInput)
            .focused($focused)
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
        focused = false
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
}
