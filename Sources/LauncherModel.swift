import Foundation
import EventKit
import SwiftUI
import Combine

@MainActor
final class LauncherModel: ObservableObject {
    #if DEBUG && targetEnvironment(simulator) && os(iOS)
    @Published var smokeStatus = "pending"
    @Published var smokeTiming = ""
    #endif
    @Published private var searchText = ""
    @Published private var filter: SearchSource?
    // A URL is not a request to forward its contents. Navigation
    // and account refreshes must keep the original query local.
    private var localLaunchQuery = false
    // Accept typing immediately while the action and recipient index is built.
    @Published private var nextFilter: String?
    var preparingDestinations: Bool { nextFilter != nil }
    var editorText: String {
        get { nextFilter ?? query }
        set {
            if nextFilter != nil { nextFilter = newValue }
            else { query = newValue }
        }
    }
    var query: String {
        get { searchText }
        set {
            guard newValue != searchText else { return }
            if isGlobalSearch && newValue.isEmpty { localLaunchQuery = false }
            searchText = newValue
            updateSearch()
        }
    }
    var source: SearchSource? {
        get { filter }
        set {
            guard newValue != filter else { return }
            filter = newValue
            updateSearch()
        }
    }

    @Published private(set) var suggestsDestinations = !UserDefaults.standard.bool(forKey: "disableTabSuggestions")
    @Published private var destinationHistory = DestinationHistory.load()
    private var suggestionRevision = 0
    @Published private(set) var searchesFullText = false
    @Published private var driveLookup: Task<Void, Never>?
    @Published private var driveLookupIssue: String?
    var lookupInProgress: Bool { driveLookup != nil || fastmail.searching }
    var fullTextSearching: Bool { searchesFullText && lookupInProgress }
    var lookupStatus: String? {
        if searchesFullText && isGlobalSearch && hasQuery && query.trimmingCharacters(in: .whitespacesAndNewlines).count < 2,
           source == nil || source == .drive || source == .mail {
            return "Type at least two characters to search contents."
        }
        return driveLookupIssue
    }
    @Published private var onlinePermissions = OnlineSearchPermissions()

    private func accountKey(for provider: OnlineAccount) -> String? {
        switch provider {
        case .drive: account?.id
        case .fastmail: fastmail.namespace
        }
    }

    func automaticallySearches(_ provider: OnlineAccount) -> Bool {
        onlinePermissions.allows(provider, owner: accountKey(for: provider))
    }

    func setAutomaticSearch(_ enabled: Bool, for provider: OnlineAccount) {
        guard let owner = accountKey(for: provider), automaticallySearches(provider) != enabled else { return }
        onlinePermissions.set(provider, owner: enabled ? owner : nil)
        guard isGlobalSearch, source == nil, !searchesFullText, hasQuery else { return }
        if provider == .fastmail {
            cancelFastmailSearch()
            rank(retaining: selectedID)
            scheduleFastmailSearch()
        } else {
            scheduleDriveSearch(retaining: selectedID)
        }
    }

    func forgetAutomaticSearch(_ provider: OnlineAccount) {
        onlinePermissions.set(provider, owner: nil)
    }

    var showingHome: Bool { isGlobalSearch && source == nil && !hasQuery }

    func connected(_ source: SearchSource) -> Bool {
        switch source {
        case .drive: account != nil
        case .mail: fastmail.username != nil && !fastmailStore.needsToken
        case .calendar: calendarAccess == .fullAccess
        case .contacts: contactsAllowed
        case .reminders: remindersAllowed
        case .clipboard, .snippets: true
        }
    }

    // A granted permission and an account-backed store are independent.
    // Keep empty lists distinct from devices with no synced store at all.
    func missingAccount(_ source: SearchSource) -> Bool {
        guard connected(source) else { return false }
        switch source {
        case .calendar: return calendar.missingAccount
        case .contacts: return contacts.missingAccount
        case .reminders: return reminders.missingAccount
        case .drive, .mail, .clipboard, .snippets: return false
        }
    }

    var needsSourceSetup: Bool {
        !initialLoad && !driveBusy && !fastmail.busy &&
            !SearchSource.accounts.contains { connected($0) && !missingAccount($0) }
    }

    var manualOnlineSources: Set<SearchSource> {
        guard isGlobalSearch, source == nil, !searchesFullText else { return [] }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2, text.utf8.count <= 512, SearchInput.allowsExplicitText(query) else { return [] }
        // Offer the manual button when this particular query stays on device.
        let automatic = lookupPlan
        var manual = Set<SearchSource>()
        if account != nil, !driveOffline, !automatic.drive {
            manual.insert(.drive)
        }
        if connected(.mail), !automatic.fastmail {
            manual.insert(.mail)
        }
        return manual
    }

    private var lookupPlan: OnlineLookup {
        let allowed = !localLaunchQuery && source == nil && !searchesFullText
            ? Set(OnlineAccount.allCases.filter { automaticallySearches($0) }) : []
        return OnlineLookup(source: source, fullText: searchesFullText, query: query, automatic: allowed)
    }

    @Published private(set) var results: [SearchItem] = []
    @Published private(set) var selectedID: String?
    @Published private(set) var learnedTarget: String?
    @Published private(set) var driveCount = 0
    @Published private(set) var driveUpdatedAt: Date?
    @Published private(set) var driveCoveragePartial = false
    @Published private(set) var account: GoogleAuth.Account?
    @Published private(set) var driveBusy = false
    private enum DriveNotice: Equatable {
        case offline
        case indexUnavailable
        case message(String)
    }
    @Published private var driveNotice: DriveNotice?
    var driveOffline: Bool { driveNotice == .offline }
    var canReconnectDrive: Bool {
        if case .message = driveNotice { return true }
        return googleWarning != nil
    }
    var showingOnlineDriveResults: Bool {
        isGlobalSearch && (source == .drive || source == nil) && !lookupMatches.isEmpty &&
            results.contains { $0.source == .drive && ranking.index.item(withID: $0.id) != $0 }
    }
    var driveMessage: String? {
        switch driveNotice {
        case .offline:
            return driveCount > 0 ? "Drive is offline. You can still search saved titles."
                : "Drive is offline. Connect to the internet to load file titles."
        case .indexUnavailable:
            return "Drive couldn’t update the index. You can search online or try Rebuild Drive index."
        case .message(let text): return text
        case nil: return nil
        }
    }
    @Published private(set) var calendarAccess: EKAuthorizationStatus = .notDetermined
    @Published private(set) var calendarBusy = true
    @Published private(set) var calendarCount = 0
    @Published private(set) var contactsAllowed = false
    @Published private(set) var remindersAllowed = false
    @Published private(set) var contactsCount = 0
    @Published private(set) var remindersCount = 0
    @Published var fastmail = FastmailModel.Status()
    let fastmailStore = FastmailModel()
    private enum Startup { case idle, loadingSettings, loadingSources, running }
    @Published private var startup = Startup.idle
    var ready: Bool { startup == .loadingSources || startup == .running }
    var initialLoad: Bool { startup != .running }
    @Published private(set) var launchRequest = 0
    @Published private(set) var focusRequest = 0
    @Published var actionError: String?
    @Published var planDraft: PlanDraft?
    @Published private(set) var actionStatus: String?
    private enum NavigationLoad { case folder, send, action }
    @Published private var navigationLoad: NavigationLoad?
    var navigationLoading: Bool { navigationLoad != nil }
    private var navigationTask: Task<Void, Never>?
    @Published private var page: LauncherPage = .search

