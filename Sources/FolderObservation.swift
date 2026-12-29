import Foundation
import Darwin

/// Monitor only URLs resolved from grants. The provider can deliver changes
/// below a folder via coordination. A single event-only descriptor per root
/// also catches direct, uncoordinated file creation/removal in that directory.
@MainActor
final class FolderObservation {
    enum Kind: Hashable, Sendable { case folders, pins }
    typealias Callback = @MainActor @Sendable (Kind) -> Void

    private var urls: [Kind: [URL]] = [:]
    private var groups: [Kind: [URL: Registration]] = [:]
    private let changed: Callback
    private(set) var active = true

    init(changed: @escaping Callback) {
        self.changed = changed
    }

    func replace(_ values: [URL], for kind: Kind) {
        urls[kind] = values
        if active { update(kind) }
    }

    func setActive(_ value: Bool) {
        guard active != value else { return }
        active = value
        // iOS must not suspend a process that holds file presenters.
        guard value else {
            groups.removeAll()
            return
        }
        for kind in Array(urls.keys) { update(kind) }
    }

    private func update(_ kind: Kind) {
        let wanted = Set(urls[kind] ?? [])
        var current = (groups[kind] ?? [:]).filter { wanted.contains($0.key) && !$0.value.presenter.moved }
        for url in wanted where current[url] == nil {
            current[url] = Registration(url: url, directory: kind == .folders) { [weak self] in
                Task { @MainActor in
                    guard let self, self.active, self.groups[kind]?[url] != nil else { return }
                    self.changed(kind)
                }
            }
        }
        groups[kind] = current
    }
}

private final class Registration {
    let presenter: ChangePresenter
    private let root: URL
    private let scoped: Bool
    private var events: DispatchSourceFileSystemObject?

    init(url: URL, directory: Bool, changed: @escaping @Sendable () -> Void) {
        root = url
        scoped = url.startAccessingSecurityScopedResource()
        presenter = ChangePresenter(url, changed: changed)
        NSFileCoordinator.addFilePresenter(presenter)
        // Never open a pinned document to observe it. It may be cloud-only.
        guard directory else { return }
        let fd = open(url.path, O_EVTONLY | O_DIRECTORY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .delete, .rename, .revoke],
            queue: .global(qos: .utility))
        source.setEventHandler(handler: changed)
        source.setCancelHandler { close(fd) }
        events = source
        source.resume()
    }

    deinit {
        NSFileCoordinator.removeFilePresenter(presenter)
        events?.cancel()
        if scoped { root.stopAccessingSecurityScopedResource() }
    }
}

private final class ChangePresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "org.pinney.keyline.file-changes"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .utility
        return queue
    }()
    private let lock = NSLock()
    private let originalURL: URL
    private var currentURL: URL
    private let changed: @Sendable () -> Void

    init(_ url: URL, changed: @escaping @Sendable () -> Void) {
        originalURL = url
        currentURL = url
        self.changed = changed
    }

    var presentedItemURL: URL? { lock.withLock { currentURL } }
    var moved: Bool { lock.withLock { originalURL != currentURL } }
    var presentedItemOperationQueue: OperationQueue { Self.queue }

    func presentedItemDidChange() { changed() }
    func presentedItemDidMove(to newURL: URL) {
        lock.withLock { currentURL = newURL }
        changed()
    }
    func presentedSubitemDidAppear(at url: URL) { changed() }
    func presentedSubitemDidChange(at url: URL) { changed() }
    func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) { changed() }

    func accommodatePresentedItemDeletion(completionHandler: @escaping (Error?) -> Void) {
        completionHandler(nil)
        changed()
    }

    func accommodatePresentedSubitemDeletion(at url: URL, completionHandler: @escaping (Error?) -> Void) {
        completionHandler(nil)
        changed()
    }
}
