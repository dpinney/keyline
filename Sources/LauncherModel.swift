import Foundation
import EventKit
import SwiftUI

@MainActor
final class LauncherModel: ObservableObject {
    #if DEBUG && targetEnvironment(simulator) && os(iOS)
    @Published var smokeStatus = "pending"
    @Published var smokeTiming = ""
    #endif
    @Published private var searchText = ""
    @Published private var filter: SearchSource?
    // A URL or handoff is not a request to forward its contents. Navigation
    // and account refreshes must keep the original query local.
    private var localLaunchQuery = false
    // A user can type immediately after Tab, even if resolving a provider
    // bookmark or building a destination index takes longer than one frame.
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
    @Published private(set) var platformExtras = UserDefaults.standard.bool(forKey: "platformExtras")
    @Published private(set) var suggestsDestinations = !UserDefaults.standard.bool(forKey: "disableTabSuggestions")
    @Published private var destinationHistory = DestinationHistory.load()
    private var suggestionRevision = 0
    @Published private(set) var changingSources = false
    @Published private(set) var searchesFullText = false
    @Published private(set) var lookupInProgress = false
    var fullTextSearching: Bool { searchesFullText && lookupInProgress }
    @Published private(set) var lookupStatus: String?
    @Published private var onlinePermissions = OnlineSearchPermissions()

    private func accountKey(for provider: OnlineAccount) -> String? {
        switch provider {
        case .drive: account?.id
        case .iCloudMail: mailPrefix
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
            scheduleLookup(keepingSelection: true)
        }
    }

    func forgetAutomaticSearch(_ provider: OnlineAccount) {
        onlinePermissions.set(provider, owner: nil)
    }

    var showingHome: Bool { isGlobalSearch && source == nil && !hasQuery && !showExamples }

    var needsSourceSetup: Bool {
        !initialLoad && enabledSharedSources.isEmpty && !platformExtras && !pairing.connected &&
            searchableBookmarks == 0 && searchableHistory == 0 && shortcutCount == 0 && appShortcuts.isEmpty
    }

    // Offer the explicit filters for accounts which haven't received this
    // query. A link can seed the field, but only the user can send its text.
    var manualOnlineSources: Set<SearchSource> {
        guard isGlobalSearch, source == nil || source == .files, !searchesFullText,
              query.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 else { return [] }
        var manual = Set<SearchSource>()
        if account != nil, !driveOffline,
           source == .files || localLaunchQuery || !automaticallySearches(.drive),
           driveCoveragePartial || driveBusy || !results.contains(where: { $0.source == .drive }) {
            manual.insert(.drive)
        }
        if source == nil,
           (mailUsername != nil && (localLaunchQuery || !automaticallySearches(.iCloudMail))) ||
           (fastmail.username != nil && (localLaunchQuery || !automaticallySearches(.fastmail))) {
            manual.insert(.mail)
        }
        return manual
    }