    private let auth: GoogleAuth
    private let drive: DriveSync
    private let storage = LauncherStorage()
    private let calendar = AppleCalendarSource()
    private let contacts = ContactSource()
    private let reminders = AppleReminderSource()
    private var driveCache: DriveCache? {
        didSet {
            guard driveCache?.snapshot.hasSameIndex(as: oldValue?.snapshot) != true else { return }
            browseRevision += 1
            driveIndex?.cancel()
            driveBrowser = nil
            driveIndex = driveCache.map { value in
                Task.detached(priority: .userInitiated) {
                    let browser = value.snapshot.browser
                    return (SearchIndex(items: value.snapshot.items), browser)
                }
            }
        }
    }
    private var driveIndex: Task<(SearchIndex, DriveBrowser), Never>?
    private var driveBrowser: DriveBrowser?
    private var history: [LauncherPosition] = []
    private var navigationRevision = 0
    private var browseRevision = 0
    private var calendarRevision = 0
    private var calendarItems: [SearchItem] = []
    private var contactItems: [SearchItem] = []
    private var reminderItems: [SearchItem] = []
    private var ranking = LauncherRanking()
    private var learningReadable = false
    var syncUsage: SearchUsage? { initialLoad || !learningReadable ? nil : ranking.usage }

    func applySyncUsage(_ usage: SearchUsage) throws {
        try storage.write(usage, name: "learning.json")
        objectWillChange.send()
        ranking.usage = usage
        rank(retaining: selectedID)
    }

    private var libraryObservers: Set<AnyCancellable> = []
    private var clipIndex = LibrarySearch()
    private var snippetIndex = LibrarySearch()
    private var snippetTask: Task<Void, Never>?
    private var bodyTask: Task<Void, Never>?
    private var libraryBodies: [SearchItem] = []

    private func observeLibrary() {
        ClipStore.shared.$clips.sink { [weak self] clips in
            guard let self else { return }
            // @Published sends the new snapshot before the store itself changes.
            clipIndex = LibrarySearch(clips.map(LibrarySearch.Entry.init(clip:)))
            refreshLibraryMatches()
            if isGlobalSearch && !showingHome { rank(retaining: chosenID) }
        }.store(in: &libraryObservers)
        NotificationCenter.default.publisher(for: .keylineSnippetsChanged).sink { [weak self] _ in
            self?.reloadSnippets()
        }.store(in: &libraryObservers)
        reloadSnippets()
    }

    private func reloadSnippets() {
        snippetTask?.cancel()
        snippetTask = Task { [weak self] in
            let items = (try? await KeyboardBridge.syncItems()) ?? []
            guard !Task.isCancelled else { return }
            let index = await Task.detached(priority: .userInitiated) {
                LibrarySearch(items.compactMap { item in
                    guard let body = try? item.validatedBody() else { return nil }
                    return LibrarySearch.Entry(id: item.id, title: item.title, alias: item.alias, icon: item.kind.symbol,
                                               body: body, value: item.value, pinned: item.isPinned)
                })
            }.value
            guard let self, !Task.isCancelled else { return }
            snippetIndex = index
            refreshLibraryMatches()
            if isGlobalSearch && !showingHome { rank(retaining: chosenID) }
        }
    }

    private func refreshLibraryMatches() {
        bodyTask?.cancel()
        libraryBodies = []
        guard isGlobalSearch, hasQuery, source == nil || source?.isLibrary == true,
              !clipIndex.isEmpty || !snippetIndex.isEmpty else { return }
        let text = query, scope = source
        let clips = clipIndex, snippets = snippetIndex
        let worker = Task.detached(priority: .userInitiated) {
            try? await Task.sleep(for: .milliseconds(75))
            guard !Task.isCancelled else { return [SearchItem]() }
            let a = scope == .snippets ? [] : clips.contents(text)
            let b = scope == .clipboard ? [] : snippets.contents(text)
            return a + b
        }
        bodyTask = Task { [weak self] in
            let matches = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, !matches.isEmpty, let self, isGlobalSearch, query == text, source == scope else { return }
            libraryBodies = matches
            rank(retaining: chosenID)
        }
    }

    private func libraryMatches() -> [SearchItem] {
        guard !showingHome, source == nil || source?.isLibrary == true else { return [] }
        let clips = source == .snippets ? [] : clipIndex.titles(query)
        let snippets = source == .clipboard ? [] : snippetIndex.titles(query)
        return snippets + clips + libraryBodies
    }

    func libraryEntry(_ item: SearchItem) -> LibrarySearch.Entry? {
        if item.source == .snippets { return snippetIndex.entry(for: item) }
        guard item.source == .clipboard, let entry = clipIndex.entry(for: item), let clip = entry.clip,
              clip.expiration(days: ClipStore.shared.retentionDays) > Date() else { return nil }
        return entry
    }

    func copyLibraryItem(_ item: SearchItem) -> Bool {
        guard let entry = libraryEntry(item) else { return false }
        let store = ClipStore.shared
        let copied = entry.clip.map { store.copy($0) } ?? store.copyText(entry.value)
        if copied { actionStatus = "Copied" }
        return copied
    }
    private var lookupMatches: [SearchItem] = []
    // Keep the user's choice independent of the currently available rows.
    // A provider refresh can temporarily leave it outside the index.
    private var chosenID: String?
    private var corrections = SearchUsage.Corrections()
    private var usage: SearchUsage { ranking.usage }
    private var buildRevision = 0
    private var mergingIndexes: Task<SearchIndex, Never>?
    private var refreshedAt: ContinuousClock.Instant?
    private var appleRefreshedAt: ContinuousClock.Instant?

    @Published private(set) var signingIn = false
    var googleConfigured: Bool { auth.client != nil }
    var googleWarning: String? { auth.warning }

    init() {
        #if DEBUG && (os(macOS) || targetEnvironment(simulator))
        (auth, drive) = SimulatorDrive.clients() ?? (GoogleAuth(), DriveSync())
        #else
        auth = GoogleAuth()
        drive = DriveSync()
        #endif
    }

    var selected: SearchItem? { results.first { $0.id == selectedID } }
    var missingSelection: Bool { chosenID != nil && selectedID == nil }
    // A missing learned target leaves the selection empty. Explicit taps
    // and arrow-key selection are still available on the remaining results.
    var missingLearnedTarget: Bool {
        isGlobalSearch && learnedTarget != nil && selectedID == nil && !missingSelection
    }

    var resolvingLearnedTarget: Bool {
        guard missingLearnedTarget, let target = learnedTarget else { return false }
        if initialLoad || lookupInProgress { return true }
        if target.hasPrefix("drive:") { return driveBusy }
        if target.hasPrefix("calendar:") { return calendarBusy }
        if target.hasPrefix("fastmail:") { return fastmail.busy || fastmail.searching }
        return false
    }

    var hasQuery: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var isGlobalSearch: Bool {
        if case .search = page { return true }
        return false
    }

    var canGoBack: Bool { !history.isEmpty || navigationLoading }

    var browsing: Bool {
        if case .folders = page { return true }
        return false
    }

    var browseTitle: String {
        guard case .folders(let folder, _, _, _) = page else { return "Google Drive" }
        return folder?.title ?? "Google Drive"
    }

    var browseAtRoot: Bool {
        if case .folders(nil, _, _, _) = page { return true }
        return false
    }

    var sendTitle: String? { page.send?.origin.title }
    var sendIcon: String? { page.send?.origin.icon }
    var hasDestinationHistory: Bool { !destinationHistory.isEmpty }

