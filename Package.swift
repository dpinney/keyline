// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "KeylineCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    dependencies: [
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.20"),
    ],
    targets: [
        .target(
            name: "KeylineCore",
            dependencies: [.product(name: "ZIPFoundation", package: "zipfoundation")],
            path: "Sources",
            exclude: [
                "AppleSources.swift", "ContactSource.swift", "ReminderSource.swift", "GoogleAuth.swift", "KeylineApp.swift", "LauncherModel.swift",
                "LauncherSearchField.swift", "LauncherSettings.swift", "LauncherView.swift", "MacHotKey.swift",
                "PlatformHandoff.swift", "MailSource.swift",
            ],
            sources: [
                "CoreModels.swift", "SearchIndex.swift", "DriveSync.swift", "ApplicationSource.swift",
                "IMAPProtocol.swift", "SafariHistorySource.swift",
            ]
        ),
        .testTarget(name: "KeylineCoreTests", dependencies: ["KeylineCore"]),
    ]
)
