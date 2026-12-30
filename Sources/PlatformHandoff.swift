import Foundation

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

@MainActor
enum PlatformHandoff {
    static func open(_ url: URL) async throws {
        guard url.scheme?.lowercased() == "https", url.isWebLink, url.user == nil, url.password == nil,
              await openURL(url) else { throw HandoffError.linkOpenFailed }
    }

    private static func openURL(_ url: URL) async -> Bool {
        #if os(macOS)
        return NSWorkspace.shared.open(url)
        #else
        return await UIApplication.shared.open(url)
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

    static func share(_ input: ActionInput, onSuccess: @escaping () -> Void,
                      onFailure: @escaping (Error) -> Void) throws {
        let value: [Any]
        if let url = input.link { value = [url] }
        else { value = [input.title] }
        #if os(macOS)
        guard let view = (NSApp.keyWindow ?? NSApp.mainWindow)?.contentView else {
            throw HandoffError.noWindow
        }
        guard shareSession == nil else { throw HandoffError.shareInProgress }
        let session = MacShareSession(value: value) { error in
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
        activity.completionWithItemsHandler = { _, completed, _, error in
            if completed && error == nil { Task { @MainActor in onSuccess() } }
            if let error, (error as NSError).code != NSUserCancelledError {
                Task { @MainActor in onFailure(error) }
            }
        }
        presenter.present(activity, animated: true)
        #endif
    }

    static func canCompose(_ input: ActionInput) -> Bool {
        guard let url = input.draftURL(to: nil) else { return false }
        #if os(iOS)
        return UIApplication.shared.canOpenURL(url)
        #else
        return NSWorkspace.shared.urlForApplication(toOpen: url) != nil
        #endif
    }

    // All platforms present an editable system draft. Keyline never sends it.
    static func compose(_ input: ActionInput, to recipient: String?, blank: Bool,
                        onSuccess: @escaping () -> Void) async throws {
        guard let draft = input.draftURL(to: recipient, blank: blank),
              await openURL(draft) else { throw DestinationFailure.mail }
        onSuccess()
    }

    #if os(macOS)
    private static var shareSession: MacShareSession?
    #else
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
    case noWindow
    case clipboardUnavailable
    case shareInProgress
    case linkOpenFailed

    var errorDescription: String? {
        switch self {
        case .noWindow: "Open the Keyline window to complete this action."
        case .clipboardUnavailable: "The system clipboard is unavailable."
        case .shareInProgress: "Finish the current share first."
        case .linkOpenFailed: "The system could not open this link."
        }
    }
}

#if os(macOS)
@MainActor
private final class MacShareSession: NSObject, NSSharingServicePickerDelegate, NSSharingServiceDelegate {
    private let picker: NSSharingServicePicker
    private var finish: ((Error?) -> Void)?

    init(value: [Any], finish: @escaping (Error?) -> Void) {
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
#endif
