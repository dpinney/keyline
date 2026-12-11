#if DEBUG && targetEnvironment(simulator) && os(iOS)
import Foundation
import QuickLook

/// Invoked only on a disposable CI simulator. It exercises the real model,
/// bookmark storage, coordinated reads and UIKit's Quick Look file support.
@MainActor
enum SimulatorSmoke {
    private struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func report(_ text: String, filename: String) {
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(filename)
        try? Data(text.utf8).write(to: url, options: .atomic)
    }

    static func run(_ model: LauncherModel) async {
        do {
            let root = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Project files", isDirectory: true)
            let nested = root.appendingPathComponent("Planning", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            let url = nested.appendingPathComponent("Aster Report.txt")
            let bytes = Data("quartzindigo".utf8)
            try bytes.write(to: url)
            for name in ["Meeting notes", "Roadmap", "Work orders"] {
                try Data(name.utf8).write(to: nested.appendingPathComponent(name + ".txt"))
            }
            await model.addFolder(root)
            if let error = model.actionError ?? model.folderWarning { throw Failure(message: error) }
            model.source = .files
            model.query = "quartzindigo"
            guard model.results.isEmpty else { throw Failure(message: "Title mode searched a body") }
            model.toggleFullText()
            try await waitUntil { !model.fullTextSearching }
            guard model.selected?.title == "Aster Report.txt" else { throw Failure(message: "Local full text") }
            model.toggleFullText()
            model.query = "ar"
            guard let row = model.keyboardSelection, row.title == "Aster Report.txt" else {
                throw Failure(message: "Initials did not find nested file")
            }
            let restored = AppleFolderSource()
            let fresh = try await restored.resolve(row.id).preparedForAccess()
            guard QLPreviewController.canPreview(fresh.fileURL as NSURL), try Data(contentsOf: fresh.fileURL) == bytes
            else { throw Failure(message: "Quick Look preparation") }
            let cached = await FolderTitleCache().load(grants: await restored.grantIDs())
            guard cached.contains(row) else { throw Failure(message: "Restored title cache") }
            model.query = "planning"
            guard model.enterFolder() else { throw Failure(message: "Could not browse") }
            try await waitUntil { !model.navigationLoading }
            guard model.results.contains(row), model.goBack(), model.query == "planning" else {
                throw Failure(message: "Folder navigation did not restore the query")
            }
            await model.addFiles([url, url])
            let pins = PinnedFiles()
            let rows = await pins.items()
            guard rows.count == 1, let pin = rows.first else { throw Failure(message: "Duplicate pin") }
            _ = try await pins.resolve(pin.id)
            await model.forget(pin)
            guard model.pinnedFiles.isEmpty, FileManager.default.fileExists(atPath: url.path) else {
                throw Failure(message: "Forgetting a pin must leave the original intact")
            }
            model.launchSearch()
            model.source = .files
            report("PASS", filename: "keyline-smoke.txt")
        } catch {
            report(error.localizedDescription, filename: "keyline-smoke.txt")
        }
    }

    static func verifyRoute(_ model: LauncherModel) {
        let pass = model.source == nil && !model.searchesFullText && model.query == "aster"
            && model.keyboardSelection?.title == "Aster Report.txt"
        report(pass ? "PASS" : "Incorrect query or Return target", filename: "keyline-route.txt")
    }

    private static func waitUntil(_ ready: () -> Bool) async throws {
        for _ in 0..<300 {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw Failure(message: "Timed out waiting for search or navigation")
    }
}
#endif
