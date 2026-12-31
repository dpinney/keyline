import SwiftUI
import Translation
import UniformTypeIdentifiers

/// The launcher and clipboard both present this view with a fixed selection.
/// Queries stay here; they never enter the account search field.
struct ActionPalette: View {
    let subject: ActionSubject
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("actions.recipes.v1") private var saved = Data()
    @State private var recipes: [ActionRecipe] = []
    @State private var working: ActionSubject?
    @State private var query = ""
    @FocusState private var focused: Bool
    @State private var selection = 0
    @State private var detail: Detail?
    @State private var plan: PlanDraft?
    @State private var translating = false
    @State private var busy = false
    @State private var problem: String?
    @State private var notice: String?

    private enum Detail {
        case review(ReviewMode)
        case recipes
    }

    private var current: ActionSubject { working ?? subject }
    private var matches: [ActionChoice] { ActionChoice.results(query, recipes: recipes) }

    var body: some View {
        NavigationStack {
            Group {
                switch detail {
                case .none: picker
                case .recipes: RecipeList(saved: $saved, recipes: $recipes)
                case .review(let mode):
                    ActionReview(subject: current, mode: mode, busy: $busy, problem: $problem) { text in
                        working = ActionSubject(text: text)
                        back()
                    } finish: { dismiss() }
                }
            }
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(detail == nil ? "Done" : "Back") {
                        if detail == nil { dismiss() } else { back() }
                    }
                    .disabled(busy).keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("action-done")
                }
                if detail == nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            perform(.builtIn(.customize))
                        } label: {
                            Label("Manage actions", systemImage: "slider.horizontal.3")
                        }.disabled(busy).accessibilityIdentifier("action-manage")
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 510, minHeight: 440, idealHeight: 570)
        #else
        .overlay { if scenePhase != .active { Color(uiColor: .systemBackground).ignoresSafeArea() } }
        #endif
        .interactiveDismissDisabled(busy)
        .sheet(item: $plan, onDismiss: { focused = true }) { draft in
            PlanEditor(draft: draft) { kind in
                plan = nil
                notice = kind == .event ? "Event created" : "Reminder created"
            }
        }
        .alert("Action unavailable", isPresented: Binding(
            get: { problem != nil }, set: { if !$0 { problem = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(problem ?? "")
        }
        .onAppear { recipes = ActionRecipe.decode(saved) }
        .onChange(of: saved) { _, data in recipes = ActionRecipe.decode(data) }
    }

    private var title: String {
        switch detail {
        case .none: "Actions"
        case .recipes: "Manage actions"
        case .review(let mode): mode.title
        }
    }

    private var picker: some View {
        let rows = matches
        return VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: current.input.item.icon).foregroundStyle(.tint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: current.title).font(.headline).lineLimit(1)
                    Text(working == nil ? current.input.item.source.title : "Action result")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 2)
                if working != nil {
                    Button("Reset") { working = nil }
                        .help("Use the original selection").disabled(busy)
                }
            }.padding(.horizontal, 18).padding(.vertical, 10)
            HStack(spacing: 9) {
                if busy { ProgressView().controlSize(.small) }
                else { Image(systemName: "magnifyingglass").foregroundStyle(.secondary) }
                TextField("Type an action", text: $query)
                    .textFieldStyle(.plain).focused($focused).autocorrectionDisabled()
                    .accessibilityIdentifier("action-query")
                    #if os(iOS)
                    .textInputAutocapitalization(.never).submitLabel(.go)
                    #endif
                    .onSubmit {
                        if rows.indices.contains(selection) { perform(rows[selection]) }
                    }
                    .onKeyPress(.upArrow) { move(-1, count: rows.count) }
                    .onKeyPress(.downArrow) { move(1, count: rows.count) }
                if !query.isEmpty {
                    Button { query = "" } label: {
                        Label("Clear", systemImage: "xmark.circle.fill").labelStyle(.iconOnly)
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12).frame(minHeight: 42)
            .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 11))
            .padding(.horizontal, 14).padding(.bottom, 10).disabled(busy)
            if let notice {
                Label(notice, systemImage: "checkmark.circle").foregroundStyle(.secondary)
                    .font(.callout).padding(.bottom, 8)
            }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, choice in
                            Button { perform(choice) } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: choice.info.symbol).frame(width: 24).foregroundStyle(.tint)
                                    Text(verbatim: choice.info.title).lineLimit(2)
                                    Spacer(minLength: 4)
                                    if case .recipe(let recipe) = choice {
                                        Text(recipe.kind == .template ? "Template" : "Shortcut")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    if index == selection {
                                        Image(systemName: "return").foregroundStyle(.secondary).accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, 12).padding(.vertical, 6).frame(minHeight: 43)
                                .contentShape(Rectangle())
                                .background(Color.accentColor.opacity(index == selection ? 0.13 : 0),
                                            in: RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("action-" + choice.id)
                            .accessibilityAddTraits(index == selection ? .isSelected : [])
                            .id(choice.id)
                        }
                        if rows.isEmpty {
                            ContentUnavailableView("No matching actions", systemImage: "magnifyingglass")
                        }
                    }.padding(8)
                }
                .scrollDismissesKeyboard(.interactively)
                .onChange(of: selection) { _, index in
                    if rows.indices.contains(index) { proxy.scrollTo(rows[index].id) }
                }
                .onChange(of: query) { _, _ in
                    notice = nil
                    selection = 0
                    if let first = rows.first { proxy.scrollTo(first.id, anchor: .top) }
                }
            }.disabled(busy)
        }
        .onAppear { focused = true }
        .modifier(TranslateSelection(show: $translating, text: current.text) { replacement in
            detail = .review(.result("Translation", replacement))
        })
    }

    private func move(_ offset: Int, count: Int) -> KeyPress.Result {
        guard count > 0 else { return .ignored }
        selection = max(0, min(count - 1, selection + offset))
        return .handled
    }

    private func back() {
        query = ""
        selection = 0
        notice = nil
        detail = nil
    }

    private func perform(_ choice: ActionChoice) {
        guard !busy else { return }
        let item = current
        focused = false
        notice = nil
        if choice == .builtIn(.customize) { detail = .recipes; return }
        guard !item.text.isEmpty else { problem = ActionFailure.emptyText.localizedDescription; return }
        switch choice {
        case .builtIn(.copy):
            do { try PlatformHandoff.copyText(item.text); dismiss() }
            catch { problem = error.localizedDescription }
        case .builtIn(.translate):
            if #available(iOS 17.4, macOS 14.4, *) { translating = true }
            else { detail = .review(.shortcut("Translate", fallback: true)) }
        case .builtIn(.event), .builtIn(.reminder):
            let kind: PlanningKind = choice == .builtIn(.event) ? .event : .reminder
            plan = PlanDraft(kind: kind, input: item.input, notes: item.planNotes)
        case .timed(let kind, let date):
            plan = PlanDraft(kind: kind, input: item.input, start: date, notes: item.planNotes)
        case .builtIn(.email): detail = .review(.mail)
        case .builtIn(.append): detail = .review(.append)
        case .builtIn(.shortcut): detail = .review(.shortcut(""))
        case .recipe(let saved) where saved.kind == .shortcut:
            detail = .review(.shortcut(saved.pattern))
        case .builtIn(let verb):
            transform { try verb.transform(item.text) }
        case .recipe(let recipe):
            transform { try recipe.render(item) }
        }

        func transform(_ operation: @escaping @Sendable () throws -> String) {
            busy = true
            Task {
                defer { busy = false }
                do {
                    let result = try await Task.detached(priority: .userInitiated, operation: operation).value
                    guard !result.isEmpty else { throw ActionFailure.emptyText }
                    detail = .review(.result(choice.info.title, result))
                } catch { problem = error.localizedDescription }
            }
        }
    }
}

