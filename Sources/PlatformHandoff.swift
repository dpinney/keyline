import Foundation

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
import MessageUI
import UniformTypeIdentifiers
#endif

struct HandoffPayload: Sendable {
    let url: URL
    let rootURL: URL?

    fileprivate var isSupported: Bool {
        url.isFileURL || url.isWebLink
    }

}

struct HandoffApplication: Identifiable, Hashable, Sendable {
    let url: URL
    let name: String
    var id: URL { url }
}

@MainActor
enum PlatformHandoff {
    static func applications(for payload: HandoffPayload) -> [HandoffApplication] {
        #if os(macOS)
        guard payload.isSupported else { return [] }
        let access = HandoffAccess(root: payload.rootURL)
        defer { withExtendedLifetime(access) {} }
        return NSWorkspace.shared.urlsForApplications(toOpen: payload.url).compactMap { url in
            guard url.standardizedFileURL != Bundle.main.bundleURL.standardizedFileURL else { return nil }
            let name = Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
                ?? url.deletingPathExtension().lastPathComponent
            return HandoffApplication(url: url, name: name)
        }
        #else
        return []
        #endif
    }

    static func openInDefaultApp(_ payload: HandoffPayload) async throws {
        let access = try sharedAccess(for: payload, allowingMailMessage: true)
        #if os(macOS)
        defer { withExtendedLifetime(access) {} }
        _ = try await NSWorkspace.shared.open(payload.url, configuration: .init())
        #else
        guard payload.url.isFileURL else {
            guard await UIApplication.shared.open(payload.url) else { throw HandoffError.linkOpenFailed }
            return
        }
        let (_, view) = try presentationContext()
        guard documentOpenSession == nil else { throw HandoffError.openInProgress }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let session = DocumentOpenSession(url: payload.url, access: access) { result in
                documentOpenSession = nil
                continuation.resume(with: result)
            }
            documentOpenSession = session
            session.show(in: view)
        }
        #endif
    }

    #if os(macOS)
    static func openSpotlightFile(_ payload: HandoffPayload) async throws {
        guard payload.url.isFileURL else { throw HandoffError.unavailableItem }
        let access = HandoffAccess(root: payload.rootURL)
        defer { withExtendedLifetime(access) {} }
        _ = try await NSWorkspace.shared.open(payload.url, configuration: .init())
    }
    #endif

    static func openAppleApp(_ source: SearchSource) async throws {
        #if os(macOS)
        let bundleID: String
        switch source {
        case .calendar: bundleID = "com.apple.iCal"
        case .contacts: bundleID = "com.apple.AddressBook"
        case .reminders: bundleID = "com.apple.reminders"
        case .mail: bundleID = "com.apple.mail"
        default: throw HandoffError.unavailableItem
        }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            throw HandoffError.applicationUnavailable(source.title)
        }
        _ = try await NSWorkspace.shared.openApplication(at: app, configuration: .init())
        #else
        throw HandoffError.recordOpenUnavailable(source.title)
        #endif
    }

    static func open(_ payload: HandoffPayload, with application: HandoffApplication) async throws {
        #if os(macOS)
        let access = try sharedAccess(for: payload)
        defer { withExtendedLifetime(access) {} }
        _ = try await NSWorkspace.shared.open(
            [payload.url], withApplicationAt: application.url, configuration: .init()
        )
        #else
        throw HandoffError.useShareSheet
        #endif
    }

    static func copyText(_ value: String) throws {
        #if os(macOS)
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        guard clipboard.setString(value, forType: .string) else {
            throw HandoffError.clipboardUnavailable
        }
        #else
        UIPasteboard.general.string = value
        #endif
    }

    static func share(
        _ payload: HandoffPayload,
        onSuccess: @escaping () -> Void,
        onFailure: @escaping (Error) -> Void = { _ in }
    ) throws {
        try presentShare([payload.url], access: [sharedAccess(for: payload)], onSuccess: onSuccess, onFailure: onFailure)
    }

    static func shareText(_ text: String, onSuccess: @escaping () -> Void, onFailure: @escaping (Error) -> Void) throws {
        try presentShare([text], access: [], onSuccess: onSuccess, onFailure: onFailure)
    }

    static func shareFiles(_ files: [HandoffPayload], onSuccess: @escaping () -> Void,
                           onFailure: @escaping (Error) -> Void) throws {
        guard !files.isEmpty else { throw HandoffError.unavailableItem }
        try presentShare(files.map(\.url), access: files.map { try sharedAccess(for: $0) },
                         onSuccess: onSuccess, onFailure: onFailure)
    }

    private static func presentShare(_ value: [Any], access: [HandoffAccess], onSuccess: @escaping () -> Void,
                                     onFailure: @escaping (Error) -> Void) throws {
        #if os(macOS)
        guard let view = (NSApp.keyWindow ?? NSApp.mainWindow)?.contentView else {
            throw HandoffError.noWindow
        }
        guard shareSession == nil else { throw HandoffError.shareInProgress }
        let session = MacShareSession(value: value, access: access) { error in
            shareSession = nil
            if error == nil { onSuccess() }
            if let error, (error as NSError).code != NSUserCancelledError {
                onFailure(error)
            }
        }
        shareSession = session
        session.show(in: view)
        #else
        let (presenter, view) = try presentationContext()
        let activity = UIActivityViewController(activityItems: value, applicationActivities: nil)
        if let popover = activity.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        activity.completionWithItemsHandler = { [access] _, completed, _, error in
            withExtendedLifetime(access) {}
            if completed && error == nil { Task { @MainActor in onSuccess() } }
            if let error, (error as NSError).code != NSUserCancelledError {
                Task { @MainActor in onFailure(error) }
            }
        }
        presenter.present(activity, animated: true)
        #endif
    }

    nonisolated static func attachmentSize(_ file: AppleFolderFile) async -> Int? {
        let access = HandoffAccess(root: file.rootURL)
        defer { withExtendedLifetime(access) {} }
        guard let info = try? file.fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true else { return nil }
        return info.fileSize
    }

    static func canCompose(_ input: ActionInput, file: AppleFolderFile?) async -> Bool {
        guard input.canEmail else { return false }
        if input.canAttach {
            guard let file, mailSession == nil else { return false }
            #if os(iOS)
            guard MFMailComposeViewController.canSendMail() else { return false }
            // Metadata only. Download bytes only after choosing a draft.
            return await Task.detached(priority: .userInitiated) {
                let access = file.rootURL.startAccessingSecurityScopedResource()
                defer { if access { file.rootURL.stopAccessingSecurityScopedResource() } }
                guard file.contains(file.fileURL),
                      let info = try? file.fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                      info.isRegularFile == true, let size = info.fileSize else { return false }
                return size <= ActionInput.attachmentLimit
            }.value
            #else
            let access = HandoffAccess(root: file.rootURL)
            defer { withExtendedLifetime(access) {} }
            return NSSharingService(named: .composeEmail)?.canPerform(withItems: [file.fileURL]) == true
            #endif
        }
        guard let url = input.draftURL(to: nil) else { return false }
        #if os(iOS)
        return UIApplication.shared.canOpenURL(url)
        #else
        return NSWorkspace.shared.urlForApplication(toOpen: url) != nil
        #endif
    }

    // All platforms present an editable system draft. Keyline never sends it.
    private static var mailSession: MailSession?

    static func compose(_ input: ActionInput, to recipient: String?, blank: Bool,
                        attachments: [HandoffPayload], onSuccess: @escaping () -> Void,
                        onFailure: @escaping (Error) -> Void) async throws {
        guard recipient.map(ActionInput.validAddress) ?? true else { throw DestinationFailure.mail }
        guard !attachments.isEmpty else {
            guard let draft = input.draftURL(to: recipient, blank: blank),
                  await ApplicationSource.openURL(draft) else { throw DestinationFailure.mail }
            // For an external mail app, opening the editable draft is the handoff.
            onSuccess()
            return
        }
        guard mailSession == nil, attachments.allSatisfy({ $0.url.isFileURL }) else { throw DestinationFailure.mail }
        let access = try attachments.map { try sharedAccess(for: $0) }
        let files = attachments.map(\.url)
        let finish: (Error?) -> Void = { error in
            mailSession = nil
            if error == nil { onSuccess() }
            if let error, (error as NSError).code != NSUserCancelledError { onFailure(error) }
        }
        #if os(macOS)
        guard let service = NSSharingService(named: .composeEmail),
              service.canPerform(withItems: files) else { throw DestinationFailure.mail }
        let session = MailSession(service: service, access: access, finish: finish)
        mailSession = session
        service.subject = files.count == 1 ? input.title : "\(files.count) files"
        if let recipient { service.recipients = [recipient] }
        service.delegate = session
        service.perform(withItems: files)
        #else
        guard MFMailComposeViewController.canSendMail() else { throw DestinationFailure.mail }
        defer { withExtendedLifetime(access) {} }
        let data = try await Task.detached(priority: .userInitiated) {
            var remaining = ActionInput.attachmentLimit
            return try files.map { file -> Data in
                try Task.checkCancellation()
                let info = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard info.isRegularFile == true, let size = info.fileSize, size <= remaining else {
                    throw DestinationFailure.attachment
                }
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                let bytes = try handle.read(upToCount: size + 1) ?? Data()
                guard bytes.count == size else { throw DestinationFailure.attachment }
                remaining -= size
                return bytes
            }
        }.value
        try Task.checkCancellation()
        let (presenter, _) = try presentationContext()
        guard mailSession == nil else { throw DestinationFailure.mail }
        let controller = MFMailComposeViewController()
        let session = MailSession(finish: finish)
        mailSession = session
        controller.mailComposeDelegate = session
        controller.setSubject(files.count == 1 ? input.title : "\(files.count) files")
        if let recipient { controller.setToRecipients([recipient]) }
        for (file, bytes) in zip(files, data) {
            let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
            controller.addAttachmentData(bytes, mimeType: mime, fileName: file.lastPathComponent)
        }
        presenter.present(controller, animated: true)
        #endif
    }

    private static func sharedAccess(
        for payload: HandoffPayload, allowingMailMessage: Bool = false
    ) throws -> HandoffAccess {
        guard payload.isSupported || (allowingMailMessage && MailMessageLink.isValid(payload.url)) else {
            throw HandoffError.unavailableItem
        }
        let access = HandoffAccess(root: payload.rootURL)
        if payload.url.isFileURL, !FileManager.default.isReadableFile(atPath: payload.url.path) {
            throw HandoffError.unavailableItem
        }
        return access
    }

    #if os(macOS)
    private static var shareSession: MacShareSession?
    #else
    private static var documentOpenSession: DocumentOpenSession?

    private static func presentationContext() throws -> (UIViewController, UIView) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let windows = scenes.filter { $0.activationState == .foregroundActive }.flatMap(\.windows)
        var presenter = windows.first(where: \.isKeyWindow)?.rootViewController
        while let next = presenter?.presentedViewController, !next.isBeingDismissed {
            presenter = next
        }
        guard let presenter, let view = presenter.viewIfLoaded, view.window != nil else {
            throw HandoffError.noWindow
        }
        guard !(presenter is UIActivityViewController) else { throw HandoffError.shareInProgress }
        return (presenter, view)
    }
    #endif
}

