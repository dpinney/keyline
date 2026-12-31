import UIKit

final class KeyboardViewController: UIInputViewController {
    private var panel: Panel?
    private var panelHeight: NSLayoutConstraint?
    private var documentID: UUID?

    override func viewDidLoad() {
        super.viewDidLoad()
        guard let p = try? Panel(bundle: .main) else {
            let exit = UIButton(type: .system)
            exit.setTitle("Catalog unavailable · Next keyboard", for: .normal)
            exit.frame = view.bounds
            exit.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            exit.addAction(UIAction { [weak self] _ in self?.advanceToNextInputMode() }, for: .touchUpInside)
            view.addSubview(exit)
            return
        }
        panel = p
        p.documentID = { [weak self] in
            guard let self, let current = self.documentID,
                  current == self.textDocumentProxy.documentIdentifier else { return nil }
            return current
        }
        p.insert = { [weak self] in self?.textDocumentProxy.insertText($0) }
        p.move = { [weak self] in self?.textDocumentProxy.adjustTextPosition(byCharacterOffset: $0) }
        p.readSelection = { [weak self] in self?.textDocumentProxy.selectedText }
        p.globe.addTarget(self, action: #selector(handleInputModeList(from:with:)), for: .allTouchEvents)
        p.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(p)
        let height = view.heightAnchor.constraint(equalToConstant: 342)
        panelHeight = height
        height.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            p.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            p.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            p.topAnchor.constraint(equalTo: view.topAnchor),
            p.bottomAnchor.constraint(equalTo: view.bottomAnchor), height
        ])
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let safeWidth = view.bounds.inset(by: view.safeAreaInsets).width - 8
        let desired: CGFloat = safeWidth > 510 ? 214 : (safeWidth < 372 ? 320 : 342)
        if panelHeight?.constant != desired { panelHeight?.constant = desired }
        if let panel, panel.globe.isHidden == needsInputModeSwitchKey {
            panel.globe.isHidden = !needsInputModeSwitchKey
            panel.setNeedsLayout()
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        documentID = textDocumentProxy.documentIdentifier
        applyAppearance()
        panel?.reload()
    }

    override func textWillChange(_ textInput: UITextInput?) {
        panel?.cancelInsertion()
        super.textWillChange(textInput)
    }

    override func selectionWillChange(_ textInput: UITextInput?) {
        panel?.cancelInsertion()
        super.selectionWillChange(textInput)
    }

    override func selectionDidChange(_ textInput: UITextInput?) {
        panel?.cancelInsertion()
        super.selectionDidChange(textInput)
    }

    override func textDidChange(_ textInput: UITextInput?) {
        panel?.cancelInsertion()
        super.textDidChange(textInput)
        applyAppearance()
        // iOS can reuse a keyboard view when focus moves between fields.
        guard let documentID, documentID != textDocumentProxy.documentIdentifier else { return }
        self.documentID = textDocumentProxy.documentIdentifier
        panel?.reload()
    }

    private func applyAppearance() {
        switch textDocumentProxy.keyboardAppearance {
        case .dark: overrideUserInterfaceStyle = .dark
        case .light: overrideUserInterfaceStyle = .light
        default: overrideUserInterfaceStyle = .unspecified
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        documentID = nil
        panel?.suspend()
    }
}