    func isSuggested(_ item: SearchItem) -> Bool {
        guard !hasQuery, case .send(let send, _, _) = page else { return false }
        return send.suggestedIDs.contains(item.id)
    }

    func setSuggestsDestinations(_ enabled: Bool) {
        guard enabled != suggestsDestinations else { return }
        clearVisibleSuggestions()
        suggestsDestinations = enabled
        UserDefaults.standard.set(!enabled, forKey: "disableTabSuggestions")
        ClipSync.shared.changed()
    }

    func resetDestinationHistory() {
        clearVisibleSuggestions()
        destinationHistory = DestinationHistory()
        destinationHistory.save()
    }

    private func clearVisibleSuggestions() {
        suggestionRevision += 1
        if page.send != nil || navigationLoad == .send { _ = cancelSend() }
    }

    // Capture only the two classification keys. A dismissed share sheet or
    // canceled draft must not teach Tab or hold on to the original payload.
    private func completedDestination(_ action: SendChoice.Action, rowID: String,
                                      origin: SearchItem) -> () -> Void {
        guard suggestsDestinations, let key = action.suggestedID(rowID: rowID, originID: origin.id)
        else { return {} }
        let revision = suggestionRevision
        let subject = DestinationHistory.subject(origin)
        return { [weak self] in
            guard let self, self.suggestsDestinations, revision == self.suggestionRevision else { return }
            self.destinationHistory.record(key, for: subject, fingerprint: DestinationHistory.fingerprint)
            self.destinationHistory.save()
        }
    }

    var destinationTitle: String {
        return page.send?.step ?? "Actions"
    }
    var destinationHint: String {
        guard let send = page.send else { return "" }
        if results.isEmpty { return "Try another search" }
        if hasQuery || send.step != nil {
            guard let position = results.firstIndex(where: { $0.id == selectedID }) else { return "Choose a destination" }
            return results.count == 1 ? "1 match" : "\(position + 1) of \(results.count)"
        }
        if send.actions["send:people"] != nil { return "Action, name or time" }
        return "Try tomorrow at 9"
    }

    func hasNextStep(_ item: SearchItem) -> Bool {
        guard let send = page.send, let choice = send.actions[item.id] else { return false }
        switch choice {
        case .contacts: return true
        case .person(let person): return person.addresses.count > 1
        case .plan: return true
        default: return false
        }
    }

    var searchPlaceholder: String {
        if preparingDestinations { return "Action or destination" }
        if let send = page.send { return send.step.map { "Filter " + $0 } ?? "Action or destination" }
        if browsing { return "Filter this folder" }
        return searchesFullText ? "Title or contents" : "Title or initials"
    }

    var isReturnTarget: Bool {
        guard isGlobalSearch, hasQuery, let selected else { return false }
        return learnedTarget == selected.id
    }

    func start() async {
        guard startup == .idle else { return }
        startup = .loadingSettings
        Task.detached(priority: .utility) { [launch = Date()] in PreviewFiles.cleanInterrupted(before: launch) }
        observeLibrary()
        let saved: SearchUsage? = await Task.detached(priority: .userInitiated) { [storage] in
            do { return try storage.read(SearchUsage.self, name: "learning.json") }
            catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile { return SearchUsage() }
            catch { return nil }
        }.value
        if let saved { ranking.usage = saved; learningReadable = true }
        startup = .loadingSources
        if hasQuery { rank() }
        // Make each source searchable as it becomes available. Neither
        // network account should delay access to already authorized records.
        async let driveReady: Void = restoreDrive()
        async let mailReady: Void = refreshFastmail()
        await refreshAppleSources()
        startup = .running
        ClipSync.shared.attach(self)
        await driveReady
        await mailReady
    }

    func foregrounded() async {
        guard ready else { return }
        async let updateDrive: Void = refreshDrive()
        async let updateMail: Void = refreshFastmail()
        await refreshAppleSources()
        await updateDrive
        await updateMail
    }

    func refocus() {
        focusRequest += 1
    }

    func launchSearch(_ text: String = "") {
        planDraft = nil
        reset(refocusSearch: false, query: text)
        launchRequest += 1
        refocus()
    }

    func reset(refocusSearch: Bool = true, query: String = "") {
        // Full Text applies only to the active search. A new launch or a
        // successful open must never opt the next query into content search.
        searchesFullText = false
        cancelNavigationLoad()
        page = .search
        history = []
        localLaunchQuery = !query.isEmpty
        searchText = query
        filter = nil
        updateSearch()
        if refocusSearch { refocus() }
    }

    func toggleFullText() {
        guard isGlobalSearch else { return }
        searchesFullText.toggle()
        updateSearch()
        refocus()
    }

    func move(_ offset: Int) {
        // A new arrow selection supersedes a pending Tab. Do not let a
        // late destination page attach itself to the wrong subject.
        guard !results.isEmpty else { return }
        let previous = selectedID
        if let current = results.firstIndex(where: { $0.id == selectedID }) {
            selectedID = results[min(max(current + offset, 0), results.count - 1)].id
        } else {
            selectedID = offset < 0 ? results.last?.id : results.first?.id
        }
        chosenID = selectedID
        if loadingPage && selectedID != previous { cancelNavigationLoad() }
    }

    func isFavorite(_ item: SearchItem) -> Bool { usage.isFavorite(item.id) }
    func isRecent(_ item: SearchItem) -> Bool { usage.isRecent(item.id) }

    func toggleFavorite(_ item: SearchItem) {
        guard isGlobalSearch, !item.source.isLibrary, results.contains(where: { $0.id == item.id }) else { return }
        // A star can change even when the only result stays in place.
        objectWillChange.send()
        ranking.usage.setFavorite(!isFavorite(item), for: item)
        persistLearning()
        rank(retaining: selectedID)
    }

    func prefer(_ item: SearchItem, abbreviation: String? = nil) {
        guard isGlobalSearch, !item.source.isLibrary, results.contains(where: { $0.id == item.id }) else { return }
        let key = (abbreviation ?? query).trimmingCharacters(in: .whitespacesAndNewlines)
        ranking.usage.setPreferred(item, for: key, source: source, fullText: searchesFullText)
        guard usage.preferredID(for: key, source: source, fullText: searchesFullText) == item.id else {
            actionError = "Use at least one letter or number in the abbreviation."
            return
        }
        persistLearning()
        if key != query {
            query = key
        } else {
            chosenID = nil
            rank()
        }
        refocus()
    }

    func forgetAbbreviation() {
        guard isGlobalSearch, learnedTarget != nil else { return }
        ranking.usage.forgetPreference(for: query, source: source, fullText: searchesFullText)
        persistLearning()
        updateSearch()
        refocus()
    }

    func recordOpen(_ item: SearchItem, query: String, source: SearchSource?, fullText: Bool) {
        guard !item.source.isLibrary else { return }
        objectWillChange.send()
        corrections.observe(item, query: query, source: source, fullText: fullText, usage: &ranking.usage)
        ranking.usage.recordOpen(item, query: query, source: source, fullText: fullText)
        persistLearning()
        if self.query == query && self.source == source && searchesFullText == fullText {
            rank(retaining: selectedID)
        }
    }

    func clearLearning() {
        objectWillChange.send()
        ranking.usage = SearchUsage()
        corrections = SearchUsage.Corrections()
        persistLearning()
        resetDestinationHistory()
        reset()
    }