    private var lookupPlan: OnlineLookup {
        let allowed = !localLaunchQuery && source == nil && !searchesFullText
            ? Set(OnlineAccount.allCases.filter { automaticallySearches($0) }) : []
        return OnlineLookup(source: source, fullText: searchesFullText, query: query,
                            incompleteDrive: driveCache == nil || driveCoveragePartial || driveBusy ||
                                driveCache?.snapshot.isProvisional == true || driveNotice != nil,
                            results: results, automatic: allowed)
    }
    #if os(macOS)
    @Published private(set) var spotlightScope = SpotlightScope(defaults: .standard)
    @Published private(set) var spotlightSearching = false
    @Published private(set) var spotlightStatus: String?
    #endif
    @Published private(set) var results: [SearchItem] = []
    @Published private(set) var selectedID: String?
    @Published private(set) var learnedTarget: String?
    @Published private(set) var refreshingPins = false
    var refreshingFiles: Bool { folderBusy || refreshingPins }
    @Published private(set) var driveCount = 0
    @Published private(set) var driveUpdatedAt: Date?
    @Published private(set) var driveCoveragePartial = false
    @Published private(set) var account: GoogleAuth.Account?
    @Published private(set) var driveBusy = false
    private enum DriveNotice: Equatable {
        case offline
        case message(String)
    }
    @Published private var driveNotice: DriveNotice?
    var driveOffline: Bool { driveNotice == .offline }
    var showingOnlineDriveResults: Bool {
        isGlobalSearch && (source == .drive || source == nil) && !lookupMatches.isEmpty &&
            results.contains { $0.source == .drive && ranking.index.item(withID: $0.id)?.title != $0.title }
    }
    var driveMessage: String? {
        switch driveNotice {
        case .offline:
            return driveCount > 0 ? "Drive is offline. You can still search saved titles."
                : "Drive is offline. Connect to the internet to load file titles."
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
    @Published private(set) var appsCount = 0
    @Published private(set) var shortcutCatalog = ShortcutCatalog()
    @Published private(set) var shortcutCount = 0
    private var shortcutItems: [SearchItem] = []
    private var shortcutInputs: [String: ShortcutInput] = [:]
    private var textDestinations: [SearchItem] = []

    func shortcutInput(for name: String) -> ShortcutInput {
        shortcutInputs[name] ?? .off
    }

    func setShortcutInput(_ rule: ShortcutInput, for name: String) {
        do {
            var next = shortcutCatalog
            try next.setInput(rule, for: name)
            try next.save()
            shortcutCatalog = next
            rebuildShortcutItems()
            indexChangedForPairing()
        } catch { actionError = error.localizedDescription }
    }

    #if os(macOS)
    @Published private(set) var shortcutBusy = false
    @Published private(set) var shortcutMessage: String?
    private var shortcutCheckedAt: Date?
    private var shortcutRevision = 0
    #endif
    @Published var fastmail = FastmailModel.Status()
    let fastmailStore = FastmailModel()
    @Published private(set) var mailUsername: String? {
        didSet { mailPrefix = mailUsername.map { "mail:\(MailSource.accountID(for: $0)):" } }
    }
    private var mailPrefix: String?
    @Published private(set) var mailCount = 0
    @Published private(set) var mailBusy = false
    @Published private(set) var mailMessage: String?
    @Published private(set) var bookmarkCount = 0
    @Published private(set) var bookmarkBusy = false
    @Published private(set) var safariCount = 0
    @Published private(set) var safariBusy = false
    #if os(macOS)
    @Published private var liveBookmarksEnabled = UserDefaults.standard.bool(forKey: "liveSafariBookmarks")
    var liveSafariBookmarks: Bool { platformExtras && liveBookmarksEnabled }
    @Published private(set) var bookmarkIssue: SafariBookmarkSource.Failure?
    private var bookmarkStamp: SafariBookmarkSource.Stamp?
    @Published private var liveHistoryEnabled = UserDefaults.standard.bool(forKey: "liveSafariHistory")
    var liveSafariHistory: Bool { platformExtras && liveHistoryEnabled }
    @Published private(set) var safariLiveMessage: String?
    @Published private(set) var safariNeedsPermission = false
    #endif
    @Published private(set) var appShortcuts: [ApplicationShortcut] = []
    @Published private(set) var folderRoots: [SearchItem] = []
    @Published private(set) var pinnedFiles: [SearchItem] = []
    @Published private(set) var folderBusy = false
    @Published private(set) var folderCount = 0
    #if os(macOS)
    @Published private(set) var localDriveCount: Int?
    #endif
    @Published private(set) var showingCachedFiles = false
    private enum Startup { case idle, loadingSettings, loadingSources, running }
    @Published private var startup = Startup.idle
    var ready: Bool { startup == .loadingSources || startup == .running }
    var initialLoad: Bool { startup != .running }
    @Published private(set) var launchRequest = 0
    var hasFileGrants: Bool { !folderRoots.isEmpty || !pinnedFiles.isEmpty }
    @Published private(set) var folderWarning: String?
    @Published private(set) var showExamples = UserDefaults.standard.bool(forKey: "showExamples")
    @Published private(set) var focusRequest = 0
    @Published var actionError: String?
    @Published private(set) var markedFiles: [SearchItem] = []
    func markFile(_ item: SearchItem) {
        guard item.source == .files, !item.isFolder else { return }
        if let i = markedFiles.firstIndex(where: { $0.id == item.id }) { markedFiles.remove(at: i) }
        else if markedFiles.count < 12 { markedFiles.append(item) }
        else { actionError = "Choose up to 12 files at a time." }
    }
    func clearMarks() { markedFiles.removeAll() }

    struct MoveRequest: Identifiable {
        let id = UUID()
        let item: SearchItem
        let folder: SearchItem
    }
    @Published var moveRequest: MoveRequest?

    func confirmMove(_ request: MoveRequest) {
        guard !navigationLoading, case .folders(let folder, _, _, let send, true) = page,
              folder?.id == request.folder.id, send?.origin.id == request.item.id else { return }
        let revision = beginNavigationLoad()
        navigationTask = Task {
            do {
                let moved = try await folders.moveFile(request.item.id, into: request.folder.id)
                if finishNavigationLoad(revision) {
                    _ = cancelSend()
                    actionStatus = "Moved " + moved.lastPathComponent
                }
                await reloadFolders()
            } catch {
                if finishNavigationLoad(revision) { actionError = error.localizedDescription }
            }
        }
    }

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
    private let folders = AppleFolderSource()
    private let pins = PinnedFiles()
    private var fileLocations = FileSearchLocations()
    private var folderRevision = 0
    private var folderScan: Task<[SearchItem], Error>?
    private let folderCache = FolderTitleCache()
    private var folderIndex: Task<SearchIndex, Never>?
    private let mail = MailSource()
    private let safari = SafariHistorySource()
    private let bookmarks = SafariBookmarkSource()
    private var bookmarkIndex: SearchIndex?
    private var localBookmarks: [SearchItem] = []
    private var deviceExchange: DeviceExchange?
    private var deviceFolder: SyncFolder?
    private var deviceIndex: ReceivedIndex?
    private var deviceRevision = 0
    private var shortcutAliases: [String: String] = [:]
    private var pendingLearning: SearchUsage?
    @Published private var handoff: DeviceHandoff?
    private var handoffTask: Task<Void, Never>?
    @Published private(set) var incomingItem: SearchItem?
    private var devicePending = DeviceRefreshQueue()
    private var deviceDebounce: Task<Void, Never>?
    private var lastDeviceCheck: ContinuousClock.Instant?
    @Published private(set) var pairing = DeviceSyncStatus()
    @Published private(set) var deviceOptions = DeviceSyncOptions.saved
    var searchableBookmarks: Int { bookmarkCount + pairing.bookmarks }
    var searchableHistory: Int { safariCount + pairing.history }
    private let localText = LocalTextSearch()
    private var driveCache: DriveCache? {
        didSet {
            guard driveCache?.snapshot.hasSameIndex(as: oldValue?.snapshot) != true else { return }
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
    private var appItems: [SearchItem] = []
    private var mailItems: [SearchItem] = []
    private var safariItems: [SearchItem] = []
    private var safariIndex: Task<SearchIndex, Never>?
    #if os(macOS)
    @Published private var appleMailEnabled = UserDefaults.standard.bool(forKey: "useAppleMail")
    var useAppleMail: Bool { platformExtras && appleMailEnabled }
    @Published private(set) var appleMailCount = 0
    @Published private(set) var appleMailOlder = false
    @Published private(set) var appleMailBusy = false
    @Published private(set) var appleMailSearching = false
    @Published private(set) var appleMailIssue: AppleMailSource.Failure?
    @Published private(set) var appleMailSearchMessage: String?
    private let appleMail = AppleMailSource()
    private var appleMailLoading: Task<MailIndex?, Error>?
    private var appleMailRevision = 0
    private var appleMailIndex: SearchIndex?
    private var appleMailStamp: AppleMailSource.Stamp?
    private var appleMailChecked: ContinuousClock.Instant?
    private var appleMailSearch: Task<Void, Never>?
    private var appleMailMatches: [SearchItem] = []
    private let safariLive = SafariLiveHistorySource()
    private var safariLastChecked: ContinuousClock.Instant?
    private let spotlight = SpotlightFileSearch()
    private var spotlightTask: Task<Void, Never>?
    private var learnedFileTask: Task<Void, Never>?
    private var learnedFiles: [SearchItem] = []
    private var spotlightItems: [SearchItem] = []
    #endif
    private var mailRefreshedAt: Date?
    private var appRefreshRevision = 0
    private var folderItems: [SearchItem] = [] {
        didSet {
            let items = folderItems
            folderCount = items.count
            folderIndex?.cancel()
            folderIndex = items.isEmpty ? nil : Task.detached(priority: .userInitiated) {
                SearchIndex(items: items)
            }
        }
    }
    private var ranking = LauncherRanking()
    private var lookupMatches: [SearchItem] = []
    private var lookupTask: Task<Void, Never>?
    // Keep the user's choice independent of the currently available rows.
    // A provider refresh can temporarily leave it outside the index.
    private var chosenID: String?
    private var corrections = SearchUsage.Corrections()
    private var usage: SearchUsage { ranking.usage }
    private var buildRevision = 0
    private var mergingIndexes: Task<SearchIndex, Never>?
    private var refreshedAt: Date?
    private var folderRefreshedAt: Date?
    private var cloudObserver: NSObjectProtocol?
    @Published private(set) var syncLearning = false

    @Published private(set) var googleClientID: String?
    @Published private(set) var signingIn = false
    var googleConfigured: Bool { googleClientID != nil }
    var usingImportedClient: Bool { auth.imported != nil }
    var googleWarning: String? { auth.warning }

    init() {
        #if DEBUG && os(iOS) && targetEnvironment(simulator)
        (auth, drive) = SimulatorDrive.clients() ?? (GoogleAuth(), DriveSync())
        #else
        auth = GoogleAuth()
        drive = DriveSync()
        #endif
        googleClientID = auth.client?.id
    }

    func configureDrive(_ data: Data?) throws {
        guard !driveBusy, account == nil else { throw ConfigurationError.connected }
        let value = try data.map { try GoogleClient.parse($0, bundleID: Bundle.main.bundleIdentifier ?? "") }
        try auth.configure(value)
        googleClientID = auth.client?.id
        driveNotice = nil
    }

    private enum ConfigurationError: LocalizedError {
        case connected
        var errorDescription: String? { "Finish connecting or disconnect Drive before changing the client ID." }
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
        #if os(macOS)
        if spotlightSearching && (target.hasPrefix("file:") || target.hasPrefix("spotlight:")) { return true }
        if target.hasPrefix("shortcut:") { return shortcutBusy }
        if target.hasPrefix("mail:local:") { return appleMailBusy || appleMailSearching }
        #endif
        if target.hasPrefix("drive:") { return driveBusy }
        if target.hasPrefix("calendar:") { return calendarBusy }
        if target.hasPrefix("file:") { return folderBusy }
        if target.hasPrefix("pin:") { return refreshingPins }
        if target.hasPrefix("fastmail:") { return fastmail.busy || fastmail.searching }
        if target.hasPrefix("mail:") { return mailBusy }
        if target.hasPrefix("bookmark:") { return bookmarkBusy || pairing.busy }
        if (target.hasPrefix("safari:") || target.hasPrefix("shortcut:")) && pairing.busy { return true }
        if target.hasPrefix("safari:") { return safariBusy }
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
        guard case .folders(let folder, _, _, _, _) = page else { return "Folders" }
        return folder?.title ?? "Folders"
    }

    var browseAtRoot: Bool {
        if case .folders(nil, _, _, _, _) = page { return true }
        return false
    }

    var sendTitle: String? {
        guard let send = page.send else { return nil }
        return send.batch.isEmpty ? send.origin.title : "\(send.batch.count) files"
    }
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
        if isChoosingCopyFolder { return browseTitle }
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
        case .group: return true
        case .person(let person): return person.addresses.count > 1
        case .shortcut: return send.input.link != nil
        case .plan: return true
        default: return false
        }
    }

    var isChoosingCopyFolder: Bool {
        if case .folders(_, _, _, let send, _) = page { return send != nil }
        return false
    }

    var searchPlaceholder: String {
        if preparingDestinations { return "Action or destination" }
        if isChoosingCopyFolder { return "Destination folder" }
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
        // Even a large Shortcuts library should leave the first keystroke
        // free of file reads and JSON decoding.
        let saved = await Task.detached(priority: .userInitiated) { [storage] in
            let usage = (try? storage.read(SearchUsage.self, name: "learning.json")) ?? SearchUsage()
            return (usage: usage, shortcuts: ShortcutCatalog.load(), apps: ApplicationSource.loadShortcuts())
        }.value
        ranking.usage = saved.usage
        // An App Intent can import names while the initial read is in flight.
        if shortcutCatalog == ShortcutCatalog() { shortcutCatalog = saved.shortcuts }
        appShortcuts = saved.apps
        startup = .loadingSources
        if hasQuery { rank() }
        #if os(macOS)
        Task { await refreshShortcuts() }
        Task { await refreshAppleMail() }
        if hasQuery { scheduleSpotlight() }
        #endif
        rebuildShortcutItems()
        if UserDefaults.standard.bool(forKey: "syncLearning") { setSyncLearning(true) }
        // Provider bookmarks can stall. Start restoring cached sources while
        // the Files provider is resolving its grants.
        async let restore: Void = restoreDrive()
        async let restoreMail: Void = refreshMail()
        async let restoreFastmail: Void = refreshFastmail()
        // Keep provider access off the first keystroke. On Mac publish only
        // after the two Safari sources have finished their initial read.
        async let restoreBrowsing: Void = restoreBrowsingSources()
        // Slow file providers must not hold up Contacts, Calendar or Drive.
        async let personal: Void = refreshAppleSources(restoreCache: true)
        if await updatePins() { await rebuild() }
        await personal
        startup = .running
        await restore
        await restoreMail
        await restoreFastmail
        await restoreBrowsing
    }

    private func restoreBrowsingSources() async {
        async let bookmarksReady: Void = startSafariBookmarks()
        async let historyReady: Void = startSafariHistory()
        #if os(iOS)
        await restorePairing()
        #endif
        await bookmarksReady
        await historyReady
        #if os(macOS)
        await restorePairing()
        #endif
    }

    func foregrounded() async {
        guard ready else { return }
        Task { await refreshPairing() }
        guard !initialLoad else {
            await refreshAppleSources(scanFolders: false)
            return
        }
        async let updateDrive: Void = refreshDrive()
        async let updateMail: Void = refreshMail()
        async let updateFastmail: Void = refreshFastmail()
        #if os(macOS)
        Task { await refreshShortcuts() }
        Task { await refreshAppleMail() }
        Task { await refreshSafariBookmarks() }
        // Refocusing the launcher must never restart a long provider scan.
        let interval: TimeInterval = 300
        #else
        await reloadShortcutNames()
        let interval: TimeInterval = 60
        #endif
        let due = !folderBusy && (folderRefreshedAt.map { Date().timeIntervalSince($0) > interval } ?? true)
        await refreshAppleSources(scanFolders: due)
        await updateDrive
        await updateMail
        await updateFastmail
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
        clearMarks()
        // Full Text applies only to the active search. A new launch or a
        // successful open must never opt the next query into content search.
        if searchesFullText {
            searchesFullText = false
            Task { await localText.clear() }
        }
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
        if !searchesFullText { Task { await localText.clear() } }
        refocus()
    }

    func setExamples(_ enabled: Bool) async {
        UserDefaults.standard.set(enabled, forKey: "showExamples")
        showExamples = enabled
        if !enabled && source == .sample { source = nil }
        await rebuild()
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
        guard isGlobalSearch, results.contains(where: { $0.id == item.id }) else { return }
        // A star can change even when the only result stays in place.
        objectWillChange.send()
        ranking.usage.setFavorite(!isFavorite(item), for: item)
        persistLearning()
        rank(retaining: selectedID)
    }

    func prefer(_ item: SearchItem, abbreviation: String? = nil) {
        guard isGlobalSearch, results.contains(where: { $0.id == item.id }) else { return }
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
        objectWillChange.send()
        corrections.observe(item, query: query, source: source, fullText: fullText, usage: &ranking.usage)
        ranking.usage.recordOpen(item, query: query, source: source, fullText: fullText)
        persistLearning()
        if self.query == query && self.source == source && searchesFullText == fullText {
            rank(retaining: selectedID)
        }
    }

    func exportLearning() throws -> Data {
        try JSONEncoder().encode(usage)
    }

    func importLearning(_ data: Data) throws {
        guard data.count <= 8 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        let imported = try JSONDecoder().decode(SearchUsage.self, from: data)
        objectWillChange.send()
        ranking.usage.merge(imported)
        persistLearning()
        rank()
    }

    func setSyncLearning(_ enabled: Bool) {
        syncLearning = enabled
        UserDefaults.standard.set(enabled, forKey: "syncLearning")
        if let cloudObserver { NotificationCenter.default.removeObserver(cloudObserver) }
        cloudObserver = nil
        guard enabled else { return }
        let cloud = NSUbiquitousKeyValueStore.default
        cloudObserver = NotificationCenter.default.addObserver(
            forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
            object: cloud,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.mergeCloudLearning() }
        }
        cloud.synchronize()
        if cloud.data(forKey: "learning") == nil { publishLearning() }
        mergeCloudLearning()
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
        else { refreshLookup(for: .drive, accountChanged: true) }
        refreshedAt = nil
        driveNotice = nil
        updateDriveSummary()
        try? storage.remove("drive-index.json")
        await rebuild()
    }

    func refreshDrive(force: Bool = false) async {
        guard account != nil, !driveBusy else { return }
        guard force || driveOffline || refreshedAt.map({ Date().timeIntervalSince($0) >= 300 }) ?? true else { return }
        driveBusy = true
        defer { driveBusy = false }
        await syncDrive(forceFullScan: force)
    }

    #if os(macOS)
    func setAppleMail(_ enabled: Bool) async {
        guard useAppleMail != enabled else { return }
        appleMailEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "useAppleMail")
        appleMailChecked = nil
        appleMailIssue = nil
        if enabled {
            await refreshAppleMail(force: true)
        } else {
            appleMailRevision += 1
            appleMailLoading?.cancel()
            appleMailLoading = nil
            appleMailBusy = false
            await clearAppleMail()
        }
    }

    private func clearAppleMail() async {
        cancelAppleMailSearch()
        appleMailStamp = nil
        appleMailIndex = nil
        appleMailCount = 0
        appleMailOlder = false
        // Don't leave private subjects visible while another source rebuilds.
        if isGlobalSearch { rank() }
        await rebuild()
    }

    private struct MailIndex: Sendable {
        let stamp: AppleMailSource.Stamp
        let index: SearchIndex
        let older: Bool
    }

    func refreshAppleMail(force: Bool = false) async {
        guard useAppleMail, !appleMailBusy else { return }
        let now = ContinuousClock.now
        if !force, let last = appleMailChecked, now - last < .seconds(10) { return }
        appleMailChecked = now
        appleMailBusy = true
        appleMailRevision += 1
        let revision = appleMailRevision
        defer {
            if revision == appleMailRevision {
                appleMailBusy = false
                appleMailLoading = nil
            }
        }
        let previous = force ? nil : appleMailStamp
        let task = Task.detached(priority: .utility) { [appleMail] () throws -> MailIndex? in
            let stamp = try appleMail.currentStamp()
            guard stamp != previous else { return nil }
            let snapshot = try appleMail.load(stamp: stamp)
            try Task.checkCancellation()
            return MailIndex(stamp: stamp, index: SearchIndex(items: snapshot.items), older: snapshot.hasOlder)
        }
        appleMailLoading = task
        do {
            let result = try await task.value
            guard revision == appleMailRevision, useAppleMail else { return }
            appleMailIssue = nil
            guard let result else { return }
            appleMailIndex = result.index
            appleMailStamp = result.stamp
            appleMailOlder = result.older
            appleMailCount = result.index.count
            scheduleAppleMailSearch()
            await rebuild()
        } catch {
            guard revision == appleMailRevision, useAppleMail else { return }
            let issue = error as? AppleMailSource.Failure ?? .unreadable
            appleMailIssue = issue
            if issue != .busy { await clearAppleMail() }
        }
    }

