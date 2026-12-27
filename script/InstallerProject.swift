import Foundation

// Only the two public identifiers needed to update the same app are remembered.
// Xcode handles the Apple Account, private keys and provisioning.
struct SigningChoice: Equatable {
    let team: String
    let bundle: String

    init?(_ value: String) {
        let fields = value.components(separatedBy: " ")
        guard fields.count == 2, fields[1].count <= 255,
              fields[0].range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              fields[1].range(of: #"^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$"#, options: .regularExpression) != nil,
              !value.contains(where: { $0.isNewline }) else { return nil }
        team = fields[0]
        bundle = fields[1]
    }

    var stored: String { "\(team) \(bundle)" }
}

struct InstallerProject {
    struct Issue: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    private static let revision = Bundle.main.object(forInfoDictionaryKey: "KeylineRevision") as? String ?? ""
    let root: URL
    let derived: URL
    var project: URL { root.appendingPathComponent("Keyline.xcodeproj") }

    static func local() throws -> Self {
        let fm = FileManager.default
        let support = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let caches = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return Self(root: support.appendingPathComponent("Keyline iPhone Installer/\(revision)"),
                    derived: caches.appendingPathComponent("org.pinney.keyline.iphoneinstaller/DerivedData"))
    }

    // Give Xcode a writable project outside the signed app. Preserve a team's
    // first-run Signing & Capabilities edits when the user clicks Try Again.
    func prepare(_ signing: SigningChoice?) throws {
        let fm = FileManager.default
        let projectFile = "Keyline.xcodeproj/project.pbxproj"
        let lockfile = "Keyline.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        guard !Self.revision.isEmpty, let zip = Bundle.main.url(forResource: "Project", withExtension: "zip") else {
            throw Issue("This download is incomplete. Download Keyline iPhone Installer again.")
        }
        if fm.fileExists(atPath: root.appendingPathComponent(projectFile).path) { return }
        let parent = root.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let temporary = parent.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: temporary) }
        let extract = Process()
        extract.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        extract.arguments = ["-x", "-k", zip.path, temporary.path]
        try extract.run()
        extract.waitUntilExit()
        guard extract.terminationStatus == 0,
              [projectFile, lockfile, "Sources/KeylineApp.swift", "Configuration/Info.plist", "script/install_iphone.sh"]
                .allSatisfy({ fm.fileExists(atPath: temporary.appendingPathComponent($0).path) }) else {
            throw Issue("Couldn’t unpack the iPhone project. Download the installer again.")
        }
        if let signing {
            let config = temporary.appendingPathComponent("Configuration/Local.xcconfig")
            var values = ""
            if fm.fileExists(atPath: config.path) { values = try String(contentsOf: config, encoding: .utf8) }
            values += "\nDEVELOPMENT_TEAM = \(signing.team)\nPRODUCT_BUNDLE_IDENTIFIER = \(signing.bundle)\n"
            try values.write(to: config, atomically: true, encoding: .utf8)
        }
        try fm.moveItem(at: temporary, to: root)
    }

    // This runs on a worker queue. Never ask Keyline itself for access to
    // Xcode, the keychain or the user's development tools.
    func install(receive: (String) -> Void) throws -> Int32 {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/bash")
        task.arguments = [root.appendingPathComponent("script/install_iphone.sh").path]
        task.currentDirectoryURL = root
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        environment["KEYLINE_INSTALLER_GUI"] = "1"
        environment["KEYLINE_DERIVED_DATA"] = derived.path
        task.environment = environment
        let pipe = Pipe()
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = pipe.fileHandleForWriting
        task.standardError = pipe.fileHandleForWriting
        try task.run()
        pipe.fileHandleForWriting.closeFile()
        var remainder = Data()
        while true {
            let bytes = pipe.fileHandleForReading.availableData
            if bytes.isEmpty { break }
            remainder.append(bytes)
            while let end = remainder.firstIndex(of: 10) {
                receive(String(decoding: remainder[..<end], as: UTF8.self))
                remainder.removeSubrange(...end)
            }
        }
        if !remainder.isEmpty { receive(String(decoding: remainder, as: UTF8.self)) }
        task.waitUntilExit()
        return task.terminationStatus
    }

    // Run from the unpacked installer on CI. The disposable project uses a
    // fixture command so this cannot provision a team or contact a device.
    static func selfTest() throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("Installer check \(UUID().uuidString)")
        defer { try? fm.removeItem(at: temp) }
        let work = Self(root: temp.appendingPathComponent("Project"), derived: temp.appendingPathComponent("Cache"))
        guard let choice = SigningChoice("TEAM123456 org.example.keyline"),
              SigningChoice("TEAM123456 org.example.keyline\nOTHER_SETTING=1") == nil else {
            throw Issue("Signing metadata validation failed")
        }
        try work.prepare(choice)
        try work.prepare(nil)
        let config = try String(contentsOf: work.root.appendingPathComponent("Configuration/Local.xcconfig"), encoding: .utf8)
        guard config.contains("DEVELOPMENT_TEAM = TEAM123456\nPRODUCT_BUNDLE_IDENTIFIER = org.example.keyline\n") else {
            throw Issue("Signing choices did not survive a retry")
        }
        let mock = """
        set -eu
        [[ "$KEYLINE_INSTALLER_GUI" == 1 && "$KEYLINE_DERIVED_DATA" == *"/Cache" ]]
        echo 'Keyline step: Finding your iPhone'
        printf 'Keyline: No test phone' >&2
        exit 7
        """
        try mock.write(to: work.root.appendingPathComponent("script/install_iphone.sh"), atomically: true, encoding: .utf8)
        var lines = [String]()
        let code = try work.install { lines.append($0) }
        guard code == 7, lines == ["Keyline step: Finding your iPhone", "Keyline: No test phone"] else {
            throw Issue("Installer process test failed")
        }
        print("Verified project extraction, signing choices, retry, progress and failure reporting.")
    }
}