    func connectDrive() async {
        guard !driveBusy else { return }
        driveBusy = true
        let previousNotice = driveNotice
        driveNotice = nil
        signingIn = true
        defer { driveBusy = false; signingIn = false }
        do {
            let signedIn = try await auth.signIn()
            signingIn = false
            await applyAccount(signedIn)
            await syncDrive()
        } catch is CancellationError {
            driveNotice = previousNotice
            return
        } catch {
            driveNotice = .message(error.localizedDescription)
        }
    }

    func disconnectDrive() async {
        guard !driveBusy else { return }
        do { try auth.signOut() }
        catch { driveNotice = .message(error.localizedDescription); return }
        driveBusy = true
        defer { driveBusy = false }
        await clearDrive()
    }

    private func clearDrive() async {
        forgetAutomaticSearch(.drive)
        account = nil
        driveCache = nil
        if !isGlobalSearch || navigationLoading { reset() }
        else { refreshDriveSearch(accountChanged: true) }
        refreshedAt = nil
        driveNotice = nil
        updateDriveSummary()
        try? storage.remove("drive-index.json")
        await rebuild()
    }

    func refreshSources() async {
        if browsing { await refreshDrive(immediate: true); return }
        guard isGlobalSearch else { return }
        let selected = source
        async let files: Void = selected == nil || selected == .drive ? refreshDrive(immediate: true) : ()
        async let messages: Void = selected == nil || selected == .mail ? refreshFastmail(force: true) : ()
        switch selected {
        case .calendar: await reloadCalendar()
        case .contacts: await reloadContacts(reportErrors: true)
        case .reminders: await reloadReminders()
        case .clipboard, .snippets: reloadSnippets(); ClipStore.shared.refresh()
        case .drive, .mail: break
        case nil:
            appleRefreshedAt = nil
            await refreshAppleSources()
        }
        await files
        await messages
    }

    func refreshDrive(force: Bool = false, immediate: Bool = false) async {
        guard account != nil, !driveBusy else { return }
        if !immediate, !force, !driveOffline, let last = refreshedAt,
           ContinuousClock.now - last < .seconds(300) { return }
        let retry = driveOffline
        driveBusy = true
        await syncDrive(forceFullScan: force)
        driveBusy = false
        // An online title search can recover even if the full sync cannot.
        // Keep any other matches in place while retrying only Drive.
        if retry && !driveOffline && isGlobalSearch && hasQuery && (source == .drive || source == nil),
           driveLookup == nil, !showingOnlineDriveResults {
            scheduleDriveSearch(retaining: selectedID)
        }
    }

    // Check again when an action actually runs. A connection or permission
    // can change while the user is choosing a destination.
    func canUse(_ item: SearchItem) -> Bool {
        guard item.source.owns(item.id) else { return false }
        switch item.source {
        case .drive:
            guard let account else { return false }
            if let owner = account.permissionID ?? driveCache?.snapshot.accountID {
                return item.id.hasPrefix("drive:\(owner):")
            }
            return lookupMatches.contains(item)
        case .mail: return canOpenMail(item)
        case .calendar: return event(item)?.title == item.title
        case .contacts: return contact(item)?.name == item.title
        case .reminders: return reminder(item)?.title == item.title
        case .clipboard, .snippets: return libraryEntry(item) != nil
        }
    }

    func canOpenMail(_ item: SearchItem) -> Bool {
        item.source == .mail && canResolveFastmail(item.id)
    }

    func enableCalendar() async {
        do {
            _ = try await calendar.requestAccess()
        } catch {
            actionError = error.localizedDescription
        }
        await reloadCalendar()
    }

    func event(_ item: SearchItem) -> CalendarEventDetail? {
        calendar.detail(for: item.id)
    }

    func reloadCalendar(reindex: Bool = true) async {
        calendarRevision += 1
        let revision = calendarRevision
        calendarBusy = true
        defer { if revision == calendarRevision { calendarBusy = false } }
        calendarAccess = calendar.status
        if calendarAccess != .fullAccess { retirePersonalSource(.calendar) }
        let items = await calendar.items()
        guard revision == calendarRevision, !Task.isCancelled else { return }
        calendarAccess = calendar.status
        calendarItems = calendarAccess == .fullAccess ? items : []
        calendarCount = calendarItems.count
        if reindex { await rebuild() }
    }

    func contact(_ item: SearchItem) -> ContactDetail? {
        contacts.detail(for: item.id)
    }

    func reminder(_ item: SearchItem) -> AppleReminderDetail? {
        reminders.detail(for: item.id)
    }

    func enableContacts() async {
        do {
            let granted = try await contacts.requestAccess()
            await reloadContacts(reportErrors: true)
            if !granted { actionError = "Allow Contacts access in system settings to search your contacts." }
        } catch {
            actionError = error.localizedDescription
        }
    }

    func enableReminders() async {
        do {
            let granted = try await reminders.requestAccess()
            await reloadReminders()
            if !granted { actionError = "Allow Reminders access in system settings to search your reminders." }
        } catch {
            actionError = error.localizedDescription
        }
    }

    func reloadContacts(reindex: Bool = true, reportErrors: Bool = false) async {
        let previous = contactItems
        if !previous.isEmpty && (contacts.limited || !contacts.canRead) {
            contacts.discard()
            contactItems = []
            contactsCount = 0
            invalidateContactDestinations()
            if isGlobalSearch { rank() }
        }
        do {
            let items = try await contacts.items()
            guard !Task.isCancelled else { return }
            contactItems = contacts.canRead ? items : []
        } catch is CancellationError {
            return
        } catch {
            contactItems = []
            if reportErrors { actionError = error.localizedDescription }
        }
        if !previous.isEmpty && previous != contactItems { invalidateContactDestinations() }
        contactsAllowed = contacts.canRead
        contactsCount = contactItems.count
        if reindex { await rebuild() }
    }

    private func invalidateContactDestinations() {
        // The parent menu can hold old recipients even when an address picker
        // is currently visible. Keep unrelated planning drafts.
        if page.send?.origin.source == .contacts { planDraft = nil }
        if navigationLoad == .send || page.send?.includesContacts == true ||
            history.contains(where: { $0.page.send?.includesContacts == true }) {
            _ = cancelSend()
        }
    }

    private func retirePersonalSource(_ source: SearchSource) {
        if page.send?.origin.source == source {
            planDraft = nil
            _ = cancelSend()
        } else if navigationLoad == .send && selected?.source == source {
            cancelNavigationLoad()
        }
        // A simultaneous network refresh can delay the new
        // combined index. Don't leave a revoked result selected in the interim.
        if isGlobalSearch && results.contains(where: { $0.source == source }) { rank() }
    }

    func reloadReminders(reindex: Bool = true) async {
        if reminders.status != .fullAccess {
            remindersAllowed = false
            retirePersonalSource(.reminders)
        }
        let items = await reminders.items()
        guard !Task.isCancelled else { return }
        remindersAllowed = reminders.status == .fullAccess
        reminderItems = remindersAllowed ? items : []
        remindersCount = reminderItems.count
        if reindex { await rebuild() }
    }

    func refreshEventSources() async {
        async let events: Void = reloadCalendar(reindex: false)
        await reloadReminders(reindex: false)
        await events
        await rebuild()
    }

    var canBrowseDrive: Bool { driveBrowser?.browseRoots().isEmpty == false }

    func toggleBrowse() {
        if browsing, sendTitle == nil, !history.isEmpty {
            restorePosition(at: history.startIndex)
            return
        }
        guard isGlobalSearch, !navigationLoading, canBrowseDrive else { return }
        loadFolder(nil)
    }