private enum HandoffError: LocalizedError {
    case unavailableItem
    case noWindow
    case clipboardUnavailable
    case shareInProgress
    case useShareSheet
    case openInProgress
    case noDocumentHandler
    case linkOpenFailed
    case applicationUnavailable(String)
    case recordOpenUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .unavailableItem: "The selected item is no longer available."
        case .noWindow: "Open the Keyline window to complete this action."
        case .clipboardUnavailable: "The system clipboard is unavailable."
        case .shareInProgress: "Finish the current share first."
        case .useShareSheet: "Use the share sheet to send this item to an app."
        case .openInProgress: "Finish the current Open In menu first."
        case .noDocumentHandler: "No compatible app could open this item."
        case .linkOpenFailed: "The system could not open this link."
        case .applicationUnavailable(let name): "\(name) is unavailable on this Mac."
        case .recordOpenUnavailable(let name): "iOS does not provide a direct link to this result in \(name)."
        }
    }
}

// Each action holds the security-scoped root for as long as it needs the file.
private final class HandoffAccess {
    private let root: URL?

    init(root: URL?) {
        self.root = root?.startAccessingSecurityScopedResource() == true ? root : nil
    }

    deinit {
        root?.stopAccessingSecurityScopedResource()
    }
}

#if os(macOS)
@MainActor
private final class MacShareSession: NSObject, NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    private let access: [HandoffAccess]
    private let picker: NSSharingServicePicker
    private var finish: ((Error?) -> Void)?

    init(value: [Any], access: [HandoffAccess], finish: @escaping (Error?) -> Void) {
        self.access = access
        self.finish = finish
        picker = NSSharingServicePicker(items: value)
        super.init()
        picker.delegate = self
    }

    func show(in view: NSView) {
        let bounds = view.bounds
        let anchor = NSRect(x: bounds.midX - 12, y: bounds.midY, width: 24, height: 1)
        picker.show(relativeTo: anchor, of: view, preferredEdge: .minY)
    }

    nonisolated func sharingServicePicker(_ sharingServicePicker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        guard service == nil else { return }
        Task { @MainActor [weak self] in
            self?.complete(CocoaError(.userCancelled))
        }
    }

    nonisolated func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker,
        delegateFor sharingService: NSSharingService
    ) -> (any NSSharingServiceDelegate)? {
        self
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) {
        complete(nil)
    }

    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
        complete(error)
    }

    private func complete(_ error: Error?) {
        let callback = finish
        finish = nil
        callback?(error)
    }
}
#elseif os(iOS)
@MainActor
private final class DocumentOpenSession: NSObject, UIDocumentInteractionControllerDelegate {
    private let access: HandoffAccess
    private let controller: UIDocumentInteractionController
    private var finish: ((Result<Void, Error>) -> Void)?
    private var isSending = false