private struct TranslateSelection: ViewModifier {
    @Binding var show: Bool
    let text: String
    let replace: (String) -> Void

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 17.4, macOS 14.4, *) {
            content.translationPresentation(isPresented: $show, text: text, replacementAction: replace)
        } else { content }
    }
}

private enum ReviewMode {
    case result(String, String)
    case mail
    case shortcut(String, fallback: Bool = false)
    case append

    var title: String {
        switch self {
        case .result(let name, _): name
        case .mail: "Draft email"
        case .shortcut: "Run shortcut"
        case .append: "Append to file"
        }
    }
}

/// The source is never edited. External handoffs and file writes require
/// explicit review, even when a saved action supplies the shortcut name.
private struct ActionReview: View {
    let subject: ActionSubject
    let mode: ReviewMode
    @Binding var busy: Bool
    @Binding var problem: String?
    let useResult: (String) -> Void
    let finish: () -> Void
    @Environment(\.openURL) private var openURL
    @State private var shortcut = ""
    @State private var picking = false
    @State private var file: URL?
    @State private var receipt: String?

    private var value: String {
        if case .result(_, let text) = mode { return text }
        return subject.text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            switch mode {
            case .result:
                Text(value == subject.text ? "The result matches your selection." : "Original selection unchanged.")
                    .font(.callout).foregroundStyle(.secondary)
            case .mail:
                Text(verbatim: subject.title).font(.headline).lineLimit(2)
                Text("Review the draft and add recipients in your email app.")
                    .font(.callout).foregroundStyle(.secondary)
            case .shortcut(_, let fallback):
                TextField("Shortcut name", text: $shortcut)
                    .autocorrectionDisabled().textFieldStyle(.roundedBorder)
                    .accessibilityIdentifier("action-shortcut-name")
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                Text(fallback
                     ? "On this OS version, enter the name of a translation shortcut you’ve installed. It will receive the text below."
                     : "Use the exact name of a trusted Apple Shortcut. It will receive this text and may run immediately.")
                    .font(.callout).foregroundStyle(.secondary)
            case .append:
                Button { picking = true } label: {
                    Label(file?.lastPathComponent ?? "Choose a text file…", systemImage: "folder")
                        .lineLimit(2).truncationMode(.middle)
                }.accessibilityIdentifier("action-choose-file").disabled(receipt != nil)
                Text("Append on a new line in a UTF-8 text (.txt, .text, .log) or Markdown (.md, .markdown) file. The result can be up to 8 MB.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                Text(verbatim: value).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12).accessibilityIdentifier("action-preview")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            if let receipt {
                Label(receipt, systemImage: "checkmark.circle").font(.callout).foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack { controls }
                VStack(alignment: .leading, spacing: 9) { controls }
            }.buttonStyle(.bordered)
        }
        .padding(16).disabled(busy)
        .onAppear { if case .shortcut(let name, _) = mode { shortcut = name } }
        .fileImporter(isPresented: $picking, allowedContentTypes: Self.fileTypes) { result in
            switch result {
            case .success(let url):
                guard ActionTextFile.extensions.contains(url.pathExtension.lowercased()) else {
                    file = nil
                    problem = ActionFailure.fileType.localizedDescription
                    return
                }
                file = url
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { problem = ActionFailure.fileAccess.localizedDescription }
            }
        }
    }