    func canSend(_ item: SearchItem) -> Bool {
        sendTitle == nil && !item.title.isEmpty && item.source.owns(item.id)
    }

    private func recordURL(for item: SearchItem) -> URL? {
        switch item.source {
        case .calendar: return event(item)?.url
        case .reminders: return reminder(item)?.url
        default: return nil
        }
    }

    private var planningKinds: Set<PlanningKind> {
        var kinds: Set<PlanningKind> = []
        if PlanningKind.canOffer(calendar.status, writable: calendar.hasWritableCalendar) { kinds.insert(.event) }
        if PlanningKind.canOffer(reminders.status, writable: reminders.hasWritableList) { kinds.insert(.reminder) }
        return kinds
    }

    @discardableResult
    func beginSend(_ item: SearchItem? = nil) -> Bool {
        guard let item = item ?? selected, canSend(item), canUse(item) else { return false }
        guard !navigationLoading else { return true }
        let revision = beginNavigationLoad(.send)
        // Opening the action list clears live results. Keep proof of the
        // account that supplied this exact row, even without a cached index.
        let liveDriveOwner = item.source == .drive && lookupMatches.contains(item) ? account?.id : nil
        // Touch can select a different row than the keyboard had highlighted.
        if results.contains(where: { $0.id == item.id }) {
            chosenID = item.id
            selectedID = item.id
        }
        navigationTask = Task {
            let input = ActionInput(item, recordURL: recordURL(for: item))
            let mail = PlatformHandoff.canCompose(input)
            let people = mail ? contacts.emailDestinations : []
            let plans = planningKinds
            let history = suggestsDestinations ? destinationHistory : DestinationHistory()
            let page = await Task.detached(priority: .userInitiated) {
                let catalog = DestinationCatalog(input: input, people: people, canCompose: mail, canPlan: plans)
                let choices = catalog.primary + catalog.contacts
                var send = PendingSend(input: input, choices: choices, liveDriveOwner: liveDriveOwner)
                let candidates = choices.map(\.row)
                let suggestions = history.suggestions(for: DestinationHistory.subject(item), candidates: candidates,
                                                      fingerprint: DestinationHistory.fingerprint)
                send.suggestedIDs = Set(suggestions.map(\.id))
                let first = DestinationHistory.presenting(suggestions, before: catalog.primary.map(\.row))
                return LauncherPage.send(send, first, SearchIndex(items: candidates))
            }.value
            let typed = nextFilter ?? ""
            guard finishNavigationLoad(revision) else { return }
            push(page, initialFilter: typed)
        }
        return true
    }

    // A second Tab can drill into recipients or open a draft for review.
    func advanceDestination(_ row: SearchItem) -> Bool {
        guard let send = page.send else { return false }
        guard !navigationLoading, let action = send.actions[row.id] else { return true }
        let title: String
        let children: [SendChoice]
        switch action {
        case .plan: return activateNavigationItem(row)
        case .contacts:
            title = "Contacts"
            children = send.choices.filter { choice in
                guard case .person(let person) = choice.action else { return false }
                return choice.row.id == person.id
            }
        case .person(let person) where person.addresses.count > 1:
            title = person.name
            children = SendChoice.addresses(person)
        default: return true
        }
        let revision = beginNavigationLoad(.send)
        chosenID = row.id
        navigationTask = Task {
            let next = await Task.detached(priority: .userInitiated) {
                let sub = PendingSend(input: send.input, choices: children, step: title, liveDriveOwner: send.liveDriveOwner)
                let rows = children.map(\.row)
                return LauncherPage.send(sub, rows, SearchIndex(items: rows))
            }.value
            let typed = nextFilter ?? ""
            guard finishNavigationLoad(revision) else { return }
            push(next, initialFilter: typed)
        }
        return true
    }

    @discardableResult
    func cancelSend() -> Bool {
        if navigationLoad == .send {
            cancelNavigationLoad()
            if page.send == nil { return true }
        }
        guard page.send != nil, let index = history.lastIndex(where: { $0.page.send == nil }) else { return false }
        restorePosition(at: index)
        return true
    }

    @discardableResult
    func goBack() -> Bool {
        if loadingPage {
            cancelNavigationLoad()
            return true
        }
        guard let index = history.indices.last else { return false }
        restorePosition(at: index)
        return true
    }

    private func restorePosition(at index: Int, refreshed: LauncherPage? = nil) {
        cancelNavigationLoad()
        let previous = history[index]
        let destination = refreshed ?? previous.page
        // Back remains immediate for the same catalog. A rescan can rename a
        // folder or remove children from an older page in the history.
        if case .folders(let folder, _, _, let revision) = destination, revision != browseRevision {
            loadFolder(folder, restoring: index)
            return
        }
        history.removeSubrange(index...)
        page = destination
        searchText = previous.query
        updateSearch(restoring: previous.selectedID)
        refocus()
    }

    func canEnterFolder(_ item: SearchItem) -> Bool {
        item.source == .drive && item.isFolder && page.send == nil && driveBrowser?.containsFolder(id: item.id) == true
    }

    @discardableResult
    func enterFolder(_ item: SearchItem? = nil) -> Bool {
        guard let item = item ?? selected, canEnterFolder(item) else { return false }
        guard !navigationLoading else { return true }
        chosenID = item.id
        selectedID = item.id
        loadFolder(item)
        return true
    }

    private func loadFolder(_ folder: SearchItem?, restoring index: Int? = nil) {
        let navigation = beginNavigationLoad(.folder)
        navigationTask = Task {
            // A Drive refresh can finish while a large folder is being sorted.
            // Retry that page from the new snapshot unless the user moved on.
            while navigation == navigationRevision {
                let revision = browseRevision
                let browser: DriveBrowser?
                if let driveBrowser { browser = driveBrowser }
                else { browser = await driveIndex?.value.1 }
                guard navigation == navigationRevision else { return }
                guard revision == browseRevision else { continue }
                guard let browser else { reset(); return }
                let next = await Self.folderPage(folder, in: browser, revision: revision)
                guard revision == browseRevision else { continue }
                guard finishNavigationLoad(navigation) else { return }
                if let next {
                    if let index { restorePosition(at: index, refreshed: next) }
                    else { push(next) }
                } else if let index, index > 0 {
                    restorePosition(at: index - 1)
                } else {
                    actionError = "This Google Drive folder is no longer available."
                }
                return
            }
        }
    }

