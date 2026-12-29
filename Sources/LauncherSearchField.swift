import SwiftUI

#if os(macOS)
import AppKit
import Carbon.HIToolbox

struct LauncherSearchField: NSViewRepresentable {
    @Binding var text: String
    var placeholder = "Search by name or initials"
    let focusRequest: Int
    let submit: () -> Void
    let move: (Int) -> Void
    let escape: () -> Void
    let tab: () -> Bool
    let enterFolder: () -> Bool
    let leaveFolder: () -> Bool
    let cancelSend: () -> Bool
    let preview: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> SearchTextField {
        let field = SearchTextField()
        field.font = .systemFont(ofSize: 24, weight: .medium)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.cell?.usesSingleLineMode = true
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: SearchTextField, context: Context) {
        context.coordinator.parent = self
        if field.placeholderString != placeholder {
            field.placeholderString = placeholder
            field.setAccessibilityLabel(placeholder)
        }
        field.preview = preview
        if let editor = field.currentEditor() as? NSTextView {
            if !editor.hasMarkedText() && editor.string != text {
                editor.string = text
                editor.setSelectedRange(NSRange(location: text.utf16.count, length: 0))
            }
        } else if field.stringValue != text {
            field.stringValue = text
        }
        if field.lastFocusRequest != focusRequest {
            field.lastFocusRequest = focusRequest
            field.requestFocus()
        }
    }

    static func dismantleNSView(_ field: SearchTextField, coordinator: Coordinator) {
        field.removePreviewMonitor()
    }

    final class SearchTextField: NSTextField {
        var lastFocusRequest: Int?
        var preview: (() -> Void)?
        private var pendingFocus = false
        private var previewMonitor: Any?

        func requestFocus() {
            pendingFocus = true
            if let window {
                pendingFocus = false
                window.makeFirstResponder(self)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removePreviewMonitor()
            if window != nil {
                // Catch Shift–Return before the shared field editor can treat it as submit.
                previewMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    self?.handlePreviewKey(event) == true ? nil : event
                }
            }
            if pendingFocus { requestFocus() }
        }

        func removePreviewMonitor() {
            guard let previewMonitor else { return }
            NSEvent.removeMonitor(previewMonitor)
            self.previewMonitor = nil
        }

        private func handlePreviewKey(_ event: NSEvent) -> Bool {
            guard event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter),
                  event.modifierFlags.intersection([.shift, .control, .option, .command]) == .shift,
                  let window, event.window === window,
                  let editor = currentEditor() as? NSTextView, window.firstResponder === editor,
                  !editor.hasMarkedText() else { return false }
            // Even when there is no preview, never fall through to Open or Send.
            if !event.isARepeat { preview?() }
            return true
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: LauncherSearchField
        init(_ parent: LauncherSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            let selection = textView.selectedRange()
            switch command {
            case #selector(NSResponder.moveUp(_:)): parent.move(-1)
            case #selector(NSResponder.moveDown(_:)): parent.move(1)
            case #selector(NSResponder.insertNewline(_:)): parent.submit()
            case #selector(NSResponder.cancelOperation(_:)): parent.escape()
            case #selector(NSResponder.insertTab(_:)): return parent.tab()
            case #selector(NSResponder.insertBacktab(_:)): return parent.cancelSend()
            case #selector(NSResponder.moveRight(_:)):
                return selection.length == 0 && selection.location == textView.string.utf16.count && parent.enterFolder()
            case #selector(NSResponder.moveLeft(_:)):
                return selection.length == 0 && selection.location == 0 && parent.leaveFolder()
            default: return false
            }
            return true
        }
    }
}
#else
import UIKit

