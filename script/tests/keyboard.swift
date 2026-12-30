import AppKit
import Carbon.HIToolbox
import SwiftUI

// Include the late-match ranking check on macOS with
// swiftc -parse-as-library -D KEYLINE_RANKING_TESTS Sources/CoreModels.swift Sources/SearchIndex.swift \
//     Sources/LauncherSearchField.swift script/tests/keyboard.swift -o /tmp/KeylineKeyboard
// /tmp/KeylineKeyboard
// Exercise the real search field and its field editor in an isolated process.
// These events go only to this window and need no accessibility permission.
@main
struct KeyboardTest {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()

        var query = "monthly"
        var previews = 0
        var opens = 0
        let search = LauncherSearchField(
            text: Binding(get: { query }, set: { query = $0 }),
            focusRequest: 0, submit: { opens += 1 }, move: { _ in },
            escape: {}, tab: { false }, enterFolder: { false }, leaveFolder: { false },
            cancelSend: { false }, preview: { previews += 1 }
        )
        let delegate = search.makeCoordinator()
        let frame = NSRect(x: 0, y: 0, width: 420, height: 42)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let field = LauncherSearchField.SearchTextField(frame: frame)
        field.delegate = delegate
        field.preview = search.preview
        field.stringValue = query
        field.cell?.usesSingleLineMode = true
        window.contentView = field
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(field)
        defer {
            field.removePreviewMonitor()
            window.orderOut(nil)
            withExtendedLifetime(delegate) {}
        }
        guard let editor = field.currentEditor() as? NSTextView else { fatalError("No field editor") }
        editor.setSelectedRange(NSRange(location: query.utf16.count, length: 0))

        @MainActor func send(_ code: Int, _ characters: String, _ flags: NSEvent.ModifierFlags = [],
                             repeated: Bool = false) {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                                        timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil,
                                        characters: characters, charactersIgnoringModifiers: characters,
                                        isARepeat: repeated, keyCode: UInt16(code))!
            app.sendEvent(event)
        }

        send(kVK_Space, " ")
        send(kVK_ANSI_R, "r")
        precondition(query == "monthly r" && previews == 0 && opens == 0, "Space must type")
        send(kVK_Return, "\r", .shift)
        send(kVK_Return, "\r", .shift, repeated: true)
        precondition(previews == 1 && opens == 0, "Shift+Return should preview once")
        editor.setSelectedRange(NSRange(location: 1, length: 2))
        send(kVK_ANSI_KeypadEnter, "\u{3}", [.shift, .numericPad])
        precondition(previews == 2 && opens == 0 && query == "monthly r", "Shift+Enter changed the query")
        send(kVK_Return, "\r")
        precondition(opens == 1 && previews == 2, "Plain Return should open")

        #if KEYLINE_RANKING_TESTS
        // Capture the action target from the current results without opening a real URL.
        let budget = SearchItem(id: "drive:budget", title: "Microgrid Deployment Budget", detail: "",
                                url: URL(string: "https://example.invalid/budget"), source: .drive, icon: "doc")
        let roadmap = SearchItem(id: "drive:roadmap", title: "Microgrid Deployment Roadmap", detail: "",
                                 url: URL(string: "https://example.invalid/roadmap"), source: .drive, icon: "doc")
        let memo = SearchItem(id: "drive:memo", title: "Memo", detail: "", url: nil, source: .drive, icon: "doc")
        var ranking = LauncherRanking()
        ranking.index = SearchIndex(items: [budget, roadmap, memo])
        var rows: [SearchItem] = []
        var movedID: String?
        var previewed: [SearchItem] = []
        var opened: [SearchItem] = []

        func actionTarget() -> SearchItem {
            guard let movedID, let row = rows.first(where: { $0.id == movedID }) else {
                fatalError("Arrow selection missing from the current matches")
            }
            return row
        }

        delegate.parent = LauncherSearchField(
            text: Binding(get: { query }, set: { text in
                query = text
                rows = ranking.search(text)
            }),
            focusRequest: 0,
            submit: { opened.append(actionTarget()) },
            move: { offset in
                precondition(offset == 1 && rows == [budget, roadmap], "Expected Down on the two Microgrid matches")
                movedID = rows[offset].id
            },
            escape: {}, tab: { false }, enterFolder: { false }, leaveFolder: { false },
            cancelSend: { false }, preview: { previewed.append(actionTarget()) }
        )
        field.preview = delegate.parent.preview
        editor.selectAll(nil)
        send(kVK_ANSI_M, "m")
        precondition(query == "m" && rows.first == memo, "One-letter query did not reach the ranking engine")
        send(kVK_ANSI_I, "i")
        precondition(query == "mi" && rows == [budget, roadmap], "New query still has the previous winner")
        send(kVK_DownArrow, "\u{F701}", [.function, .numericPad])
        precondition(movedID == roadmap.id, "Down did not select the roadmap")

        // Force the cutoff between Down and the next key, without timing a background task.
        let late = (0..<31).map {
            SearchItem(id: "drive:late:\($0)", title: "Microgrid.txt", detail: "", url: nil, source: .drive, icon: "doc")
        }
        let baseline = ranking.search(query, indexedTitleMatches: late)
        precondition(baseline.count == 32 && !baseline.contains(roadmap), "Fixture must push the roadmap out")
        rows = ranking.search(query, indexedTitleMatches: late, retaining: movedID)
        send(kVK_Return, "\r", .shift)
        precondition(previewed == [roadmap] && opened.isEmpty, "Shift+Return targeted the wrong match")
        send(kVK_Return, "\r")
        precondition(opened == [roadmap] && previewed == [roadmap], "Return targeted the wrong match")
        print("Keyline late-match keyboard checks passed")
        #endif
        print("Keyline keyboard checks passed")
    }
}