    @discardableResult
    func activateNavigationItem(_ row: SearchItem,
                                onSubject: (@MainActor (SendChoice.SubjectAction, SearchItem) -> Void)? = nil) -> Bool {
        guard let send = page.send else { return false }
        guard !navigationLoading, let action = send.actions[row.id] else { return true }
        chosenID = row.id
        selectedID = row.id
        switch action {
        case .contacts: return advanceDestination(row)
        case .person(let person) where person.addresses.count > 1: return advanceDestination(row)
        default: break
        }
        let revision = beginNavigationLoad()
        let recordChoice = completedDestination(action, rowID: row.id, origin: send.origin)
        navigationTask = Task { [self] in
            do {
                try Task.checkCancellation()
                try validateOrigin(send)
                let status: String?
                switch action {
                case .subject(let operation):
                    guard let onSubject else { throw DestinationFailure.unavailable }
                    guard finishNavigationLoad(revision), cancelSend() else { return }
                    onSubject(operation, send.origin)
                    return
                case .reference:
                    try PlatformHandoff.copyText(send.input.reference)
                    status = send.input.link == nil ? "Title copied" : "Link copied"
                case .originalLink:
                    guard let link = send.input.originalLink, link == recordURL(for: send.origin) else {
                        throw DestinationFailure.unavailable
                    }
                    try PlatformHandoff.copyText(link.absoluteString)
                    status = "Link copied"
                case .share:
                    let failure: (Error) -> Void = { [weak self] error in self?.actionError = error.localizedDescription }
                    try PlatformHandoff.share(send.input, onSuccess: recordChoice, onFailure: failure)
                    finishNavigationLoad(revision)
                    return
                case .contacts: throw DestinationFailure.unavailable
                case .compose, .person, .address:
                    let recipient: String?
                    var blank = false
                    switch action {
                    case .person(let person):
                        recipient = try checkedEmail(person, address: person.addresses[0])
                        blank = person.id == send.origin.id
                    case .address(let person, let address):
                        recipient = try checkedEmail(person, address: address)
                        blank = person.id == send.origin.id
                    default: recipient = nil
                    }
                    try Task.checkCancellation()
                    try await PlatformHandoff.compose(send.input, to: recipient, blank: blank, onSuccess: recordChoice)
                    status = nil
                case .plan(let kind):
                    guard finishNavigationLoad(revision) else { return }
                    guard planningKinds.contains(kind) else {
                        _ = cancelSend()
                        actionError = DestinationFailure.unavailable.localizedDescription
                        return
                    }
                    planDraft = PlanDraft(kind: kind, input: send.input, start: proposedStart)
                    return
                }
                guard finishNavigationLoad(revision) else { return }
                switch action {
                case .compose, .person, .address: break // Mail reports completion separately.
                default: recordChoice()
                }
                _ = cancelSend()
                actionStatus = status
            } catch {
                if finishNavigationLoad(revision) { actionError = error.localizedDescription }
            }
        }
        return true
    }

    private func checkedEmail(_ person: DestinationPerson, address: String) throws -> String {
        guard let current = contacts.detail(for: person.id), current.name == person.name,
              current.emails.contains(where: { $0.value == address }), ActionInput.validAddress(address)
        else { throw DestinationFailure.unavailable }
        return address
    }

    private func validateOrigin(_ send: PendingSend) throws {
        let item = send.origin
        if item.source == .drive {
            if let owner = send.liveDriveOwner {
                guard account?.id == owner else { throw DestinationFailure.unavailable }
            } else {
                guard driveCache != nil, ranking.index.contains(id: item.id) else { throw DestinationFailure.unavailable }
            }
        } else if !canUse(item) {
            throw DestinationFailure.unavailable
        }
    }

    func planDismissed() {
        if let send = page.send, let id = selectedID, case .plan(let kind) = send.actions[id],
           !planningKinds.contains(kind) {
            _ = cancelSend()
        }
        refocus()
    }

    func didCreatePlan(_ kind: PlanningKind) {
        if let send = page.send, let id = selectedID, let action = send.actions[id],
           case .plan(let selectedKind) = action, selectedKind == kind {
            completedDestination(action, rowID: id, origin: send.origin)()
        }
        planDraft = nil
        _ = cancelSend()
        actionStatus = kind == .event ? "Event created" : "Reminder created"
        Task {
            if kind == .event { await reloadCalendar() }
            else { await reloadReminders() }
        }
    }

    private func refreshBrowsePage() async {
        guard case .folders(let folder, _, _, let previous) = page, previous != browseRevision else { return }
        guard let browser = driveBrowser else { reset(); return }
        let revision = browseRevision
        let refreshed = await Self.folderPage(folder, in: browser, revision: revision)
        // Keep the parent up to date even if entering a child is cancelled or
        // fails. Never write that parent over a page the user has moved to.
        guard revision == browseRevision, case .folders(let current, _, _, let active) = page,
              current?.id == folder?.id, active == previous else { return }
        guard let refreshed else { reset(); return }
        page = refreshed
        rank(retaining: selectedID)
    }

    private static func folderPage(_ folder: SearchItem?, in browser: DriveBrowser, revision: Int) async -> LauncherPage? {
        await Task.detached(priority: .userInitiated) { () -> LauncherPage? in
            let current = folder.flatMap { browser.currentFolder(id: $0.id) }
            guard folder == nil || current != nil else { return nil }
            let items = current.map { browser.children(of: $0.id) } ?? browser.browseRoots()
            return .folders(current, items, SearchIndex(items: items), revision: revision)
        }.value
    }

    private func push(_ next: LauncherPage, initialFilter: String = "") {
        history.append(LauncherPosition(page: page, query: query, selectedID: chosenID))
        page = next
        searchText = initialFilter
        updateSearch()
        refocus()
    }

    private var loadingPage: Bool { navigationLoad == .folder || navigationLoad == .send }

    private func beginNavigationLoad(_ load: NavigationLoad = .action) -> Int {
        navigationRevision += 1
        navigationLoad = load
        if load == .send { nextFilter = "" }
        // Remember the row at the keystroke, before a late result can outrank it.
        if loadingPage && chosenID == nil && learnedTarget == nil { chosenID = selectedID }
        actionStatus = nil
        return navigationRevision
    }

    @discardableResult
    private func finishNavigationLoad(_ revision: Int) -> Bool {
        guard revision == navigationRevision else { return false }
        navigationTask = nil
        navigationLoad = nil
        nextFilter = nil
        return true
    }

    private func cancelNavigationLoad() {
        navigationRevision += 1
        navigationTask?.cancel()
        nextFilter = nil
        navigationTask = nil
        navigationLoad = nil
    }

    private func refreshAppleSources() async {
        // Always respond to access changes. Store notifications cover edits
        // between foreground refreshes without a scan on every hotkey press.
        let due = appleRefreshedAt.map { ContinuousClock.now - $0 >= .seconds(60) } ?? true
        let readEvents = due || calendarAccess != calendar.status
        let readPeople = due || contactsAllowed != contacts.canRead || contacts.refreshOnActivation
        let readTodos = due || remindersAllowed != (reminders.status == .fullAccess)
        guard readEvents || readPeople || readTodos else { return }
        if due { appleRefreshedAt = .now }
        async let events: Void = readEvents ? reloadCalendar(reindex: false) : ()
        async let people: Void = readPeople ? reloadContacts(reindex: false) : ()
        async let todos: Void = readTodos ? reloadReminders(reindex: false) : ()
        await events
        await people
        await todos
        await rebuild()
    }

    private func restoreDrive() async {
        guard auth.hasSavedSignIn, !driveBusy else { return }
        driveBusy = true
        defer { driveBusy = false }
        do {
            if let signedIn = try await auth.restore() {
                await applyAccount(signedIn)
                await syncDrive()
            } else {
                await clearDrive()
            }
        } catch is CancellationError {
            return
        } catch {
            if let savedAccount = auth.account { await applyAccount(savedAccount) }
            driveNotice = .message(error.localizedDescription)
        }
    }