    private static let fileTypes = ActionTextFile.extensions.compactMap { UTType(filenameExtension: $0) }

    @ViewBuilder private var controls: some View {
        switch mode {
        case .result:
            Button("Copy") {
                do { try PlatformHandoff.copyText(value); finish() }
                catch { problem = error.localizedDescription }
            }
            .buttonStyle(.borderedProminent).keyboardShortcut("c", modifiers: [.command, .shift])
            .accessibilityIdentifier("action-result-copy")
            Button("Next action") { useResult(value) }.accessibilityIdentifier("action-chain")
            Button("Save to history") {
                if ClipStore.shared.addText(value) { receipt = "Saved to clipboard history" }
                else { problem = ClipStore.shared.errorMessage ?? "Couldn’t save the result." }
            }.disabled(receipt != nil)
        case .mail:
            Button("Open draft") { handoff { try subject.mailURL() } }
                .buttonStyle(.borderedProminent).accessibilityIdentifier("action-open-mail")
        case .shortcut:
            Button("Run shortcut") { handoff { try subject.shortcutURL(named: shortcut) } }
                .buttonStyle(.borderedProminent).disabled(shortcut.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("action-run-shortcut")
        case .append:
            if receipt == nil {
                Button("Append") { if let file { append(file) } }
                    .buttonStyle(.borderedProminent).disabled(file == nil)
                    .accessibilityIdentifier("action-append-confirm")
                if busy { ProgressView() }
            } else {
                Button("Done", action: finish).buttonStyle(.borderedProminent)
            }
        }
    }

    private func handoff(_ makeURL: () throws -> URL) {
        guard !busy else { return }
        do {
            let request = try makeURL()
            busy = true
            openURL(request) { accepted in
                busy = false
                if accepted { finish() }
                else { problem = "Couldn’t open the destination app on this device." }
            }
        } catch { problem = error.localizedDescription }
    }

    private func append(_ target: URL) {
        guard !busy, receipt == nil else { return }
        busy = true
        let text = value
        Task {
            defer { busy = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try ActionTextFile.append(text, to: target)
                }.value
                receipt = "Appended to " + target.lastPathComponent
            } catch {
                problem = (error as? ActionFailure ?? .fileAccess).localizedDescription
            }
        }
    }
}