    private func cancelAppleMailSearch() {
        appleMailSearch?.cancel()
        appleMailSearch = nil
        appleMailMatches = []
        if appleMailSearching { appleMailSearching = false }
        if appleMailSearchMessage != nil { appleMailSearchMessage = nil }
    }

    private func scheduleAppleMailSearch() {
        cancelAppleMailSearch()
        guard useAppleMail, appleMailStamp != nil, isGlobalSearch, hasQuery,
              source == nil || source == .mail else { return }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullText = searchesFullText
        let learned = usage.learnedMailRow(query: text, source: source, fullText: fullText)
        let searchArchive = (appleMailOlder || fullText) && text.count >= 2
        guard searchArchive || learned != nil else { return }
        appleMailSearching = true
        appleMailSearch = Task { [weak self, appleMail] in
            defer {
                if !Task.isCancelled {
                    self?.appleMailSearching = false
                    self?.appleMailSearch = nil
                }
            }
            do {
                if let (row, id) = learned,
                   let item = try await Self.savedMail(appleMail, row: row, id: id) {
                    try Task.checkCancellation()
                    self?.appleMailMatches = [item]
                    self?.rank(retaining: self?.selectedID)
                }
                guard searchArchive else { return }
                try await Task.sleep(for: .milliseconds(200))
                let items = try await Self.searchMail(appleMail, text: text, fullText: fullText)
                guard !Task.isCancelled, let self else { return }
                appleMailMatches.append(contentsOf: items)
                rank(retaining: selectedID)
            } catch {
                guard !Task.isCancelled, let self else { return }
                let issue = error as? AppleMailSource.Failure ?? .unreadable
                appleMailSearchMessage = issue.localizedDescription
                if issue == .permission || issue == .unavailable {
                    appleMailIssue = issue
                    await clearAppleMail()
                }
            }
        }
    }

    // The database operations inherit cancellation, but never run on the main actor.
    private nonisolated static func searchMail(_ reader: AppleMailSource, text: String, fullText: Bool) async throws -> [SearchItem] {
        try reader.matches(text, fullText: fullText)
    }

    private nonisolated static func savedMail(_ reader: AppleMailSource, row: Int64, id: String) async throws -> SearchItem? {
        try reader.savedItem(rowID: row, id: id)
    }

    func appleMailURL(for item: SearchItem) async throws -> URL {
        guard useAppleMail else { throw CancellationError() }
        let url = try await Self.resolveMail(appleMail, item: item)
        guard useAppleMail, !Task.isCancelled else { throw CancellationError() }
        return url
    }

    private nonisolated static func resolveMail(_ reader: AppleMailSource, item: SearchItem) async throws -> URL {
        try reader.link(for: item)
    }
    #endif

    func connectMail(username: String, appPassword: String) async -> Bool {
        guard !mailBusy else { return false }
        mailMessage = nil
        mailBusy = true
        defer { mailBusy = false }
        do {
            let snapshot = try await mail.connect(username: username, appPassword: appPassword)
            await applyMail(snapshot, refreshSearch: true)
            return true
        } catch is CancellationError {
            return false
        } catch {
            mailMessage = error.localizedDescription
            return false
        }
    }

    func refreshMail(force: Bool = false) async {
        guard !mailBusy, force || mailRefreshedAt.map({ Date().timeIntervalSince($0) > 300 }) ?? true else { return }
        mailBusy = true
        defer { mailBusy = false }
        do {
            let username = try await mail.connectedUsername()
            // Keychain changes can happen outside the app. Retire the old
            // headers before waiting for a replacement account's network call.
            if username != mailUsername { await applyMail(nil, username: username) }
            guard username != nil else { return }
            let snapshot = try await mail.refresh(retrySaving: force)
            await applyMail(snapshot, refreshSearch: force)
        } catch is CancellationError {
            return
        } catch {
            if error as? MailSourceError == .loginRejected {
                await applyMail(nil, username: mailUsername, refreshSearch: true)
            }
            mailRefreshedAt = Date()
            mailMessage = error.localizedDescription
        }
    }

    func disconnectMail() async {
        guard !mailBusy else { return }
        mailBusy = true
        defer { mailBusy = false }
        do {
            try await mail.disconnect()
            await applyMail(nil)
        } catch {
            mailMessage = error.localizedDescription
        }
    }

    func applyMail(_ snapshot: MailSnapshot?, username: String? = nil, refreshSearch: Bool = false) async {
        let account = snapshot?.username ?? username
        let changedAccount = mailUsername != account
        if changedAccount {
            if mailUsername != nil { forgetAutomaticSearch(.iCloudMail) }
            mailUsername = account
            if let origin = page.send?.origin, origin.source == .mail, origin.id.hasPrefix("mail:"),
               origin.mailRowID == nil, !mailAvailable(origin) {
                planDraft = nil
                _ = cancelSend()
            }
        }
        mailRefreshedAt = snapshot?.updatedAt
        mailMessage = snapshot?.statusMessage
        if changedAccount || refreshSearch { refreshLookup(for: .mail, accountChanged: true) }
        let rows = snapshot?.items ?? []
        guard rows != mailItems else { return }
        mailItems = rows
        mailCount = rows.count
        if changedAccount && isGlobalSearch { rank() }
        await rebuild()
    }

    func mailAvailable(_ item: SearchItem) -> Bool {
        #if os(macOS)
        if item.mailRowID != nil { return useAppleMail && appleMailStamp != nil }
        #endif
        if item.id.hasPrefix("fastmail:") { return fastmailStore.contains(item.id) }
        guard let mailPrefix else { return false }
        return item.id.hasPrefix(mailPrefix)
    }

    func canOpenMail(_ item: SearchItem) -> Bool {
        mailAvailable(item) || fastmailStore.canResolve(item.id)
    }

    private func startSafariBookmarks() async {
        #if os(macOS)
        if liveSafariBookmarks {
            await refreshSafariBookmarks()
            return
        }
        #endif
        await updateImportedBookmarks(restoring: true) { try $0.load() }
    }

    func importSafariBookmarks(_ url: URL) async {
        await updateImportedBookmarks { try $0.importBookmarks(url: url) }
    }

    func clearSafariBookmarks() async {
        await updateImportedBookmarks { source in
            try source.clear()
            return []
        }
    }

    private func updateImportedBookmarks(restoring: Bool = false,
        _ read: @escaping @Sendable (SafariBookmarkSource) throws -> [SearchItem]) async {
        #if os(macOS)
        guard !liveSafariBookmarks else { return }
        #endif
        guard !bookmarkBusy else { return }
        bookmarkBusy = true
        defer { bookmarkBusy = false }
        do {
            let source = bookmarks
            let items = try await Task.detached(priority: .userInitiated) { try read(source) }.value
            await applyBookmarks(items)
        } catch {
            if restoring { await applyBookmarks([]) }
            actionError = error.localizedDescription
        }
    }

    private func applyBookmarks(_ items: [SearchItem]) async {
        guard bookmarkIndex != nil || !items.isEmpty else { return }
        bookmarkIndex = items.isEmpty ? nil : await Task.detached(priority: .userInitiated) {
            SearchIndex(items: items)
        }.value
        localBookmarks = items
        bookmarkCount = items.count
        indexChangedForPairing()
        await rebuild()
    }

