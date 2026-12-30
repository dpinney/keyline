import SwiftUI
#if os(macOS)
import AppKit
#endif

struct LauncherSettings: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: LauncherModel
    #if os(macOS)
    let launcher: MacLauncherDelegate?
    @State private var selection: SettingsPane
    @FocusState private var focusedPane: SettingsPane?
    #else
    @State private var path: [SettingsPane]
    #endif

    @State private var confirmingReset = false

    #if os(macOS)
    init(model: LauncherModel, launcher: MacLauncherDelegate?, initialSection: SearchSource?) {
        self.model = model
        self.launcher = launcher
        _selection = State(initialValue: SettingsPane.source(initialSection ?? .drive))
    }
    #else
    init(model: LauncherModel, initialSection: SearchSource?) {
        self.model = model
        _path = State(initialValue: initialSection.map { [.source($0)] } ?? [])
    }
    #endif

    var body: some View {
        settings
            .alert("Keyline", isPresented: Binding(
                get: { model.actionError != nil },
                set: { if !$0 { model.actionError = nil } }
            )) {
                Button("OK") { model.actionError = nil }
            } message: { Text(model.actionError ?? "") }
    }

    #if os(macOS)
    private var settings: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Keyline Settings").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Done") { dismiss() }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            Divider()
            HStack(spacing: 0) {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) { navigation }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 16)
                }
                .frame(width: 222)
                .background(Color.primary.opacity(0.035))
                .onMoveCommand { direction in
                    guard direction == .up || direction == .down else { return }
                    let panes = SettingsGroup.allCases.flatMap(\.panes)
                    guard let current = panes.firstIndex(of: focusedPane ?? selection) else { return }
                    let next = current + (direction == .up ? -1 : 1)
                    guard panes.indices.contains(next) else { return }
                    selection = panes[next]
                    focusedPane = selection
                }
                Divider()
                VStack(alignment: .leading, spacing: 0) {
                    Text(selection.title)
                        .font(.title2.weight(.semibold))
                        .padding(.horizontal, 20)
                        .padding(.top, 20)
                        .accessibilityAddTraits(.isHeader)
                    detail(selection)
                }
            }
        }
        .frame(width: 710, height: 525)
    }
    #else
    private var settings: some View {
        NavigationStack(path: $path) {
            List { navigation }
                .listStyle(.insetGrouped)
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { done }
                .navigationDestination(for: SettingsPane.self) { pane in
                    detail(pane)
                        .navigationTitle(pane.title)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { done }
                }
        }
    }

    private var done: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button("Done") { dismiss() }
        }
    }
    #endif

    private var navigation: some View {
        ForEach(SettingsGroup.allCases, id: \.self) { group in
            Section {
                ForEach(group.panes, id: \.self) { pane in
                    #if os(macOS)
                    Button {
                        selection = pane
                        focusedPane = pane
                    } label: {
                        HStack(spacing: 4) {
                            rowLabel(pane)
                            Spacer(minLength: 0)
                            if selection == pane {
                                Image(systemName: "checkmark")
                                    .font(.caption.bold()).foregroundStyle(.tint)
                            }
                        }
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
                        .background(Color.accentColor.opacity(selection == pane ? 0.12 : 0),
                                    in: RoundedRectangle(cornerRadius: 9))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focused($focusedPane, equals: pane)
                    .accessibilityAddTraits(selection == pane ? .isSelected : [])
                    .accessibilityIdentifier("settings-\(pane.key)")
                    #else
                    NavigationLink(value: pane) { rowLabel(pane) }
                        .accessibilityIdentifier("settings-\(pane.key)")
                    #endif
                }
            } header: {
                Text(group.title)
                    #if os(macOS)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 14)
                    .padding(.leading, 10)
                    .padding(.bottom, 3)
                    #endif
                    .textCase(nil)
                    .accessibilityIdentifier("settings-group-\(group)")
            }
            .headerProminence(.increased)
        }
    }

    private func rowLabel(_ pane: SettingsPane) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(pane.title)
                Text(summary(pane)).font(.caption).foregroundStyle(.secondary)
            }
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
        } icon: {
            Image(systemName: pane.icon).foregroundStyle(.tint).frame(width: 20)
        }
    }

    private func summary(_ pane: SettingsPane) -> String {
        switch pane {
        case .general:
            #if os(macOS)
            "Hotkey and updates"
            #else
            "History and suggestions"
            #endif
        case .source(let source):
            model.summary(for: source)
        }
    }

    private func detail(_ pane: SettingsPane) -> some View {
        Form {
            switch pane {
            case .source(.drive): GoogleDriveSettings(model: model)
            case .source(.mail): FastmailSettings(model: model)
            case .source(let source): AppleAccessSettings(model: model, source: source)
            case .general: general
            }
        }
        .id(pane)
        .formStyle(.grouped)
        #if os(iOS)
        .scrollDismissesKeyboard(.interactively)
        #endif
    }

    @ViewBuilder
    private var general: some View {
        #if os(macOS)
        if let launcher { MacShortcutSettings(launcher: launcher) }
        #endif
        Section {
            Toggle("Suggest frequent actions", isOn: Binding(
                get: { model.suggestsDestinations }, set: model.setSuggestsDestinations
            ))
            .accessibilityIdentifier("tab-suggestions")
            Button("Clear search history…", role: .destructive) { confirmingReset = true }
                .confirmationDialog("Clear your search history on this device?",
                                    isPresented: $confirmingReset, titleVisibility: .visible) {
                    Button("Clear history", role: .destructive) { model.clearLearning() }
                } message: {
                    Text("This removes recents, favorites, abbreviations and action suggestions. Your accounts stay connected.")
                }
        } header: {
            Text("Search")
        } footer: {
            Text("Keyline remembers what you open on this device. Press Tab or tap the actions button on a result to see what you can do with it.")
        }
        #if os(macOS)
        if let launcher { UpdateSettings(launcher: launcher) }
        #else
        Section {
            Link("Privacy Policy", destination: URL(string: "https://github.com/dpinney/keyline/blob/main/PRIVACY.md")!)
            Link("Support", destination: URL(string: "https://github.com/dpinney/keyline/blob/main/SUPPORT.md")!)
            LabeledContent("Keyline", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
        }
        #endif
    }
}