    private func applyAccount(_ signedIn: GoogleAuth.Account) async {
        let previousAccount = account
        if previousAccount?.id == signedIn.id, driveCache?.owner == signedIn.id {
            account = signedIn
            return
        }
        if driveCache?.owner != signedIn.id {
            // Keep a verified same-account snapshot on reconnect, including a
            // snapshot originally saved by the Google Sign-In SDK.
            let storage = storage
            let cached = driveCache
            let canPersist = auth.warning == nil
            driveCache = await Task.detached(priority: .userInitiated) {
                let saved = try? storage.read(DriveCache.self, name: "drive-index.json")
                let restored = cached?.restored(for: signedIn.id, verifiedPermissionID: signedIn.permissionID)
                    ?? saved?.restored(for: signedIn.id, verifiedPermissionID: signedIn.permissionID)
                if let restored, canPersist {
                    if saved?.owner != restored.owner {
                        try? storage.write(restored, name: "drive-index.json")
                    }
                } else if saved != nil {
                    try? storage.remove("drive-index.json")
                }
                return restored
            }.value
            if previousAccount != nil && (!isGlobalSearch || navigationLoading) { reset() }
            refreshedAt = nil
        }
        if let previousAccount, previousAccount.id != signedIn.id { forgetAutomaticSearch(.drive) }
        account = signedIn
        if previousAccount?.id != signedIn.id { refreshDriveSearch(accountChanged: true) }
        updateDriveSummary()
        await rebuild()
    }

    private func showFirstPage(_ snapshot: DriveSnapshot, owner: String) async {
        guard account?.id == owner, driveCache == nil || driveCache?.snapshot.isProvisional == true else { return }
        driveCache = DriveCache(owner: owner, snapshot: snapshot)
        updateDriveSummary()
        refreshDriveSearch()
        await rebuild()
    }

    private func syncDrive(forceFullScan: Bool = false) async {
        guard let account else { return }
        do {
            driveNotice = nil
            let previous = driveCache?.snapshot
            let reportFirstPage: @Sendable (DriveSnapshot) async -> Void = { [weak self] page in
                await self?.showFirstPage(page, owner: account.id)
            }
            let snapshot = try await auth.withAccessToken(for: account.id) { [drive] token in
                try await drive.sync(previous: previous, accessToken: token,
                                     expectedPermissionID: account.permissionID,
                                     forceFullScan: forceFullScan, firstPage: reportFirstPage)
            }
            guard self.account?.id == account.id else { return }
            refreshedAt = .now
            let cache = DriveCache(owner: account.id, snapshot: snapshot)
            let changed = !snapshot.hasSameIndex(as: driveCache?.snapshot)
            driveCache = cache
            updateDriveSummary()
            if changed {
                refreshDriveSearch()
                await rebuild()
            }
            guard auth.warning == nil else {
                try? storage.remove("drive-index.json")
                return
            }
            let storage = storage
            do {
                try await Task.detached(priority: .utility) {
                    try storage.write(cache, name: "drive-index.json")
                }.value
            } catch {
                driveNotice = .message("The index is available now, but could not be saved for offline use.")
            }
        } catch is CancellationError {
            return
        } catch {
            if Self.offline(error) { driveNotice = .offline }
            else if error is URLError { driveNotice = .indexUnavailable }
            else { driveNotice = .message(error.localizedDescription) }
        }
    }

    private static func offline(_ error: Error) -> Bool {
        if (error as? GoogleOAuth.Failure) == .connection { return true }
        guard let code = (error as? URLError)?.code else { return false }
        return code == .notConnectedToInternet || code == .networkConnectionLost
    }

    private func updateDriveSummary() {
        driveCount = driveCache?.snapshot.count ?? 0
        driveUpdatedAt = driveCache?.snapshot.updatedAt
        driveCoveragePartial = driveCache?.snapshot.coverageIsPartial ?? false
    }

    private func updateSearch(restoring selection: String? = nil) {
        // A delayed folder or Send To page must not replace newer typing.
        // An explicit copy, open or share is a separate operation.
        if loadingPage { cancelNavigationLoad() }
        chosenID = selection
        if actionStatus != nil { actionStatus = nil }
        refreshLibraryMatches()
        cancelFastmailSearch()
        scheduleDriveSearch()
        scheduleFastmailSearch()
    }

    private func scheduleFastmailSearch() {
        guard fastmail.username != nil, !localLaunchQuery || source == .mail || searchesFullText else { return }
        searchFastmail(learnedID: usage.learnedID(for: query, source: source, fullText: searchesFullText),
                       allowInAll: lookupPlan.fastmail)
    }

    func retireFastmailActions() {
        if let origin = page.send?.origin, origin.id.hasPrefix("fastmail:"), !canResolveFastmail(origin.id) {
            planDraft = nil
            _ = cancelSend()
        } else if navigationLoad == .send, let id = selectedID, id.hasPrefix("fastmail:"), !canResolveFastmail(id) {
            cancelNavigationLoad()
        }
    }

    func rebuildFastmailIndex() async {
        rankFastmailResults()
        await rebuild()
    }

    func rankFastmailResults() {
        if isGlobalSearch { rank(retaining: selectedID) }
    }

    func updateFastmailResults(rebuildIndex: Bool) async {
        scheduleFastmailSearch()
        // Immediately hide removed headers while other indexes are rebuilding.
        rankFastmailResults()
        if rebuildIndex { await rebuild() }
    }

    private func refreshDriveSearch(accountChanged: Bool = false) {
        // Keep title hits while the initial sync delivers more pages.
        guard isGlobalSearch, searchesFullText || accountChanged, source == .drive || source == nil else { return }
        scheduleDriveSearch(retaining: selectedID)
    }

