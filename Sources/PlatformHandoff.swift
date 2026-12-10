import Foundation

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct HandoffPayload: Sendable {
    let url: URL
    let rootURL: URL?

    fileprivate var isSupported: Bool {
        url.isFileURL || ["https", "http"].contains(url.scheme?.lowercased() ?? "")
    }

    fileprivate var reference: String {
        url.isFileURL ? url.path : url.absoluteString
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

    static func copyReference(_ payload: HandoffPayload) throws {
        guard payload.isSupported else { throw HandoffError.unavailableItem }
        #if os(macOS)
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        guard clipboard.setString(payload.reference, forType: .string) else {
            throw HandoffError.clipboardUnavailable
        }
        #else
        UIPasteboard.general.string = payload.reference
        #endif
    }

    static func share(
        _ payload: HandoffPayload,
        onFailure: @escaping (Error) -> Void = { _ in }
    ) throws {
        let access = try sharedAccess(for: payload)
        #if os(macOS)
        guard let view = (NSApp.keyWindow ?? NSApp.mainWindow)?.contentView else {
            throw HandoffError.noWindow
        }
        guard shareSession == nil else { throw HandoffError.shareInProgress }
        let session = MacShareSession(payload: payload, access: access) { error in
            shareSession = nil
            if let error, (error as NSError).code != NSUserCancelledError {
                onFailure(error)
            }
        }
        shareSession = session
        session.show(in: view)
        #else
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
        let activity = UIActivityViewController(activityItems: [payload.url], applicationActivities: nil)
        if let popover = activity.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            popover.permittedArrowDirections = []
        }
        activity.completionWithItemsHandler = { [access] _, _, _, error in
            withExtendedLifetime(access) {}
            if let error, (error as NSError).code != NSUserCancelledError {
                Task { @MainActor in onFailure(error) }
            }
        }
        presenter.present(activity, animated: true)
        #endif
    }

    private static func sharedAccess(for payload: HandoffPayload) throws -> HandoffAccess {
        guard payload.isSupported else { throw HandoffError.unavailableItem }
        let access = HandoffAccess(root: payload.rootURL)
        if payload.url.isFileURL, !FileManager.default.isReadableFile(atPath: payload.url.path) {
            throw HandoffError.unavailableItem
        }
        return access
    }

    #if os(macOS)
    private static var shareSession: MacShareSession?
    #endif
}

private enum HandoffError: LocalizedError {
    case unavailableItem
    case noWindow
    case clipboardUnavailable
    case shareInProgress
    case useShareSheet

    var errorDescription: String? {
        switch self {
        case .unavailableItem: "The selected item is no longer available."
        case .noWindow: "Open the Keyline window to share this item."
        case .clipboardUnavailable: "The system clipboard is unavailable."
        case .shareInProgress: "Finish the current share first."
        case .useShareSheet: "Use the share sheet to send this item to an app."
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
    private let access: HandoffAccess
    private let picker: NSSharingServicePicker
    private var finish: ((Error?) -> Void)?

    init(payload: HandoffPayload, access: HandoffAccess, finish: @escaping (Error?) -> Void) {
        self.access = access
        self.finish = finish
        picker = NSSharingServicePicker(items: [payload.url])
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
            self?.complete(nil)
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
#endif