#if os(macOS)
private struct MacShortcutSettings: View {
    @ObservedObject var launcher: MacLauncherDelegate

    var body: some View {
        Section("Keyboard shortcut") {
            Picker("Show Keyline", selection: Binding(
                get: { launcher.preferredShortcut }, set: launcher.useShortcut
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
}

private struct UpdateSettings: View {
    @ObservedObject var launcher: MacLauncherDelegate
    static let installed: String = {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        guard let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String else { return version }
        return "\(version) (\(build))"
    }()

    var body: some View {
        Section("Updates") {
            LabeledContent("Installed version", value: Self.installed)
            if launcher.canUpdate {
                Toggle("Install updates automatically", isOn: Binding(
                    get: { launcher.automaticUpdates }, set: { launcher.setAutomaticUpdates($0) }
                ))
                Button("Check for Updates…") { launcher.checkForUpdate() }
                    .disabled(launcher.checkingUpdate)
                Text(launcher.updateStatus)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                if launcher.automaticUpdates && !launcher.checkingUpdate {
                    if let next = launcher.nextAutomaticCheck {
                        LabeledContent("Next check after", value: next.formatted(date: .abbreviated, time: .shortened))
                    }
                    Text("Keyline checks and restarts while the launcher is hidden.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } else if launcher.usesTestFlight {
                Text("Open TestFlight to update Keyline or manage automatic updates.")
                    .foregroundStyle(.secondary)
            } else {
                Button("Get the Mac installer for automatic updates…") { launcher.checkForUpdate() }
            }
        }
    }
}
#endif