    private func scheduleDriveSearch(retaining selection: String? = nil) {
        driveLookup?.cancel()
        driveLookup = nil
        driveLookupIssue = nil
        lookupMatches.removeAll()
        rank(retaining: selection)
        guard isGlobalSearch, !localLaunchQuery || source == .drive || searchesFullText,
              lookupPlan.drive, let account, !driveOffline else { return }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2, text.utf8.count <= 512 else { return }
        let fullText = searchesFullText
        let delay = Duration.milliseconds(fullText ? 300 : (source == nil ? 500 : 400))
        let snapshot = driveCache?.snapshot
        driveLookup = Task { [weak self, auth, drive] in
            defer {
                if !Task.isCancelled { self?.driveLookup = nil }
            }
            do {
                try await Task.sleep(for: delay)
                let match = try await auth.withAccessToken(for: account.id) { token in
                    try await drive.search(text, fullText: fullText, snapshot: snapshot,
                                           expectedPermissionID: account.permissionID, accessToken: token)
                }
                guard !Task.isCancelled, let self, self.account?.id == account.id else { return }
                if match.coverageIsPartial { driveLookupIssue = "Partial results in Google Drive." }
                if !match.items.isEmpty {
                    lookupMatches = match.items
                    rank(retaining: selectedID)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, let self else { return }
                if Self.offline(error) { driveNotice = .offline }
                else { driveLookupIssue = "Google Drive search is unavailable. Try again." }
            }
        }
    }

    private func rebuild() async {
        buildRevision += 1
        let revision = buildRevision
        // A burst of provider callbacks needs one new snapshot. Let them
        // settle before allocating arrays, and never run two large merges
        // side by side. The latest callback includes all completed sources.
        if let mergingIndexes { _ = await mergingIndexes.value }
        else { await Task.yield() }
        guard revision == buildRevision else { return }
        let currentDrive = driveIndex
        let personal = [calendarItems, contactItems, reminderItems]
        let prepared = await currentDrive?.value
        var reusable: [SearchIndex] = []
        if let prepared { reusable.append(prepared.0) }
        if let mailIndex = fastmailStore.index { reusable.append(mailIndex) }
        guard revision == buildRevision else { return }
        let merge = Task.detached(priority: .userInitiated) { [reusable] in
            SearchIndex(items: Array(personal.joined()), reusing: reusable)
        }
        mergingIndexes = merge
        let rebuilt = await merge.value
        guard revision == buildRevision else { return }
        mergingIndexes = nil
        ranking.index = rebuilt
        driveBrowser = prepared?.1
        if isGlobalSearch {
            // A deliberate choice already follows its ID across a full
            // rebuild, even if that item moved beyond the normal result limit.
            rank(retaining: hasQuery && chosenID == nil ? selectedID : nil)
        } else {
            await refreshBrowsePage()
        }
    }

    private func visibleRows(_ matches: [SearchItem]) -> [SearchItem] {
        var rows = matches
        if source == nil || source == .drive {
            // Rebuilding is asynchronous. Hide the old account immediately,
            // while admitting authenticated results before the first page.
            let prefix = driveCache.map { "drive:\($0.snapshot.accountID):" }
            rows.removeAll { item in
                guard item.source == .drive else { return false }
                guard account != nil else { return true }
                return prefix.map { !item.id.hasPrefix($0) } ?? !lookupMatches.contains(item)
            }
            rows = rows.uniqueWebDestinations(retaining: chosenID)
        }
        if source == nil || source == .contacts || source == .calendar || source == .reminders {
            rows.removeAll { row in
                switch row.source {
                case .contacts: !contacts.contains(row.id)
                case .calendar: calendarAccess != .fullAccess
                case .reminders: !remindersAllowed
                default: false
                }
            }
        }
        if source == nil || source == .mail {
            rows.removeAll { $0.source == .mail && (!canOpenMail($0) || !fastmailStore.contains($0.id)) }
            rows = rows.uniqueMessages(retaining: chosenID)
        }
        return rows
    }

    #if DEBUG && (os(macOS) || targetEnvironment(simulator))
    // Activated only by the built-in, disposable-runner checks. Measure
    // input binding → SwiftUI result-list update, never log user data.
    private var measuring: (query: String, start: TimeInterval)?
    private var elapsed: Double?
    func listUpdated(for text: String) {
        guard let probe = measuring, probe.query == text, !results.isEmpty else { return }
        elapsed = (ProcessInfo.processInfo.systemUptime - probe.start) * 1000
        measuring = nil
    }

    func measureEdits(_ edits: [String]) async throws -> String {
        var values = [Double]()
        defer { measuring = nil }
        for edit in edits {
            elapsed = nil
            measuring = (edit, ProcessInfo.processInfo.systemUptime)
            editorText = edit
            for _ in 0..<200 where elapsed == nil { try await Task.sleep(for: .milliseconds(5)) }
            guard let value = elapsed else { throw CocoaError(.fileReadUnknown) }
            values.append(value)
        }
        let ordered = values.sorted()
        return String(format: "input to list median %.1f ms, max %.1f ms", ordered[ordered.count / 2], ordered.last ?? 0)
    }
    #endif

    private var proposedStart: Date?

    private func rank(retaining previous: String? = nil) {
        proposedStart = nil
        let target = isGlobalSearch ? usage.learnedID(for: query, source: source, fullText: searchesFullText) : nil
        switch page {
        case .search:
            if showingHome {
                let home = ranking.home(visible: visibleRows)
                if home != results { results = home }
                break
            }
            let library = libraryMatches()
            if !hasQuery, source?.isLibrary == true {
                if results != library { results = library }
                break
            }
            let live = fastmailStore.matches + lookupMatches
            let titleMatches = (searchesFullText ? [] : live) + library
            let contents = searchesFullText ? live : []
            let rows = ranking.search(query, source: source, fullText: searchesFullText,
                                      contentMatches: contents, indexedTitleMatches: titleMatches,
                                      retaining: chosenID, visible: visibleRows)
            let displayed = fastmailStore.expanded
                ? fastmailStore.expandedResults(after: rows, retaining: chosenID) : rows
            let ordered = LauncherRanking.stabilize(displayed, keeping: previous, old: results, learned: target)
            if ordered != results { results = ordered }
        case .folders(_, let contents, let browserIndex, _):
            results = hasQuery ? browserIndex.search(query, usage: usage, limit: browserIndex.count) : contents
        case .send(let send, let commands, let sendIndex):
            var rows = hasQuery ? sendIndex.search(query, usage: usage, limit: 64, includeAliases: true) : commands
            if hasQuery, send.step == nil, let date = PlanTime.parse(query) {
                let plans = commands.filter { row in
                    if case .plan = send.actions[row.id] { return true }
                    return false
                }.map { row in
                    SearchItem(id: row.id, title: row.title, detail: date.formatted(date: .abbreviated, time: .shortened),
                               url: nil, source: row.source, icon: row.icon)
                }
                proposedStart = date
                let ids = Set(plans.map(\.id))
                rows = plans + rows.filter { !ids.contains($0.id) }
            }
            results = rows
        }
        if learnedTarget != target { learnedTarget = target }
        // A provider may still be resolving the chosen or learned item.
        // Never arm Return on a different result while that ID is missing.
        let selection: String?
        if let required = chosenID ?? target {
            selection = results.first { $0.id == required }?.id
        } else {
            selection = results.first { $0.id == previous }?.id ?? results.first?.id
        }
        if selectedID != selection { selectedID = selection }
    }

    private func persistLearning() {
        do {
            try storage.write(usage, name: "learning.json")
            learningReadable = true
            ClipSync.shared.changed()
        } catch {
            actionError = "Keyline could not save your search preferences."
        }
    }
}

private enum LauncherPage: Sendable {
    case search
    case folders(SearchItem?, [SearchItem], SearchIndex, revision: Int)
    case send(PendingSend, [SearchItem], SearchIndex)

    var send: PendingSend? {
        switch self {
        case .search, .folders: nil
        case .send(let send, _, _): send
        }
    }
}

private struct LauncherPosition {
    let page: LauncherPage
    let query: String
    let selectedID: String?
}

private struct PendingSend: Sendable {
    let input: ActionInput
    let choices: [SendChoice]
    let step: String?
    let actions: [String: SendChoice.Action]
    let liveDriveOwner: String?
    var suggestedIDs = Set<String>()
    var origin: SearchItem { input.item }
    var includesContacts: Bool {
        origin.source == .contacts || choices.contains { choice in
            switch choice.action {
            case .address, .person: true
            default: false
            }
        }
    }

    init(input: ActionInput, choices: [SendChoice], step: String? = nil, liveDriveOwner: String?) {
        self.input = input
        self.liveDriveOwner = liveDriveOwner
        self.choices = choices
        self.step = step
        actions = Dictionary(choices.map { ($0.row.id, $0.action) }, uniquingKeysWith: { first, _ in first })
    }
}

enum DestinationFailure: LocalizedError {
    case unavailable, mail
    var errorDescription: String? {
        switch self {
        case .unavailable: "This item or destination has changed. Go back and choose it again."
        case .mail: "Couldn’t open a draft. Check your Mail setup or use Share."
        }
    }
}

private struct LauncherStorage: Sendable {
    func read<Value: Decodable>(_ type: Value.Type, name: String) throws -> Value {
        try JSONDecoder().decode(type, from: Data(contentsOf: try file(name)))
    }

    func write<Value: Encodable>(_ value: Value, name: String) throws {
        let url = try file(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }

    func remove(_ name: String) throws {
        try FileManager.default.removeItem(at: file(name))
    }

    private func file(_ name: String) throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: true)
            .appendingPathComponent("Keyline", isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
    }
}