struct LauncherSearchField: UIViewRepresentable {
    @Binding var text: String
    var placeholder = "Search by name or initials"
    let focusRequest: Int
    let submit: () -> Void
    let move: (Int) -> Void
    let escape: () -> Void
    let tab: () -> Bool
    let enterFolder: () -> Bool
    let leaveFolder: () -> Bool
    let cancelSend: () -> Bool
    let preview: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> SearchTextField {
        let field = SearchTextField()
        field.font = .preferredFont(forTextStyle: .title2)
        field.adjustsFontForContentSizeCategory = true
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.returnKeyType = .go
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .editingChanged)
        return field
    }

    func updateUIView(_ field: SearchTextField, context: Context) {
        context.coordinator.parent = self
        if field.placeholder != placeholder {
            field.placeholder = placeholder
            field.accessibilityLabel = placeholder
        }
        field.move = move
        field.escape = escape
        field.tab = tab
        field.enterFolder = enterFolder
        field.leaveFolder = leaveFolder
        field.cancelSend = cancelSend
        field.preview = preview
        if field.markedTextRange == nil && field.text != text { field.text = text }
        if field.lastFocusRequest != focusRequest {
            field.lastFocusRequest = focusRequest
            field.requestFocus()
        }
    }

    final class SearchTextField: UITextField {
        var lastFocusRequest: Int?
        var move: ((Int) -> Void)?
        var escape: (() -> Void)?
        var tab: (() -> Bool)?
        var enterFolder: (() -> Bool)?
        var leaveFolder: (() -> Bool)?
        var cancelSend: (() -> Bool)?
        var preview: (() -> Void)?
        private var pendingFocus = false
        private var handledPresses: Set<UIPress> = []

        func requestFocus() {
            pendingFocus = true
            guard window != nil else { return }
            Task { @MainActor [weak self] in
                self?.fulfillFocusRequest()
            }
        }

        @objc private func windowBecameKey(_ notification: Notification) {
            fulfillFocusRequest()
        }

        private func fulfillFocusRequest() {
            guard pendingFocus, let window, window.isKeyWindow else { return }
            // The system may be presenting a document menu or a share sheet.
            guard window.rootViewController?.presentedViewController == nil else {
                pendingFocus = false
                return
            }
            pendingFocus = !focusNow()
        }

        private func focusNow() -> Bool {
            #if targetEnvironment(simulator)
            SimulatorFocus.willFocus()
            #endif
            if !isFirstResponder { _ = becomeFirstResponder() }
            guard isFirstResponder else { return false }
            #if targetEnvironment(simulator)
            SimulatorFocus.didFocus()
            #endif
            return true
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: UIWindow.didBecomeKeyNotification, object: nil)
            guard let window else { return }
            // The first render can precede both scene activation and the key
            // window. Only retry an outstanding request, never a manual hide.
            center.addObserver(self, selector: #selector(windowBecameKey(_:)),
                               name: UIWindow.didBecomeKeyNotification, object: window)
            fulfillFocusRequest()
            if pendingFocus { requestFocus() }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let handled = presses.filter(handleNavigation)
            handledPresses.formUnion(handled)
            let unhandled = presses.subtracting(handled)
            if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let unhandled = presses.subtracting(handledPresses)
            handledPresses.subtract(presses)
            if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let unhandled = presses.subtracting(handledPresses)
            handledPresses.subtract(presses)
            if !unhandled.isEmpty { super.pressesCancelled(unhandled, with: event) }
        }

        private func handleNavigation(_ press: UIPress) -> Bool {
            guard markedTextRange == nil, let key = press.key else { return false }
            let modifiers = key.modifierFlags.intersection([.command, .control, .alternate, .shift])
            switch (key.keyCode, modifiers) {
            case (.keyboardTab, []): return tab?() == true
            case (.keyboardTab, .shift): return cancelSend?() == true
            case (.keyboardRightArrow, []): return caretIs(at: endOfDocument) && enterFolder?() == true
            case (.keyboardLeftArrow, []): return caretIs(at: beginningOfDocument) && leaveFolder?() == true
            case (.keyboardReturnOrEnter, .shift), (.keyboardReturn, .shift), (.keypadEnter, .shift):
                preview?()
                return true
            default: return false
            }
        }

        private func caretIs(at boundary: UITextPosition) -> Bool {
            guard let selection = selectedTextRange, selection.isEmpty else { return false }
            return compare(selection.start, to: boundary) == .orderedSame
        }

        private lazy var navigationKeys: [UIKeyCommand] = {
            let commands = [
                UIKeyCommand(input: UIKeyCommand.inputUpArrow, modifierFlags: [], action: #selector(up)),
                UIKeyCommand(input: UIKeyCommand.inputDownArrow, modifierFlags: [], action: #selector(down)),
                UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(cancel))
            ]
            commands.forEach { $0.wantsPriorityOverSystemBehavior = true }
            return commands
        }()

        override var keyCommands: [UIKeyCommand]? {
            // Let the input method use arrows and Escape to choose a candidate.
            guard markedTextRange == nil else { return super.keyCommands }
            return (super.keyCommands ?? []) + navigationKeys
        }

        @objc private func up() { if markedTextRange == nil { move?(-1) } }
        @objc private func down() { if markedTextRange == nil { move?(1) } }
        @objc private func cancel() { if markedTextRange == nil { escape?() } }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: LauncherSearchField
        init(_ parent: LauncherSearchField) { self.parent = parent }

        @objc func changed(_ field: UITextField) { parent.text = field.text ?? "" }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            guard textField.markedTextRange == nil else { return true }
            parent.submit()
            return false
        }
    }
}
#endif
