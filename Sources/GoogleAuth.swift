import Foundation
@preconcurrency import GoogleSignIn

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

@MainActor
final class GoogleAuth {
    struct Account: Equatable, Sendable {
        let id: String
        let email: String?
    }

    private static let driveScope = "https://www.googleapis.com/auth/drive.metadata.readonly"

    // Check the callback scheme before invoking the SDK. It treats incomplete
    // application configuration as a programmer error during interactive sign-in.
    let isConfigured: Bool

    init(bundle: Bundle = .main) {
        let clientID = bundle.object(forInfoDictionaryKey: "GIDClientID") as? String ?? ""
        let reversedClientID = clientID.split(separator: ".").reversed().joined(separator: ".")
        let urlTypes = bundle.object(forInfoDictionaryKey: "CFBundleURLTypes") as? [[String: Any]] ?? []
        let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        isConfigured = clientID.hasSuffix(".apps.googleusercontent.com") && schemes.contains(reversedClientID)
    }

    var hasSavedSignIn: Bool {
        isConfigured && GIDSignIn.sharedInstance.hasPreviousSignIn()
    }

    var account: Account? {
        guard isConfigured, let user = GIDSignIn.sharedInstance.currentUser else { return nil }
        return try? authorizedAccount(from: user)
    }

    func restore() async throws -> Account? {
        if let account { return account }
        guard hasSavedSignIn else { return nil }
        do {
            let user = try await GIDSignIn.sharedInstance.restorePreviousSignIn()
            try Task.checkCancellation()
            return try authorizedAccount(from: user)
        } catch let error as GIDSignInError where error.code == .hasNoAuthInKeychain {
            return nil
        }
    }

    func signIn() async throws -> Account {
        guard isConfigured else { throw AuthError.configurationMissing }
        let signIn = GIDSignIn.sharedInstance
        let result: GIDSignInResult
        do {
            #if os(macOS)
            guard let window = NSApp.keyWindow ?? NSApp.mainWindow else { throw AuthError.noWindow }
            result = try await signIn.signIn(withPresenting: window, hint: nil, additionalScopes: [Self.driveScope])
            #elseif os(iOS)
            guard let controller = Self.presentingViewController else { throw AuthError.noWindow }
            result = try await signIn.signIn(withPresenting: controller, hint: nil, additionalScopes: [Self.driveScope])
            #endif
        } catch let error as GIDSignInError where error.code == .canceled {
            throw CancellationError()
        }
        try Task.checkCancellation()
        return try authorizedAccount(from: result.user)
    }

    func accessToken(expectedAccountID: String? = nil) async throws -> String {
        guard isConfigured else { throw AuthError.configurationMissing }
        try Task.checkCancellation()
        // A cold start without network can leave the SDK without a current
        // user while the on-disk catalog is usable. Retry silently on refresh,
        // and never label a different user's files with the cached owner.
        if GIDSignIn.sharedInstance.currentUser == nil {
            _ = try await restore()
        }
        try Task.checkCancellation()
        guard let user = GIDSignIn.sharedInstance.currentUser else { throw AuthError.signedOut }
        let account = try authorizedAccount(from: user)
        if let expectedAccountID, expectedAccountID != account.id { throw AuthError.signedOut }
        let refreshed = try await user.refreshTokensIfNeeded()
        try Task.checkCancellation()
        guard self.account?.id == account.id, refreshed.userID == account.id else { throw AuthError.signedOut }
        return refreshed.accessToken.tokenString
    }

    func signOut() {
        guard isConfigured else { return }
        GIDSignIn.sharedInstance.signOut()
    }

    static func handle(_ url: URL) -> Bool {
        GIDSignIn.sharedInstance.handle(url)
    }

    private func authorizedAccount(from user: GIDGoogleUser) throws -> Account {
        guard let id = user.userID, !id.isEmpty else { throw AuthError.accountUnavailable }
        guard user.grantedScopes?.contains(Self.driveScope) == true else { throw AuthError.drivePermissionMissing }
        return Account(id: id, email: user.profile?.email)
    }

    #if os(iOS)
    private static var presentingViewController: UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeWindows = scenes.filter { $0.activationState == .foregroundActive }.flatMap(\.windows)
        var controller = activeWindows.first(where: \.isKeyWindow)?.rootViewController
        while let presented = controller?.presentedViewController, !presented.isBeingDismissed {
            controller = presented
        }
        return controller
    }
    #endif

    private enum AuthError: LocalizedError {
        case configurationMissing
        case noWindow
        case signedOut
        case accountUnavailable
        case drivePermissionMissing

        var errorDescription: String? {
            switch self {
            case .configurationMissing:
                "Set the Google OAuth client ID and callback scheme in the Keyline Xcode project."
            case .noWindow:
                "Open the Keyline window to connect Google Drive."
            case .signedOut:
                "Connect Google Drive to refresh the index."
            case .accountUnavailable:
                "Google did not return an account ID. Try connecting again."
            case .drivePermissionMissing:
                "Connect again and allow Keyline to view Google Drive file information."
            }
        }
    }
}
