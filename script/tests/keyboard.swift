import AppKit
import Carbon.HIToolbox
import SwiftUI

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
        print("Keyline keyboard checks passed")
    }
}