private struct RecipeList: View {
    @Binding var saved: Data
    @Binding var recipes: [ActionRecipe]
    @State private var editing: ActionRecipe?
    @State private var removing: ActionRecipe?

    var body: some View {
        List {
            Section {
                Button { editing = ActionRecipe() } label: {
                    Label("New action", systemImage: "plus")
                }
                .disabled(recipes.count >= 64)
                .accessibilityIdentifier("action-create")
                ForEach(recipes) { recipe in
                    HStack {
                        Button { editing = recipe } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: recipe.name).font(.headline)
                                Text(recipe.kind == .shortcut ? "Shortcut" : "Template")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Button(role: .destructive) { removing = recipe } label: {
                            Label("Delete action", systemImage: "trash").labelStyle(.iconOnly)
                        }.buttonStyle(.borderless)
                    }
                }
            } header: {
                Text("Custom actions")
            } footer: {
                Text("Type an action’s name to format text or run an Apple Shortcut. Names and templates stay on this device. Don’t store secrets in templates.")
            }
        }
        .sheet(item: $editing) { recipe in
            RecipeEditor(draft: recipe, recipes: recipes) { edited in
                var next = recipes
                if let i = next.firstIndex(where: { $0.id == edited.id }) { next[i] = edited }
                else { next.append(edited) }
                try commit(next)
                editing = nil
            }
        }
        .confirmationDialog("Delete this action?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), titleVisibility: .visible, presenting: removing) { recipe in
            Button("Delete " + recipe.name, role: .destructive) {
                try? commit(recipes.filter { $0.id != recipe.id })
            }
        }
    }

    private func commit(_ next: [ActionRecipe]) throws {
        let data = try JSONEncoder().encode(next)
        guard ActionRecipe.decode(data) == next else { throw ActionFailure.templateTooLarge }
        saved = data
        recipes = next
    }
}

private struct RecipeEditor: View {
    @State var draft: ActionRecipe
    @State private var alternatePattern: String?
    let recipes: [ActionRecipe]
    let save: (ActionRecipe) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?

    private var normalized: ActionRecipe {
        var copy = draft
        copy.name = copy.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if copy.kind == .shortcut { copy.pattern = copy.pattern.trimmingCharacters(in: .whitespacesAndNewlines) }
        return copy
    }

    private var duplicate: Bool {
        let name = normalized.name.lowercased()
        return ActionVerb.allCases.contains { $0.info.title.lowercased() == name } ||
            recipes.contains { $0.id != draft.id && $0.name.lowercased() == name }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Action") {
                    TextField("Name", text: $draft.name).accessibilityIdentifier("action-name")
                    Picker("Type", selection: $draft.kind) {
                        Text("Text template").tag(ActionRecipe.Kind.template)
                        Text("Apple Shortcut").tag(ActionRecipe.Kind.shortcut)
                    }
                    .onChange(of: draft.kind) { _, kind in
                        let previous = draft.pattern
                        draft.pattern = alternatePattern ?? (kind == .template ? "{text}" : "")
                        alternatePattern = previous
                    }
                }
                Section {
                    if draft.kind == .template {
                        TextEditor(text: $draft.pattern).font(.body.monospaced()).frame(minHeight: 90)
                            .accessibilityLabel("Template").accessibilityIdentifier("action-template")
                    } else {
                        TextField("Exact shortcut name", text: $draft.pattern)
                            .accessibilityIdentifier("action-target")
                    }
                } footer: {
                    Text(draft.kind == .template
                         ? "Insert {text}, {title} or {url}. You’ll preview the result before using it. Limit 4,096 bytes."
                         : "Choose a trusted shortcut already installed on this device. You’ll review the input before running it.")
                }
                if duplicate {
                    Text("Choose a different action name.").foregroundStyle(.red)
                } else if !draft.name.isEmpty, !normalized.valid {
                    Text("Use a name up to 80 bytes and enter a valid template or shortcut name.").foregroundStyle(.secondary)
                }
                if let problem { Text(problem).foregroundStyle(.red) }
            }
            .formStyle(.grouped).autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .navigationTitle("Custom action")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do { try save(normalized) }
                        catch { problem = error.localizedDescription }
                    }.disabled(!normalized.valid || duplicate)
                    .accessibilityIdentifier("action-save")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 400, idealWidth: 460, minHeight: 390, idealHeight: 470)
        #endif
    }
}
