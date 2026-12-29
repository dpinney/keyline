// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "KeylineCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    dependencies: [
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.20"),
    ],
    targets: [
        .systemLibrary(name: "CSQLite", path: "System/CSQLite", pkgConfig: "sqlite3",
                       providers: [.apt(["libsqlite3-dev"])]),
        .target(
            name: "KeylineCore",
            dependencies: [
                .product(name: "ZIPFoundation", package: "zipfoundation"),
                .target(name: "CSQLite", condition: .when(platforms: [.linux])),
            ],
            path: "Sources",
            exclude: [
                "PlanEditor.swift",
                "SharedSourceSettings.swift", "GoogleDriveSettings.swift", "CustomSourceSettings.swift", "MacSourceSettings.swift",
                "FastmailModel.swift", "FastmailSettings.swift", "DeviceSyncSettings.swift",
                "PinnedFiles.swift", "SimulatorSmoke.swift", "AppleSources.swift", "ContactSource.swift", "ReminderSource.swift", "GoogleAuth.swift", "KeylineApp.swift", "LauncherModel.swift",
                "LauncherSearchField.swift", "LauncherSettings.swift", "LauncherView.swift", "MacHotKey.swift",
                "PlatformHandoff.swift", "MailSource.swift", "LocalTextSearch.swift",
            ],
            sources: [
                "SettingsCatalog.swift", "DeviceHandoff.swift",
                "Destinations.swift",
                "DestinationHistory.swift",
                "MacUpdateSchedule.swift",
                "FolderCatalog.swift", "LauncherFiles.swift", "GoogleClient.swift", "GoogleOAuth.swift", "CoreModels.swift", "SearchIndex.swift", "DriveSync.swift", "ApplicationSource.swift", "ShortcutCatalog.swift",
                "FastmailSource.swift", "RecordHandoff.swift", "SyncFolder.swift", "DeviceExchange.swift",
                "IMAPProtocol.swift", "AppleMailSource.swift", "AppleMailMessage.swift",
                "SafariExport.swift", "SafariBookmarkSource.swift", "SafariBookmarkPlist.swift", "SafariBookmarkHTML.swift",
                "SafariHistorySource.swift", "SafariLiveHistorySource.swift", "SpotlightFileSearch.swift",
            ]
        ),
        .testTarget(name: "KeylineCoreTests", dependencies: [
            "KeylineCore",
            .product(name: "ZIPFoundation", package: "zipfoundation"),
            .target(name: "CSQLite", condition: .when(platforms: [.linux])),
        ]),
    ]
)