    init(url: URL, access: HandoffAccess, finish: @escaping (Result<Void, Error>) -> Void) {
        self.access = access
        self.finish = finish
        controller = UIDocumentInteractionController(url: url)
        super.init()
        controller.delegate = self
    }

    func show(in view: UIView) {
        let bounds = view.bounds
        let anchor = CGRect(x: bounds.midX, y: bounds.midY, width: 1, height: 1)
        if !controller.presentOpenInMenu(from: anchor, in: view, animated: true) {
            complete(.failure(HandoffError.noDocumentHandler))
        }
    }

    nonisolated func documentInteractionController(
        _ controller: UIDocumentInteractionController,
        willBeginSendingToApplication application: String?
    ) {
        MainActor.assumeIsolated {
            isSending = true
        }
    }

    nonisolated func documentInteractionController(
        _ controller: UIDocumentInteractionController,
        didEndSendingToApplication application: String?
    ) {
        Task { @MainActor [weak self] in
            self?.complete(.success(()))
        }
    }

    nonisolated func documentInteractionControllerDidDismissOpenInMenu(_ controller: UIDocumentInteractionController) {
        // A selection also dismisses the menu. Let its send callback run before treating it as cancellation.
        Task { @MainActor [weak self] in
            guard let self, !self.isSending else { return }
            self.complete(.failure(CancellationError()))
        }
    }

