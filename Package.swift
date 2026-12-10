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
                "AppleSources.swift", "ContactSource.swift", "ReminderSource.swift", "GoogleAuth.swift", "KeylineApp.swift", "LauncherModel.swift",
                "LauncherSearchField.swift", "LauncherSettings.swift", "LauncherView.swift", "MacHotKey.swift",
                "PlatformHandoff.swift",
            ],
            sources: ["CoreModels.swift", "SearchIndex.swift", "DriveSync.swift", "ApplicationSource.swift"]
        ),
        .testTarget(name: "KeylineCoreTests", dependencies: ["KeylineCore"]),
    ]
)
