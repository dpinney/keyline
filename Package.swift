// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "KeylineCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    targets: [
        .target(
            name: "KeylineCore",
            path: "Sources",
            exclude: [
                "AppleSources.swift", "ContactSource.swift", "ReminderSource.swift", "GoogleAuth.swift",
                "SharedSourceSettings.swift", "GoogleDriveSettings.swift", "FastmailSettings.swift",
                "FastmailModel.swift", "KeylineApp.swift", "LauncherModel.swift", "LauncherView.swift",
                "LauncherSearchField.swift", "LauncherSettings.swift", "MacHotKey.swift",
                "ActionPalette.swift", "PastePreferences.swift",
                "ClipboardView.swift", "ClipboardAccess.swift", "ClipSync.swift", "QuickClips.swift",
                "PlanEditor.swift", "PlatformHandoff.swift", "SimulatorSmoke.swift",
            ]
        ),
        .testTarget(name: "KeylineCoreTests", dependencies: ["KeylineCore"]),
    ]
)