    #if os(macOS)
    func setLiveSafariBookmarks(_ enabled: Bool) async {
        guard !bookmarkBusy, liveSafariBookmarks != enabled else { return }
        liveBookmarksEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "liveSafariBookmarks")
        bookmarkStamp = nil
        bookmarkIssue = nil
        await startSafariBookmarks()
    }

    func refreshSafariBookmarks(force: Bool = false) async {
        guard liveSafariBookmarks, !bookmarkBusy else { return }
        bookmarkBusy = true
        defer { bookmarkBusy = false }
        let reader = bookmarks
        let previous = force ? nil : bookmarkStamp
        do {
            let snapshot = try await Task.detached { try reader.live(after: previous) }.value
            guard let snapshot else { return }
            bookmarkIssue = nil
            bookmarkStamp = snapshot.stamp
            await applyBookmarks(snapshot.items)
        } catch {
            bookmarkStamp = nil
            bookmarkIssue = error as? SafariBookmarkSource.Failure ?? .damaged
            await applyBookmarks([])
        }
    }
    #endif

    func importSafariHistory(_ url: URL) async {
        #if os(macOS)
        guard !liveSafariHistory else { return }
        #endif
        guard !safariBusy else { return }
        safariBusy = true
        defer { safariBusy = false }
        do {
            let source = safari
            let items = try await Task.detached(priority: .userInitiated) {
                try source.importHistory(url: url)
            }.value
            await applySafariItems(items)
        } catch {
            actionError = error.localizedDescription
        }
    }

    func clearSafariHistory() async {
        #if os(macOS)
        guard !liveSafariHistory else { return }
        #endif
        guard !safariBusy else { return }
        safariBusy = true
        defer { safariBusy = false }
        do {
            let source = safari
            try await Task.detached { try source.clear() }.value
            await applySafariItems([])
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func startSafariHistory() async {
        #if os(macOS)
        if liveSafariHistory {
            await refreshLiveSafariHistory()
            return
        }
        #endif
        await restoreSafariHistory()
    }

    private func restoreSafariHistory() async {
        guard !safariBusy else { return }
        safariBusy = true
        defer { safariBusy = false }
        do {
            let source = safari
            let items = try await Task.detached { try source.load() }.value
            await applySafariItems(items)
        } catch {
            await applySafariItems([])
            actionError = error.localizedDescription
        }
    }

    private func applySafariItems(_ items: [SearchItem]) async {
        guard safariItems != items else { return }
        safariItems = items
        safariIndex?.cancel()
        safariIndex = items.isEmpty ? nil : Task.detached(priority: .userInitiated) {
            SearchIndex(items: items)
        }
        safariCount = items.count
        indexChangedForPairing()
        await rebuild()
    }

    #if os(macOS)
    func setLiveSafariHistory(_ enabled: Bool) async {
        guard !safariBusy, liveSafariHistory != enabled else { return }
        liveHistoryEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "liveSafariHistory")
        safariLastChecked = nil
        safariLiveMessage = nil
        safariNeedsPermission = false
        await startSafariHistory()
    }

    func refreshLiveSafariHistory(force: Bool = false) async {
        guard liveSafariHistory, !safariBusy else { return }
        let now = ContinuousClock.now
        if !force, let safariLastChecked, now - safariLastChecked < .seconds(2) { return }
        safariLastChecked = now
        safariBusy = true
        defer { safariBusy = false }
        do {
            let reader = safariLive
            let snapshot = try await Task.detached(priority: .utility) { try reader.load() }.value
            safariLiveMessage = snapshot.warning.map { "Some Safari history is unavailable. \($0.localizedDescription)" }
            safariNeedsPermission = snapshot.warning == .permissionDenied
            await applySafariItems(snapshot.items)
        } catch {
            let issue = error as? SafariLiveHistorySource.ReadError
            safariNeedsPermission = issue == .permissionDenied
            safariLiveMessage = error.localizedDescription
            if issue != .databaseBusy { await applySafariItems([]) }
        }
    }
    #endif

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
        // or a folder is currently visible. Keep unrelated planning drafts.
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
        // A simultaneous folder scan or network refresh can delay the new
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

    func setPlatformExtras(_ enabled: Bool) async {
        guard !changingSources, !safariBusy, !bookmarkBusy, enabled != platformExtras else { return }
        changingSources = true
        defer { changingSources = false }
        if !isGlobalSearch || navigationLoading { reset() }
        platformExtras = enabled
        UserDefaults.standard.set(enabled, forKey: "platformExtras")
        #if os(macOS)
        cancelSpotlight()
        shortcutRevision += 1
        shortcutBusy = false
        shortcutCheckedAt = nil
        appleMailRevision += 1
        appleMailLoading?.cancel()
        appleMailLoading = nil
        appleMailBusy = false
        appleMailIssue = nil
        appleMailChecked = nil
        bookmarkStamp = nil
        safariLastChecked = nil
        bookmarkIssue = nil
        safariLiveMessage = nil
        folderRevision += 1
        folderScan?.cancel()
        if !enabled { folderItems.removeAll { $0.desktopDrive == true } }
        await clearAppleMail()
        async let personalFolders: Void = reloadFolders()
        async let mailRefresh: Void = refreshAppleMail(force: true)
        async let bookmarkRefresh: Void = startSafariBookmarks()
        async let historyRefresh: Void = startSafariHistory()
        async let shortcutRefresh: Void = refreshShortcuts(force: true)
        #endif
        await reloadApplications()
        #if os(macOS)
        await personalFolders
        await mailRefresh
        await bookmarkRefresh
        await historyRefresh
        await shortcutRefresh
        indexChangedForPairing()
        #endif
        updateSearch()
    }

    var activeShortcuts: ShortcutCatalog {
        #if os(macOS)
        var result = shortcutCatalog
        if !platformExtras { result.setAutomatic(false) }
        return result
        #else
        return shortcutCatalog
        #endif
    }

    func reloadApplications(reindex: Bool = true) async {
        appRefreshRevision += 1
        let revision = appRefreshRevision
        let items = await ApplicationSource.items(custom: appShortcuts, platformExtras: platformExtras)
        guard revision == appRefreshRevision, !Task.isCancelled else { return }
        appItems = items
        appsCount = items.count
        rebuildShortcutItems()
        if reindex { await rebuild() }
    }

    private func rebuildShortcutItems() {
        shortcutAliases = deviceIndex?.shortcutAliases(local: shortcutCatalog.saved) ?? [:]
        shortcutItems = activeShortcuts.items(alongside: appItems)
        if let deviceIndex {
            shortcutItems += deviceIndex.shortcutItems(excluding: shortcutItems + appItems)
        }
        let launchers = shortcutItems + appItems.filter { $0.shortcutName != nil }
        shortcutCount = launchers.count
        var shared: [String: ShortcutInput] = [:]
        for entry in deviceIndex?.shortcuts ?? [] {
            if let raw = entry.tabInput { shared[entry.name] = ShortcutInput(rawValue: raw) ?? .off }
        }
        // Resolve capabilities once per catalog change. Tab should not
        // inspect thousands of ordinary launchers on the main actor.
        var policies: [String: ShortcutInput] = [:]
        textDestinations = launchers.filter { launcher in
            guard let name = launcher.shortcutName else { return false }
            let policy = shortcutCatalog.input(for: name, fromMac: shared[name])
            guard policy != .off else { return false }
            policies[name] = policy
            return true
        }
        shortcutInputs = policies
    }

    private func storeShortcuts(_ next: ShortcutCatalog) async throws {
        try next.save()
        shortcutCatalog = next
        indexChangedForPairing()
        rebuildShortcutItems()
        await rebuild()
    }

    func addShortcutNames(_ text: String) async -> Int? {
        do {
            var next = shortcutCatalog
            let added = try next.add(text.components(separatedBy: .newlines), includingLibrary: platformExtras)
            if added > 0 { try await storeShortcuts(next) }
            return added
        } catch {
            actionError = error.localizedDescription
            return nil
        }
    }

    func forgetShortcut(_ id: UUID) async {
        var next = shortcutCatalog
        next.remove(id)
        do { try await storeShortcuts(next) }
        catch { actionError = error.localizedDescription }
    }

    #if os(macOS)
    func setShortcutIndexing(_ enabled: Bool) async {
        shortcutRevision += 1
        shortcutBusy = false
        shortcutMessage = nil
        var next = shortcutCatalog
        next.setAutomatic(enabled)
        do {
            try await storeShortcuts(next)
            if enabled { await refreshShortcuts(force: true) }
        } catch { actionError = error.localizedDescription }
    }

    func refreshShortcuts(force: Bool = false) async {
        guard ready, platformExtras, shortcutCatalog.automatic, !shortcutBusy else { return }
        guard force || shortcutCheckedAt.map({ Date().timeIntervalSince($0) >= 60 }) ?? true else { return }
        shortcutRevision += 1
        let revision = shortcutRevision
        shortcutCheckedAt = Date()
        shortcutBusy = true
        defer { if revision == shortcutRevision { shortcutBusy = false } }
        do {
            let detected = try await ShortcutCatalog.readLibrary()
            guard revision == shortcutRevision else { return }
            var next = shortcutCatalog
            next.replaceLibrary(with: detected)
            shortcutMessage = nil
            if shortcutCatalog.library != detected {
                try await storeShortcuts(next)
            } else {
                try next.save()
                shortcutCatalog = next
            }
        } catch {
            guard revision == shortcutRevision else { return }
            shortcutMessage = ShortcutCatalog.Failure.unavailable.localizedDescription
        }
    }
    #else
    func reloadShortcutNames() async {
        let updated = ShortcutCatalog.load()
        guard updated != shortcutCatalog else { return }
        shortcutCatalog = updated
        rebuildShortcutItems()
        await rebuild()
    }
    #endif

    @discardableResult
    func addAppShortcut(name: String, destination: String) async -> Bool {
        do {
            let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            var next = appShortcuts
            let previous = next.firstIndex { $0.name.compare(cleanName, options: .caseInsensitive) == .orderedSame }
            let shortcut = try ApplicationSource.makeShortcut(
                name: name, destination: destination, id: previous.map { next[$0].id } ?? UUID()
            )
            if let previous {
                next[previous] = shortcut
            } else {
                next.append(shortcut)
            }
            next.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            try ApplicationSource.saveShortcuts(next)
            appShortcuts = next
            await reloadApplications()
            return true
        } catch {
            actionError = error.localizedDescription
            return false
        }
    }

    func removeAppShortcut(_ id: UUID) async {
        do {
            let next = appShortcuts.filter { $0.id != id }
            try ApplicationSource.saveShortcuts(next)
            appShortcuts = next
            await reloadApplications()
        } catch {
            actionError = error.localizedDescription
        }
    }

    func addFolder(_ url: URL, writable: Bool = false) async {
        do {
            try await folders.add(url, writable: writable)
            #if os(macOS)
            scheduleSpotlight()
            #endif
            await reloadFolders()
        } catch {
            actionError = error.localizedDescription
        }
    }

    func addFiles(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        do {
            try await pins.add(urls)
        } catch {
            actionError = error.localizedDescription
        }
        await refreshPins()
    }

    private func updatePins() async -> Bool {
        let snapshot = await pins.snapshot()
        guard fileLocations.pins != snapshot.paths || pinnedFiles != snapshot.rows else { return false }
        fileLocations.pins = snapshot.paths
        pinnedFiles = snapshot.rows
        return true
    }

    private func refreshPins() async {
        _ = await updatePins()
        await localText.clear()
        refreshLookup(for: .files)
        await rebuild()
    }

    func forget(_ item: SearchItem) async {
        do {
            if item.id.hasPrefix("pin:") {
                try await pins.remove(item.id)
                if !isGlobalSearch { reset() }
                await refreshPins()
            } else if let grant = FolderCatalog.grantID(for: item) {
                folderScan?.cancel()
                folderRevision += 1
                try await folders.remove(grant)
                fileLocations.roots.removeValue(forKey: grant)
                if !isGlobalSearch { reset() }
                folderItems.removeAll { FolderCatalog.grantID(for: $0) == grant }
                await localText.clear()
                #if os(macOS)
                localDriveCount = nil
                scheduleSpotlight()
                #endif
                try? await folderCache.replace(with: folderItems, revision: folderRevision)
                refreshLookup(for: .files)
                await rebuild()
                await reloadFolders()
            }
        } catch {
            folderBusy = false
            actionError = error.localizedDescription
        }
    }

    func file(_ item: SearchItem) async throws -> AppleFolderFile {
        if item.id.hasPrefix("pin:") {
            let document = try await pins.resolve(item.id)
            if await updatePins() { await rebuild() }
            return document
        }
        #if os(macOS)
        if item.id.hasPrefix("spotlight:"), let url = item.url, url.isFileURL {
            if let bookmarked = await folders.matchSpotlightItems([item]).first, bookmarked.id != item.id,
               let file = try? await folders.resolve(bookmarked.id) { return file }
            return AppleFolderFile(rootURL: url, fileURL: url)
        }
        #endif
        return try await folders.resolve(item.id)
    }

    private func fileChildren(_ item: SearchItem) async throws -> [SearchItem] {
        #if os(macOS)
        if item.id.hasPrefix("spotlight:"), let url = item.url {
            if let match = await folders.matchSpotlightItems([item]).first, match.id != item.id {
                return try await folders.children(of: match.id)
            }
            return try await folders.children(at: url)
        }
        #endif
        return try await folders.children(of: item.id)
    }

    func toggleBrowse() {
        if browsing, sendTitle == nil, !history.isEmpty {
            restorePosition(at: history.startIndex)
            return
        }
        guard isGlobalSearch, !navigationLoading else { return }
        let revision = beginNavigationLoad(.folder)
        navigationTask = Task {
            let items = await browseRoots()
            let page = await folderPage(nil, items: items, send: nil, canCopyHere: false)
            guard finishNavigationLoad(revision) else { return }
            push(page)
        }
    }

    func sendText(_ value: String) -> Bool {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 8192, !navigationLoading else { return false }
        let url = URL(string: text)
        let web = url?.isWebLink == true && url?.user == nil && url?.password == nil &&
            !text.contains(where: \.isWhitespace) ? url : nil
        let item = SearchItem(id: "incoming:" + UUID().uuidString, title: web?.host ?? text, detail: "",
                              url: web, source: .bookmark, icon: web == nil ? "text.quote" : "link")
        return beginSend(item)
    }

    func canSend(_ item: SearchItem) -> Bool {
        sendTitle == nil && item.source != .sample && !item.title.isEmpty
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
    func beginSend(_ item: SearchItem? = nil, batch: [SearchItem] = []) -> Bool {
        guard let item = item ?? selected, canSend(item) else { return false }
        guard !navigationLoading else { return true }
        let revision = beginNavigationLoad(.send)
        let learningQuery = isGlobalSearch ? query : ""
        let learningSource = source
        let learningFullText = searchesFullText
        // Opening the action list clears live results. Keep proof of the
        // account that supplied this exact row, even without a cached index.
        let liveDriveOwner = item.source == .drive && lookupMatches.contains(item) ? account?.id : nil
        let knownFolders = folderItems
        // Touch can select a different row than the keyboard had highlighted.
        if results.contains(where: { $0.id == item.id }) {
            chosenID = item.id
            selectedID = item.id
        }
        navigationTask = Task {
            do {
                try Task.checkCancellation()
                var file: AppleFolderFile?
                var roots: [SearchItem] = []
                var destinations: [SearchItem] = []
                if item.source == .files {
                    file = try await self.file(item)
                    if batch.isEmpty {
                        roots = await folders.roots(writableOnly: true)
                        destinations = await folders.writableFolders(knownFolders)
                    }
                }
                guard revision == navigationRevision else { return }
                let input = ActionInput(item, file: file?.fileURL, recordURL: recordURL(for: item))
                let payload = input.link.map { HandoffPayload(url: $0, rootURL: file?.rootURL) }
                let apps: [SendChoice]
                if batch.isEmpty, platformExtras, let payload {
                    apps = PlatformHandoff.applications(for: payload).map(SendChoice.application)
                } else { apps = [] }
                var mail = await PlatformHandoff.canCompose(input, file: file)
                if mail, !batch.isEmpty {
                    var total = 0
                    for item in batch {
                        let resolved = try await self.file(item)
                        guard let bytes = await PlatformHandoff.attachmentSize(resolved),
                              bytes <= ActionInput.attachmentLimit - total else { mail = false; break }
                        total += bytes
                    }
                }
                guard revision == navigationRevision else { return }
                let people = mail ? contacts.emailDestinations : []
                let names = batch.isEmpty ? textDestinations : []
                let policies = shortcutInputs
                let plans = batch.isEmpty ? planningKinds : []
                let peer = batch.isEmpty && !item.id.hasPrefix("incoming:") ? peerName(for: item) : nil
                let history = suggestsDestinations ? destinationHistory : DestinationHistory()
                let movable = item.source == .files && !item.isFolder && batch.isEmpty
                let canMove = movable ? await folders.canCopy(to: item.id) : false
                guard revision == navigationRevision else { return }
                let page = await Task.detached(priority: .userInitiated) { [roots, destinations, mail] in
                    let catalog = DestinationCatalog(input: input, people: people, shortcuts: names,
                                                     inputs: policies, canCompose: mail, canPlan: plans, peer: peer,
                                                     isBatch: !batch.isEmpty)
                    let commands = catalog.primary + apps
                    let choices = commands + catalog.contacts + catalog.shortcuts
                    var send = PendingSend(input: input, payload: payload, query: learningQuery,
                                           source: learningSource, fullText: learningFullText, choices: choices, batch: batch)
                    send.liveDriveOwner = liveDriveOwner
                    send.canMove = canMove
                    let available = (destinations + roots).filter { send.acceptsFolder($0) }
                    let first = commands.map(\.row) + roots.filter { send.acceptsFolder($0) }
                    let candidates = choices.map(\.row) + available
                    let suggestions = history.suggestions(for: DestinationHistory.subject(item), candidates: candidates,
                                                          fingerprint: DestinationHistory.fingerprint)
                    send.suggestedIDs = Set(suggestions.map(\.id))
                    return LauncherPage.send(send, DestinationHistory.presenting(suggestions, before: first),
                                             SearchIndex(items: candidates))
                }.value
                let typed = nextFilter ?? ""
                guard finishNavigationLoad(revision) else { return }
                push(page, initialFilter: typed)
            } catch {
                if finishNavigationLoad(revision) { actionError = error.localizedDescription }
            }
        }
        return true
    }

    // A second Tab descends into the selected group without ever executing
    // a shortcut, sending a message or saving a draft.
    func advanceDestination(_ row: SearchItem) -> Bool {
        guard let send = page.send else { return false }
        if canEnterFolder(row) { return enterFolder(row) }
        guard !navigationLoading, let action = send.actions[row.id] else { return true }
        let title: String
        let children: [SendChoice]
        switch action {
        case .plan: return activateNavigationItem(row)
        case .group(let group):
            title = group.title
            children = send.choices.filter { choice in
                switch (group, choice.action) {
                case (.contacts, .person(let person)): return choice.row.id == person.id
                case (.shortcuts, .shortcut), (.shortcuts, .run): return choice.row.source == .shortcuts
                default: return false
                }
            }
        case .shortcut(let name) where send.input.link != nil:
            title = name
            children = SendChoice.formats(send.input, for: name, id: row.id)
        case .person(let person) where person.addresses.count > 1:
            title = person.name
            children = SendChoice.addresses(person)
        default: return true
        }
        let revision = beginNavigationLoad(.send)
        chosenID = row.id
        navigationTask = Task {
            let next = await Task.detached(priority: .userInitiated) {
                var sub = PendingSend(input: send.input, payload: send.payload, query: send.query,
                                      source: send.source, fullText: send.fullText, choices: children, step: title, batch: send.batch)
                sub.liveDriveOwner = send.liveDriveOwner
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

    private func restorePosition(at index: Int) {
        cancelNavigationLoad()
        let previous = history[index]
        history.removeSubrange(index...)
        page = previous.page
        searchText = previous.query
        updateSearch(restoring: previous.selectedID)
        refocus()
    }

    func canEnterFolder(_ item: SearchItem) -> Bool {
        guard item.isFolder else { return false }
        if let send = page.send { return send.acceptsFolder(item) }
        if item.source == .drive { return driveBrowser?.containsFolder(id: item.id) ?? false }
        return item.source == .files || item.source == .sample
    }

    @discardableResult
    func enterFolder(_ item: SearchItem? = nil) -> Bool {
        guard let item = item ?? selected, canEnterFolder(item) else { return false }
        guard !navigationLoading else { return true }
        let send = page.send
        let revision = beginNavigationLoad(send == nil ? .folder : .send)
        chosenID = item.id
        selectedID = item.id
        navigationTask = Task {
            do {
                let items: [SearchItem]
                var canCopyHere = false
                switch item.source {
                case .files:
                    items = try await fileChildren(item)
                    if send != nil { canCopyHere = await folders.canCopy(to: item.id) }
                case .drive:
                    guard let driveBrowser, driveBrowser.containsFolder(id: item.id) else {
                        if finishNavigationLoad(revision) { actionError = "This folder is unavailable in the current Drive index." }
                        return
                    }
                    items = await Task.detached(priority: .userInitiated) {
                        driveBrowser.children(of: item.id)
                    }.value
                case .sample:
                    items = KeylineExamples.children(of: item)
                default:
                    items = []
                }
                let page = await folderPage(item, items: items, send: send, canCopyHere: canCopyHere)
                let typed = nextFilter ?? ""
                guard finishNavigationLoad(revision) else { return }
                push(page, initialFilter: typed)
            } catch {
                if finishNavigationLoad(revision) { actionError = error.localizedDescription }
            }
        }
        return true
    }

    @discardableResult
    func activateNavigationItem(_ row: SearchItem,
                                onSubject: (@MainActor (SendChoice.SubjectAction, SearchItem) -> Void)? = nil) -> Bool {
        guard let send = page.send else { return false }
        if canEnterFolder(row) { return enterFolder(row) }
        guard !navigationLoading else { return true }

        if case .folders(let folder?, _, _, _, true) = page, send.canMove, row.id == SendChoice.moveHere.id {
            moveRequest = MoveRequest(item: send.origin, folder: folder)
            return true
        }
        let action: SendChoice.Action
        if case .folders(let destination, _, _, _, true) = page,
           row.id == SendChoice.copyHere.id, let destination {
            action = .copy(to: destination.id)
        } else if let choice = send.actions[row.id] {
            action = choice
        } else {
            return true
        }

        chosenID = row.id
        selectedID = row.id
        switch action {
        case .group: return advanceDestination(row)
        case .shortcut where send.input.link != nil: return advanceDestination(row)
        case .person(let person) where person.addresses.count > 1: return advanceDestination(row)
        default: break
        }
        let revision = beginNavigationLoad()
        let recordChoice = completedDestination(action, rowID: row.id, origin: send.origin)
        navigationTask = Task {
            do {
                try Task.checkCancellation()
                try validateOrigin(send)
                let status: String?
                switch action {
                case .subject(let operation):
                    guard let onSubject, send.batch.isEmpty else { throw DestinationFailure.unavailable }
                    guard finishNavigationLoad(revision), cancelSend() else { return }
                    onSubject(operation, send.origin)
                    return
                case .copy(let destination):
                    let file = try await self.file(send.origin)
                    try Task.checkCancellation()
                    let copy = try await folders.copy(file, to: destination)
                    status = "Copied \(copy.lastPathComponent)"
                case .reference:
                    try PlatformHandoff.copyText(send.input.reference)
                    status = send.input.isFile ? "Path copied" : send.input.link == nil ? "Title copied" : "Link copied"
                case .originalLink:
                    guard let link = send.input.originalLink, link == recordURL(for: send.origin) else {
                        throw DestinationFailure.unavailable
                    }
                    try PlatformHandoff.copyText(link.absoluteString)
                    status = "Link copied"
                case .share:
                    let failure: (Error) -> Void = { [weak self] error in self?.actionError = error.localizedDescription }
                    if !send.batch.isEmpty {
                        let files = try await attachments(for: send)
                        try PlatformHandoff.shareFiles(files, onSuccess: recordChoice, onFailure: failure)
                    } else if let payload = send.payload, payload.url.isFileURL || payload.url.isWebLink {
                        let prepared = try await preparedPayload(for: send)
                        try Task.checkCancellation()
                        try PlatformHandoff.share(prepared, onSuccess: recordChoice, onFailure: failure)
                    } else {
                        try PlatformHandoff.shareText(send.input.text, onSuccess: recordChoice, onFailure: failure)
                    }
                    finishNavigationLoad(revision)
                    return
                case .group: throw DestinationFailure.unavailable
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
                    let files = send.input.canAttach ? try await attachments(for: send) : []
                    try Task.checkCancellation()
                    try await PlatformHandoff.compose(send.input, to: recipient, blank: blank,
                                                      attachments: files, onSuccess: recordChoice) { [weak self] error in
                        self?.actionError = error.localizedDescription
                    }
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
                case .handoff:
                    try await offerToPeer(send.origin)
                    status = "Offered to \(peerLabel)"
                case .shortcut(let name):
                    try await runShortcut(name, id: row.id, input: send.input, format: .title)
                    status = "Sent to Shortcuts"
                case .run(let id, let name, let format):
                    try await runShortcut(name, id: id, input: send.input, format: format)
                    status = "Sent to Shortcuts"
                case .application(let app):
                    let payload = try await preparedPayload(for: send)
                    try Task.checkCancellation()
                    try await PlatformHandoff.open(payload, with: app)
                    try Task.checkCancellation()
                    recordOpen(send.origin, query: send.query, source: send.source, fullText: send.fullText)
                    status = nil
                }
                guard finishNavigationLoad(revision) else { return }
                switch action {
                case .compose, .person, .address: break // Mail reports completion separately.
                default: recordChoice()
                }
                _ = cancelSend()
                actionStatus = status
                if case .copy = action { await reloadFolders() }
            } catch {
                if finishNavigationLoad(revision) { actionError = error.localizedDescription }
            }
        }
        return true
    }

    private func attachments(for send: PendingSend) async throws -> [HandoffPayload] {
        var files: [HandoffPayload] = []
        for item in send.batch.isEmpty ? [send.origin] : send.batch {
            let file = try await self.file(item).preparedForAccess()
            try Task.checkCancellation()
            files.append(HandoffPayload(url: file.fileURL, rootURL: file.rootURL))
        }
        return files
    }

    private func preparedPayload(for send: PendingSend) async throws -> HandoffPayload {
        guard let payload = send.payload else { throw DestinationFailure.unavailable }
        guard payload.url.isFileURL else { return payload }
        let file = try await self.file(send.origin).preparedForAccess()
        return HandoffPayload(url: file.fileURL, rootURL: file.rootURL)
    }

    private func runShortcut(_ name: String, id: String, input: ActionInput,
                             format: ActionInput.Format) async throws {
        guard shortcutInput(for: name).accepts(input, format: format),
              textDestinations.contains(where: { $0.id == id && $0.shortcutName == name }),
              let url = input.runURL(name, format: format),
              await ApplicationSource.openURL(url) else { throw DestinationFailure.shortcut }
    }

    private func checkedEmail(_ person: DestinationPerson, address: String) throws -> String {
        guard let current = contacts.detail(for: person.id), current.name == person.name,
              current.emails.contains(where: { $0.value == address }), ActionInput.validAddress(address)
        else { throw DestinationFailure.unavailable }
        return address
    }

    private func validateOrigin(_ send: PendingSend) throws {
        let item = send.origin
        switch item.source {
        case .contacts: guard contact(item) != nil else { throw DestinationFailure.unavailable }
        case .calendar: guard event(item) != nil else { throw DestinationFailure.unavailable }
        case .reminders: guard reminder(item) != nil else { throw DestinationFailure.unavailable }
        case .drive:
            if let owner = send.liveDriveOwner {
                guard account?.id == owner else { throw DestinationFailure.unavailable }
            } else {
                guard driveCache != nil, ranking.index.contains(id: item.id) else { throw DestinationFailure.unavailable }
            }
        case .mail:
            // Entering Tab clears live matches. An archive hit remains valid
            // while the same Fastmail account is present and authorized.
            guard canOpenMail(item) else { throw DestinationFailure.unavailable }
        case .bookmark, .safari, .apps, .shortcuts:
            if item.id.hasPrefix("incoming:") { return }
            guard let current = ranking.index.item(withID: item.id), current.title == item.title,
                  current.url == item.url else { throw DestinationFailure.unavailable }
        default: break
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

    private func browseRoots() async -> [SearchItem] {
        let local = await folders.roots()
        return local + pinnedFiles + (driveBrowser?.browseRoots() ?? []) + (showExamples ? [KeylineExamples.browseRoot] : [])
    }

    private func refreshBrowsePage() async {
        guard !navigationLoading, case .folders(let folder, _, _, nil, _) = page else { return }
        let revision = navigationRevision
        browseRevision += 1
        let refresh = browseRevision
        let items: [SearchItem]
        switch folder?.source {
        case nil:
            items = await browseRoots()
        case .files:
            guard let folder else { return }
            do {
                items = try await fileChildren(folder)
            } catch {
                guard revision == navigationRevision, refresh == browseRevision else { return }
                actionStatus = "Couldn’t refresh this folder. Showing its previous listing."
                return
            }
        case .drive:
            guard let folder, let driveBrowser else { return }
            items = await Task.detached(priority: .userInitiated) {
                driveBrowser.children(of: folder.id)
            }.value
        default:
            return
        }
        let refreshed = await folderPage(folder, items: items, send: nil, canCopyHere: false)
        guard revision == navigationRevision, refresh == browseRevision, !navigationLoading else { return }
        page = refreshed
        rank(retaining: selectedID)
    }

    private func folderPage(
        _ item: SearchItem?, items: [SearchItem], send: PendingSend?, canCopyHere: Bool
    ) async -> LauncherPage {
        let alreadyOrdered = item?.source == .drive
        let (rows, pageIndex) = await Task.detached(priority: .userInitiated) {
            let visible = send.map { subject in items.filter { subject.acceptsFolder($0) } } ?? items
            let rows = alreadyOrdered ? visible : Self.orderedFolders(visible)
            return (rows, SearchIndex(items: rows))
        }.value
        return .folders(item, rows, pageIndex, send, canCopyHere)
    }

    private nonisolated static func orderedFolders(_ items: [SearchItem]) -> [SearchItem] {
        var seen: Set<String> = []
        return items.filter { seen.insert($0.id).inserted }.sorted(by: SearchItem.folderOrder)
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

    private func refreshAppleSources(restoreCache: Bool = false, scanFolders: Bool = true) async {
        // Refresh permission changes immediately, independently of the file
        // provider's scan interval. Combine concurrent reads in one rebuild.
        let readEvents = scanFolders || calendarAccess != calendar.status
        let readPeople = scanFolders || contactsAllowed != contacts.canRead || contacts.refreshOnActivation
        let readTodos = scanFolders || remindersAllowed != (reminders.status == .fullAccess)
        guard readEvents || readPeople || readTodos else { return }
        async let files: Void = scanFolders ? reloadFolders(restoreCache: restoreCache) : ()
        async let events: Void = readEvents ? reloadCalendar(reindex: false) : ()
        async let people: Void = readPeople ? reloadContacts(reindex: false) : ()
        async let todos: Void = readTodos ? reloadReminders(reindex: false) : ()
        if scanFolders { await reloadApplications(reindex: false) }
        await events
        await people
        await todos
        await rebuild()
        await files
    }

    func refreshFileSources() async {
        async let driveRefresh: Void = refreshDrive(force: true)
        async let pairedRefresh: Void = refreshPairing(immediate: true)
        await refreshFiles()
        await driveRefresh
        await pairedRefresh
    }

    func refreshFiles() async {
        // A provider can replace contents without changing a title, size or date.
        await localText.clear()
        async let pinsRefreshed: Void = refreshPinnedDocuments()
        await reloadFolders(refreshContents: true)
        await pinsRefreshed
    }

    private func refreshPinnedDocuments() async {
        guard !pinnedFiles.isEmpty, !refreshingPins else { return }
        refreshingPins = true
        defer { refreshingPins = false }
        do {
            if try await pins.refresh() { await refreshPins() }
        } catch is CancellationError {
            return
        } catch {
            actionError = "Couldn’t refresh pinned files. " + error.localizedDescription
        }
    }

    func reloadFolders(restoreCache: Bool = false, refreshContents: Bool = false) async {
        folderScan?.cancel()
        folderRevision += 1
        let revision = folderRevision
        folderBusy = true
        defer {
            if revision == folderRevision {
                folderScan = nil
                folderBusy = false
                folderRefreshedAt = Date()
            }
        }
        let roots = await folders.rootSnapshot()
        guard revision == folderRevision else { return }
        let previousRoots = fileLocations.roots
        fileLocations.roots = roots.paths
        folderRoots = roots.rows
        if restoreCache {
            var saved = await folderCache.load(grants: Set(roots.paths.keys))
            #if os(macOS)
            if !platformExtras { saved.removeAll { $0.desktopDrive == true } }
            #endif
            guard revision == folderRevision else { return }
            if !saved.isEmpty {
                showingCachedFiles = true
                folderItems = saved
                refreshLookup(for: .files)
                await rebuild()
                guard revision == folderRevision else { return }
            }
        }
        let scan = Task { [folders, platformExtras] in try await folders.scan(platformExtras: platformExtras) }
        folderScan = scan
        do {
            let fresh = try await scan.value
            let warning = await folders.scanWarning
            let updatedRoots = await folders.rootSnapshot()
            #if os(macOS)
            let localCount = await folders.localDriveCount
            let limit = platformExtras ? FolderCatalog.macScanLimit : FolderCatalog.scanLimit
            #else
            let limit = FolderCatalog.scanLimit
            #endif
            let unavailable = await folders.unavailablePaths
            let previous = folderItems
            let (merged, changed) = await Task.detached(priority: .userInitiated) {
                let rows = FolderCatalog.merging(fresh, cached: previous, unavailablePaths: unavailable,
                                                 limit: limit)
                return (rows, rows != previous)
            }.value
            guard revision == folderRevision else { return }
            fileLocations.roots = updatedRoots.paths
            folderRoots = updatedRoots.rows
            folderWarning = warning
            #if os(macOS)
            localDriveCount = localCount
            #endif
            showingCachedFiles = merged.count > fresh.count
            if changed { folderItems = merged }
            if changed || (refreshContents && hasFileGrants) {
                refreshLookup(for: .files)
            }
            if changed {
                // Indexing and cache encoding can run concurrently. Never hold
                // back fresh search results on a cache write.
                async let update: Void = rebuild()
                do {
                    try await folderCache.replace(with: merged, revision: revision)
                } catch {
                    if revision == folderRevision {
                        folderWarning = [warning, "Couldn’t save the file list for offline search."]
                            .compactMap { $0 }.joined(separator: " ")
                    }
                }
                await update
            } else if !isGlobalSearch {
                await refreshBrowsePage()
            } else if previousRoots != updatedRoots.paths {
                rank()
            }
        } catch is CancellationError {
            return
        } catch {
            guard revision == folderRevision else { return }
            showingCachedFiles = !folderItems.isEmpty
            folderWarning = error.localizedDescription
        }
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
        if previousAccount?.id != signedIn.id { refreshLookup(for: .drive, accountChanged: true) }
        showExamples = false
        if source == .sample { source = nil }
        updateDriveSummary()
        await rebuild()
    }

    private func showFirstPage(_ snapshot: DriveSnapshot, owner: String) async {
        guard account?.id == owner, driveCache == nil || driveCache?.snapshot.isProvisional == true else { return }
        driveCache = DriveCache(owner: owner, snapshot: snapshot)
        updateDriveSummary()
        refreshLookup(for: .drive)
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
            refreshedAt = Date()
            let cache = DriveCache(owner: account.id, snapshot: snapshot)
            let changed = !snapshot.hasSameIndex(as: driveCache?.snapshot)
            driveCache = cache
            updateDriveSummary()
            if changed {
                refreshLookup(for: .drive)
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
        } catch GoogleOAuth.Failure.connection {
            // On a cold launch the first network request refreshes the token.
            driveNotice = .offline
        } catch let error as URLError where error.code == .notConnectedToInternet || error.code == .networkConnectionLost {
            driveNotice = .offline
        } catch {
            driveNotice = .message(error.localizedDescription)
        }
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
        #if os(macOS)
        scheduleSpotlight()
        scheduleAppleMailSearch()
        #endif
        cancelFastmailSearch()
        scheduleLookup(keepingSelection: false)
        scheduleFastmailSearch()
    }

    private func scheduleFastmailSearch() {
        guard fastmail.username != nil, !localLaunchQuery || source == .mail || searchesFullText else { return }
        searchFastmail(learnedID: usage.learnedID(for: query, source: source, fullText: searchesFullText),
                       allowInAll: lookupPlan.fastmail)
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

    #if os(macOS)
    func setSpotlightScope(_ scope: SpotlightScope) {
        guard scope != spotlightScope else { return }
        spotlightScope = scope
        UserDefaults.standard.set(scope.rawValue, forKey: SpotlightScope.preferenceKey)
        // Drop old hits now, without restarting any online full-text searches.
        scheduleSpotlight()
        if isGlobalSearch { rank() }
    }

    func checkSpotlight(_ filename: String) async throws -> SpotlightFileSearch.Result {
        try await folders.spotlightResults(spotlight, query: filename, scope: spotlightScope)
    }

    private func cancelSpotlight() {
        spotlightTask?.cancel()
        learnedFileTask?.cancel()
        learnedFileTask = nil
        learnedFiles = []
        spotlightTask = nil
        spotlightItems = []
        if spotlightSearching { spotlightSearching = false }
        if spotlightStatus != nil { spotlightStatus = nil }
    }

    private func scheduleSpotlight() {
        cancelSpotlight()
        guard platformExtras, isGlobalSearch, source == nil || source == .files, hasQuery else { return }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullText = searchesFullText
        let scopes: [SearchSource?] = source == nil ? [nil] : [source, nil]
        let learned = Set(scopes.compactMap { usage.preferredID(for: text, source: $0, fullText: fullText) })
        let scope = spotlightScope
        let paths = learned.compactMap { usage.spotlightURL(for: $0) }.filter { scope.includes($0) }
        let bookmarkIDs = Set(learned.filter { $0.hasPrefix("file:") })
        spotlightSearching = scope != .off || !bookmarkIDs.isEmpty
        // A trained abbreviation should work before a system-wide query
        // finishes. Resolve only its previously granted file, off the UI thread.
        if !paths.isEmpty || !bookmarkIDs.isEmpty {
            learnedFileTask = Task { [weak self, folders] in
                var saved: [SearchItem] = []
                for url in paths {
                    guard !Task.isCancelled else { return }
                    if let item = await folders.learnedSpotlightItem(at: url) { saved.append(item) }
                }
                for id in bookmarkIDs.sorted() {
                    guard !Task.isCancelled else { return }
                    if let item = try? await folders.itemAtFileID(id) { saved.append(item) }
                }
                guard !Task.isCancelled, let self else { return }
                self.learnedFiles = saved
                self.learnedFileTask = nil
                self.spotlightSearching = self.spotlightTask != nil
                self.rank()
            }
        }
        guard scope != .off else { return }
        spotlightTask = Task { [weak self] in
            // Give very broad one-key queries a little longer to coalesce.
            do { try await Task.sleep(for: .milliseconds(text.utf8.count == 1 ? 70 : 35)) } catch { return }
            await self?.searchSpotlight(text, scope: scope)
        }
    }

    private func searchSpotlight(_ text: String, scope: SpotlightScope) async {
        do {
            let found = try await folders.spotlightResults(spotlight, query: text, scope: scope)
            guard !Task.isCancelled, scope == spotlightScope else { return }
            spotlightItems = found.items
            if found.partial { spotlightStatus = "Spotlight results are partial. Try a narrower search." }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            spotlightStatus = error.localizedDescription
        }
        guard !Task.isCancelled else { return }
        spotlightSearching = learnedFileTask != nil
        spotlightTask = nil
        if !spotlightItems.isEmpty { rank(retaining: selectedID) }
    }
    #endif

    private func refreshLookup(for changedSource: SearchSource, accountChanged: Bool = false) {
        // An in-flight title lookup can span the first page and the final
        // index. Only an account change invalidates those title results.
        guard isGlobalSearch, searchesFullText || accountChanged,
              source == changedSource || source == nil else { return }
        scheduleLookup(keepingSelection: true)
    }

    private func cancelLookup() {
        lookupTask?.cancel()
        lookupTask = nil
        lookupMatches.removeAll()
        if lookupInProgress { lookupInProgress = false }
        if lookupStatus != nil { lookupStatus = nil }
    }

    private func scheduleLookup(keepingSelection: Bool) {
        cancelLookup()
        rank(retaining: keepingSelection ? selectedID : nil)
        guard isGlobalSearch, !localLaunchQuery || source != nil || searchesFullText else { return }
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let fullText = searchesFullText
        let plan = lookupPlan
        let driveAccount = plan.drive ? account : nil
        let snapshot = driveCache?.snapshot
        let username = plan.mail ? mailUsername : nil
        let searchFiles = fullText && (source == nil || source == .files)
        let documents = searchFiles ? pinnedFiles : []
        let files = searchFiles ? folderItems : []
        guard driveAccount != nil || username != nil || !files.isEmpty || !documents.isEmpty else { return }
        guard text.count >= 2 else {
            if fullText && !text.isEmpty { lookupStatus = "Type at least two characters to search contents." }
            return
        }
        lookupInProgress = true
        let delay = fullText ? 300 : (source == nil ? 500 : 400)
        lookupTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
            await self?.searchMore(text, fullText: fullText, driveAccount: driveAccount, snapshot: snapshot,
                                   username: username, files: files, documents: documents)
        }
    }

    private func searchMore(_ text: String, fullText: Bool, driveAccount: GoogleAuth.Account?,
                            snapshot: DriveSnapshot?, username: String?, files: [SearchItem],
                            documents: [SearchItem]) async {
        await withTaskGroup(of: LookupResult.self) { group in
            if let driveAccount {
                group.addTask { [auth, drive] in
                    await LookupResult.search(.drive) {
                        try await auth.withAccessToken(for: driveAccount.id) { token in
                            let match = try await drive.search(text, fullText: fullText, snapshot: snapshot,
                                                               expectedPermissionID: driveAccount.permissionID,
                                                               accessToken: token)
                            return (match.items, match.coverageIsPartial)
                        }
                    }
                }
            }
            if let username {
                group.addTask { [mail] in
                    await LookupResult.search(.mail) {
                        try await mail.search(text, fullText: fullText, username: username)
                    }
                }
            }
            if !files.isEmpty || !documents.isEmpty {
                group.addTask { [localText, folders, pins] in
                    await LookupResult.search(.files) {
                        try Task.checkCancellation()
                        let match = try await localText.search(query: text, items: documents + files) { id in
                            if id.hasPrefix("pin:") { return try await pins.resolve(id) }
                            return try await folders.resolve(id)
                        }
                        return (match.items, match.partial)
                    }
                }
            }

            var partial: [String] = []
            var unavailable: [String] = []
            for await match in group {
                guard !Task.isCancelled else { return }
                lookupMatches.append(contentsOf: match.items)
                if match.driveOffline { driveNotice = .offline }
                if match.partial { partial.append(match.source.title) }
                if match.failed { unavailable.append(match.source.title) }
                if !match.items.isEmpty { rank(retaining: selectedID) }
            }
            guard !Task.isCancelled else { return }
            let messages = [
                unavailable.isEmpty ? nil : "Search unavailable in \(unavailable.sorted().joined(separator: ", ")).",
                partial.isEmpty ? nil : "Partial results in \(partial.sorted().joined(separator: ", "))."
            ].compactMap { $0 }
            lookupStatus = messages.isEmpty ? nil : messages.joined(separator: " ")
            lookupInProgress = false
            lookupTask = nil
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
        let currentSafari = safariIndex
        let currentFiles = folderIndex
        // Capture cheap array snapshots here. Flatten them once on the worker
        // so a large Contacts or Mail refresh keeps the search field free.
        let localSources: [[SearchItem]] = [
            calendarItems, contactItems, reminderItems, appItems, shortcutItems,
            pinnedFiles, mailItems, showExamples ? KeylineExamples.items : []
        ]
        let prepared = await currentDrive?.value
        var reusable: [SearchIndex] = []
        if let prepared { reusable.append(prepared.0) }
        if let shared = deviceIndex?.index { reusable.append(shared) }
        if let history = await currentSafari?.value { reusable.append(history) }
        if let bookmarkIndex { reusable.append(bookmarkIndex) }
        if let mailIndex = fastmailStore.index { reusable.append(mailIndex) }
        if let files = await currentFiles?.value { reusable.append(files) }
        #if os(macOS)
        if let appleMailIndex { reusable.append(appleMailIndex) }
        #endif
        guard revision == buildRevision else { return }
        let merge = Task.detached(priority: .userInitiated) { [reusable] in
            SearchIndex(items: Array(localSources.joined()), reusing: reusable)
        }
        mergingIndexes = merge
        let rebuilt = await merge.value
        guard revision == buildRevision else { return }
        mergingIndexes = nil
        ranking.index = rebuilt
        resolveHandoff()
        // The Drive and mail indexes may finish after the first pairing
        // refresh. Resolve newly available targets before the next keystroke.
        mergePairedLearning()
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
        if source == nil || source == .files || source == .drive {
            // Rebuilding is asynchronous. Hide the old account immediately,
            // while admitting authenticated results before the first page.
            let prefix = driveCache.map { "drive:\($0.snapshot.accountID):" }
            rows.removeAll { item in
                guard item.source == .drive else { return false }
                guard account != nil else { return true }
                return prefix.map { !item.id.hasPrefix($0) } ?? !lookupMatches.contains(item)
            }
            rows = fileLocations.unique(rows, retaining: chosenID)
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
        if source == nil || source == .bookmark || source == .safari {
            rows = SafariBookmarkSource.uniquePages(in: rows, retaining: chosenID)
            if source == nil { rows = rows.uniqueWebDestinations(retaining: chosenID) }
        }
        if source == nil || source == .mail {
            // Exclude unavailable providers before choosing a copy of a message.
            rows.removeAll { $0.source == .mail && !mailAvailable($0) }
            rows = rows.uniqueMessages(retaining: chosenID)
        }
        return rows
    }

    #if os(macOS) || targetEnvironment(simulator)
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
        var target = isGlobalSearch ? usage.learnedID(for: query, source: source, fullText: searchesFullText) : nil
        switch page {
        case .search:
            if showingHome {
                let home = ranking.home(visible: visibleRows)
                if home != results { results = home }
                break
            }
            #if os(macOS)
            let learnedURLs = Set(learnedFiles.compactMap { $0.url?.standardizedFileURL })
            let matches = learnedFiles + spotlightItems.filter { item in
                guard !learnedURLs.isEmpty, let url = item.url else { return true }
                return !learnedURLs.contains(url.standardizedFileURL)
            }
            let mail = appleMailMatches + fastmailStore.matches
            #else
            let matches: [SearchItem] = []
            let mail = fastmailStore.matches
            #endif
            let titleMatches = searchesFullText ? matches : matches + mail + lookupMatches
            let contents = searchesFullText ? lookupMatches + mail : []
            let rows = ranking.search(query, source: source, fullText: searchesFullText,
                                      contentMatches: contents, indexedTitleMatches: titleMatches,
                                      retaining: chosenID, visible: visibleRows)
            let ordered = LauncherRanking.stabilize(rows, keeping: previous, old: results, learned: target)
            if ordered != results { results = ordered }
        case .folders(_, let contents, let browserIndex, let send, let canCopy):
            let matches = hasQuery ? browserIndex.search(query, usage: usage, limit: browserIndex.count) : contents
            let operations = send?.canMove == true ? [SendChoice.copyHere, SendChoice.moveHere] : [SendChoice.copyHere]
            results = canCopy && !hasQuery ? operations + matches : matches
        case .send(let send, let shortcuts, let sendIndex):
            var rows = hasQuery ? sendIndex.search(query, usage: usage, limit: 64, includeAliases: true) : shortcuts
            if hasQuery, send.step == nil, let date = PlanTime.parse(query) {
                let plans = shortcuts.filter { row in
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
        #if os(macOS)
        if let id = target, id.hasPrefix("spotlight:"),
           usage.spotlightURL(for: id).map({ spotlightScope.includes($0) }) != true {
            target = nil
        }
        #endif
        // A hidden provider should not block Return in shared search. Retain
        // the assignment so it works again if its owner opts back in.
        if !platformExtras, let id = target {
            if id.hasPrefix("spotlight:") || id.hasPrefix("mail:local:") ||
               (id.hasPrefix("app:") && !id.hasPrefix("app:link:") &&
                !ApplicationSource.sharedApps.contains(where: { $0.id == id })) {
                target = nil
            }
            #if os(macOS)
            if id.hasPrefix("shortcut:"), !ranking.index.contains(id: id),
               let uuid = UUID(uuidString: String(id.dropFirst("shortcut:".count))),
               shortcutCatalog.library.contains(where: { $0.id == uuid }) {
                target = nil
            }
            if id.hasPrefix("file:"), source == .drive || !ranking.index.contains(id: id),
               usage.learnedDesktopDrive(for: query, source: source, fullText: searchesFullText) {
                target = nil
            }
            #endif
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
        } catch {
            actionError = "Keyline could not save your learned shortcuts."
        }
        if syncLearning { publishLearning() }
        sendLearningChanges()
    }

    private func sendLearningChanges() {
        guard deviceOptions.learning, let exchange = deviceExchange else { return }
        let current = usage.translatingShortcuts(shortcutAliases)
        let options = deviceOptions
        Task {
            guard deviceExchange === exchange, deviceOptions == options else { return }
            do { try await exchange.sendLearning(current, options: options) }
            catch {
                guard deviceExchange === exchange else { return }
                pairing.notice = "Learning sync paused. Keyline will retry on the next check."
            }
        }
    }

    private func publishLearning() {
        guard let data = try? JSONEncoder().encode(usage.forCloudSync()), data.count < 900_000 else { return }
        NSUbiquitousKeyValueStore.default.set(data, forKey: "learning")
    }

    private func mergeCloudLearning() {
        guard syncLearning,
              let data = NSUbiquitousKeyValueStore.default.data(forKey: "learning"),
              let remote = try? JSONDecoder().decode(SearchUsage.self, from: data) else { return }
        ranking.usage.merge(remote.forCloudSync())
        try? storage.write(usage, name: "learning.json")
        if !usage.forCloudSync().hasSameRecords(as: remote) { publishLearning() }
        sendLearningChanges()
        rank()
    }
}

extension LauncherModel {
    private static var publishesIndex: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }

    var peerLabel: String { Self.publishesIndex ? "iPhone" : "Mac" }

    var pendingHandoffSource: String? {
        guard incomingItem == nil, let handoff, handoff.isCurrent(),
              handoff.id.uuidString != UserDefaults.standard.string(forKey: "lastDismissedHandoff")
        else { return nil }
        return handoff.source.title
    }
    private var sharedOptions: DeviceSyncOptions? {
        Self.publishesIndex ? deviceOptions : deviceIndex?.options
    }

    private func peerName(for item: SearchItem) -> String? {
        handoffRecord(for: item) == nil ? nil : peerLabel
    }

    private func handoffRecord(for item: SearchItem) -> SearchItem? {
        guard pairing.connected, let options = sharedOptions else { return nil }
        if DeviceHandoff.supports(item, options: options) { return item }
        guard let file = fileLocations.grantedCopy(of: item, in: ranking.index),
              DeviceHandoff.supports(file, options: options) else { return nil }
        return file
    }

    private func offerToPeer(_ item: SearchItem) async throws {
        guard let exchange = deviceExchange, let record = handoffRecord(for: item) else {
            throw DestinationFailure.unavailable
        }
        try await exchange.sendHandoff(record, options: deviceOptions)
        guard deviceExchange === exchange else { throw CancellationError() }
    }

    private func resolveHandoff() {
        handoffTask?.cancel()
        guard let offer = handoff, let options = sharedOptions, offer.isCurrent(),
              offer.id.uuidString != UserDefaults.standard.string(forKey: "lastDismissedHandoff") else {
            if incomingItem != nil { incomingItem = nil }
            return
        }
        let index = ranking.index
        if let current = incomingItem, offer.source == .files || index.item(withID: current.id) != current {
            // A second grant may now contain the same file breadcrumb. Wait
            // for uniqueness to be verified again before offering the row.
            incomingItem = nil
        }
        let resolution = Task.detached(priority: .utility) { offer.resolve(in: index, options: options) }
        handoffTask = Task { [weak self] in
            let row = await withTaskCancellationHandler { await resolution.value } onCancel: { resolution.cancel() }
            guard !Task.isCancelled, let self, self.handoff?.id == offer.id else { return }
            self.incomingItem = row
            self.handoffTask = nil
        }
    }

    func dismissHandoff() {
        if let handoff { UserDefaults.standard.set(handoff.id.uuidString, forKey: "lastDismissedHandoff") }
        handoffTask?.cancel()
        incomingItem = nil
        handoff = nil
    }

    // Leave opening the local record to a separate tap or Return. Never
    // change the current selection simply because a remote offer arrived.
    func revealHandoff() {
        guard let item = incomingItem, let handoff, handoff.isCurrent(),
              ranking.index.item(withID: item.id) == item, peerName(for: item) != nil else {
            dismissHandoff()
            return
        }
        dismissHandoff()
        launchSearch(item.title)
        filter = item.source
        updateSearch(restoring: item.id)
    }

    func restorePairing() async {
        guard !pairing.busy, !pairing.connected else { return }
        pairing.busy = true
        do {
            let folder = try await Task.detached { try SyncFolder.restore() }.value
            guard let folder else { pairing.busy = false; return }
            await attach(folder)
        } catch {
            pairing.busy = false
            pairing.notice = error.localizedDescription
        }
    }

    func pairDevices(folder url: URL, code: String) async {
        guard !pairing.busy, !pairing.connected else { return }
        pairing.busy = true
        pairing.notice = nil
        let isMac = Self.publishesIndex
        do {
            let folder = try await Task.detached(priority: .userInitiated) {
                let key = try code.isEmpty && isMac ? SyncFolder.makeKey() : code
                return try SyncFolder.connect(url: url, key: key, createIfMissing: isMac && code.isEmpty)
            }.value
            await attach(folder)
        } catch {
            pairing.busy = false
            pairing.notice = error.localizedDescription
        }
    }

    private func attach(_ folder: SyncFolder) async {
        let exchange = DeviceExchange(folder: folder, mac: Self.publishesIndex)
        deviceFolder = folder
        deviceExchange = exchange
        pairing.folder = folder.name
        if let cached = try? await exchange.cachedIndex(), deviceExchange === exchange {
            await installIndex(cached)
        }
        guard deviceExchange === exchange else { return }
        pairing.busy = false
        await refreshPairing(immediate: true)
    }

    func pairingCode() -> String? { deviceFolder?.key }

    func disconnectPairing() async {
        guard let exchange = deviceExchange else { return }
        // An automatic check may start while the disconnect prompt is open.
        // Detach first, then serialize cleanup behind any file operation.
        deviceExchange = nil
        pairing.busy = true
        deviceDebounce?.cancel()
        devicePending = DeviceRefreshQueue()
        do {
            try await exchange.disconnect()
            deviceFolder = nil
            lastDeviceCheck = nil
            deviceIndex = nil
            pendingLearning = nil
            handoff = nil
            resolveHandoff()
            pairing = DeviceSyncStatus()
            deviceOptions = DeviceSyncOptions()
            deviceOptions.save()
            rebuildShortcutItems()
            await rebuild()
        } catch {
            deviceExchange = exchange
            pairing.busy = false
            pairing.notice = error.localizedDescription
        }
    }

    func setDeviceOptions(_ options: DeviceSyncOptions) {
        guard deviceOptions != options else { return }
        deviceOptions = options
        if !options.learning { pendingLearning = nil }
        resolveHandoff()
        options.save()
        if deviceExchange != nil {
            Task { await refreshPairing(immediate: true) }
        }
    }

    private func indexChangedForPairing() {
        guard Self.publishesIndex else { return }
        deviceRevision += 1
        guard deviceExchange != nil else { return }
        // A single change notification can update multiple sources together.
        deviceDebounce?.cancel()
        deviceDebounce = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            await self?.refreshPairing(immediate: true)
        }
    }

    private func installIndex(_ index: ReceivedIndex) async {
        deviceIndex = index
        pairing.bookmarks = index.bookmarkCount
        pairing.history = index.historyCount
        pairing.shortcuts = index.shortcuts.count
        pairing.indexDate = index.updated
        pairing.macLearning = index.options.learning
        rebuildShortcutItems()
        await rebuild()
    }

    @discardableResult
    private func mergePairedLearning() -> Bool {
        guard deviceOptions.learning, let incoming = pendingLearning else { return false }
        let index = ranking.index
        var merged = usage
        let localIDs = Dictionary(shortcutAliases.map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        merged.mergePaired(incoming.translatingShortcuts(localIDs)) { id in
            index.contains(id: id) || fastmailStore.canResolve(id)
        }
        guard !merged.hasSamePairedRecords(as: usage) else { return false }
        objectWillChange.send()
        ranking.usage = merged
        do { try storage.write(usage, name: "learning.json") }
        catch { actionError = "Keyline couldn’t save the shared abbreviations." }
        if syncLearning { publishLearning() }
        if isGlobalSearch, hasQuery { scheduleFastmailSearch() }
        return true
    }

    func periodicPairing(force: Bool = false) async {
        #if os(macOS)
        if deviceOptions.bookmarks { await refreshSafariBookmarks(force: force) }
        if deviceOptions.history { await refreshLiveSafariHistory(force: force) }
        if deviceOptions.shortcuts { await refreshShortcuts(force: force) }
        #endif
        await refreshPairing(immediate: true, force: force)
    }

    func refreshPairing(immediate: Bool = false, force: Bool = false) async {
        guard let exchange = deviceExchange else { return }
        if pairing.busy {
            devicePending.enqueue(immediate: immediate, force: force)
            return
        }
        let now = ContinuousClock.now
        if !immediate && !force, let lastDeviceCheck, now - lastDeviceCheck < .seconds(5) { return }
        pairing.busy = true
        var forced = force
        while true {
            lastDeviceCheck = .now
            await synchronize(exchange, force: forced)
            guard deviceExchange === exchange else { return }
            guard let pending = devicePending.take() else { break }
            forced = pending == .forced
        }
        pairing.busy = false
    }

    var enabledSharedSources: Set<SharedSource> {
        var result: Set<SharedSource> = []
        if hasFileGrants { result.insert(.files) }
        if account != nil { result.insert(.drive) }
        if fastmail.username != nil { result.insert(.fastmail) }
        if mailUsername != nil { result.insert(.mail) }
        if calendarAccess == .fullAccess { result.insert(.calendar) }
        if contactsAllowed { result.insert(.people) }
        if remindersAllowed { result.insert(.reminders) }
        return result
    }

    private func synchronize(_ exchange: DeviceExchange, force: Bool) async {
        let offer: DeviceOffer? = Self.publishesIndex ? DeviceOffer(
            revision: deviceRevision, bookmarks: localBookmarks, history: safariItems,
            shortcuts: activeShortcuts.sharedEntries
        ) : nil
        let settings = deviceOptions
        let shared = usage.translatingShortcuts(shortcutAliases)
        let update = await exchange.refresh(offer: offer, options: settings, usage: shared, force: force, sources: enabledSharedSources)
        guard deviceExchange === exchange else { return }
        if settings == deviceOptions {
            pairing.peerSources = settings.learning ? update.peerSources : nil
            pendingLearning = settings.learning ? update.learning : nil
            if update.checkedHandoff && handoff != update.handoff {
                incomingItem = nil
                handoff = update.handoff
                resolveHandoff()
            }
        }
        if let handoff, !handoff.isCurrent() {
            self.handoff = nil
            resolveHandoff()
        }
        if let index = update.received { await installIndex(index) }
        guard deviceExchange === exchange else { return }
        guard settings == deviceOptions else { return }
        if mergePairedLearning() && isGlobalSearch { rank() }
        pairing.notice = update.notice
        if update.notice == nil { pairing.lastSync = Date() }
    }
}

private enum LauncherPage: Sendable {
    case search
    case folders(SearchItem?, [SearchItem], SearchIndex, PendingSend?, Bool)
    case send(PendingSend, [SearchItem], SearchIndex)

    var send: PendingSend? {
        switch self {
        case .search: nil
        case .folders(_, _, _, let send, _): send
        case .send(let send, _, _): send
        }
    }
}

private struct LookupResult: Sendable {
    let source: SearchSource
    var items: [SearchItem] = []
    var partial = false
    var failed = false
    var driveOffline = false

    static func search(
        _ source: SearchSource,
        operation: () async throws -> ([SearchItem], Bool)
    ) async -> Self {
        do {
            let (items, partial) = try await operation()
            return Self(source: source, items: items, partial: partial)
        } catch is CancellationError {
            return Self(source: source)
        } catch GoogleOAuth.Failure.connection where source == .drive {
            return Self(source: source, driveOffline: true)
        } catch let error as URLError where source == .drive &&
            (error.code == .notConnectedToInternet || error.code == .networkConnectionLost) {
            return Self(source: source, driveOffline: true)
        } catch {
            return Self(source: source, failed: true)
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
    let payload: HandoffPayload?
    let query: String
    let source: SearchSource?
    let fullText: Bool
    let choices: [SendChoice]
    let batch: [SearchItem]
    let step: String?
    let actions: [String: SendChoice.Action]
    var liveDriveOwner: String?
    var canMove = false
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

    init(input: ActionInput, payload: HandoffPayload?, query: String, source: SearchSource?,
         fullText: Bool, choices: [SendChoice], step: String? = nil, batch: [SearchItem] = []) {
        self.batch = batch
        self.input = input
        self.payload = payload
        self.query = query
        self.source = source
        self.fullText = fullText
        self.choices = choices
        self.step = step
        actions = Dictionary(choices.map { ($0.row.id, $0.action) }, uniquingKeysWith: { first, _ in first })
    }

    func acceptsFolder(_ folder: SearchItem) -> Bool {
        guard input.isFile, folder.source == .files, folder.isFolder, folder.id != origin.id else { return false }
        guard origin.isFolder else { return true }
        return !folder.id.hasPrefix(origin.id.hasSuffix(":") ? origin.id : origin.id + "/")
    }
}

enum DestinationFailure: LocalizedError {
    case unavailable, shortcut, mail, attachment
    var errorDescription: String? {
        switch self {
        case .unavailable: "This item or destination has changed. Go back and choose it again."
        case .shortcut: "Check that the shortcut is installed and accepts text."
        case .mail: "Couldn’t open a draft. Check your Mail setup or use Share."
        case .attachment: "Use Share for folders and files larger than 20 MB."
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

enum KeylineExamples {
    static let browseRoot = sample("browse", "Example files", "Demo", "folder")

    static let items: [SearchItem] = [
        sample("thtz", "THTZ — Thoughts", "Personal · Google Doc", "doc.text"),
        sample("strategy", "Research Strategy", "Work · Google Slides", "rectangle.on.rectangle"),
        sample("solar", "Solar Roof Estimates", "Home · Google Sheet", "tablecells"),
        sample("roadmap", "Microgrid Deployment Roadmap", "Work · Google Doc", "doc.text"),
        sample("budget", "Microgrid Deployment Budget", "Work · Google Sheet", "tablecells"),
        sample("retro", "Meeting Retrospective", "Work · Google Doc", "doc.text"),
        sample("reports", "Weekly Research Briefing", "Personal · Folder", "folder")
    ]

    static func children(of item: SearchItem) -> [SearchItem] {
        if item.id == browseRoot.id { return items }
        return [
            sample("research-notes", "Research Briefing Notes", "Demo · Google Doc", "doc.text"),
            sample("research-links", "Reading List", "Demo · Google Sheet", "tablecells")
        ]
    }

    private static func sample(_ id: String, _ title: String, _ detail: String, _ icon: String) -> SearchItem {
        SearchItem(id: "example:" + id, title: title, detail: detail, url: nil, source: .sample, icon: icon)
    }
}