    private func complete(_ result: Result<Void, Error>) {
        let callback = finish
        finish = nil
        callback?(result)
    }
}
#endif

#if os(macOS)
@MainActor
private final class MailSession: NSObject, NSSharingServiceDelegate {
    private let service: NSSharingService
    private let access: [HandoffAccess]
    private let finish: (Error?) -> Void

    init(service: NSSharingService, access: [HandoffAccess], finish: @escaping (Error?) -> Void) {
        self.service = service
        self.access = access
        self.finish = finish
    }

    func sharingService(_ sharingService: NSSharingService, didShareItems items: [Any]) { finish(nil) }
    func sharingService(_ sharingService: NSSharingService, didFailToShareItems items: [Any], error: any Error) {
        finish(error)
    }
}
#else
@MainActor
private final class MailSession: NSObject, MFMailComposeViewControllerDelegate {
    private let finish: (Error?) -> Void
    init(finish: @escaping (Error?) -> Void) { self.finish = finish }
    func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult,
                               error: Error?) {
        let failure: Error?
        switch result {
        case .sent, .saved: failure = nil
        case .cancelled: failure = CocoaError(.userCancelled)
        case .failed: failure = error ?? DestinationFailure.mail
        @unknown default: failure = DestinationFailure.mail
        }
        controller.dismiss(animated: true) { self.finish(failure) }
    }
}
#endif
