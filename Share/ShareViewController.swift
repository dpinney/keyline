import UIKit
import UniformTypeIdentifiers
import Security

/// A single handoff in the extension's own, device-only keychain group.
/// The host app can read this group. The extension cannot read app credentials.
final class ShareViewController: UIViewController {
    private let preview = UILabel()
    private let save = UIButton(type: .system)
    private var text: String?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        preview.font = .preferredFont(forTextStyle: .headline)
        preview.adjustsFontForContentSizeCategory = true
        preview.numberOfLines = 4
        preview.text = "Loading…"
        let hint = UILabel()
        hint.numberOfLines = 0
        hint.font = .preferredFont(forTextStyle: .subheadline)
        hint.textColor = .secondaryLabel
        hint.text = "Open Keyline to choose a destination. This replaces any pending share on this iPhone."
        save.configuration = .filled()
        save.setTitle("Use in Keyline", for: .normal)
        save.isEnabled = false
        save.addTarget(self, action: #selector(accept), for: .touchUpInside)
        let cancel = UIButton(type: .system)
        cancel.setTitle("Cancel", for: .normal)
        cancel.addTarget(self, action: #selector(close), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [preview, hint, save, cancel])
        stack.axis = .vertical
        stack.spacing = 16
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerYAnchor),
            save.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)
        ])
        preferredContentSize = CGSize(width: 360, height: 350)
        let items = extensionContext?.inputItems as? [NSExtensionItem] ?? []
        let providers = items.flatMap { $0.attachments ?? [] }
        for type in [UTType.url, .plainText] {
            guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(type.identifier) }) else { continue }
            provider.loadItem(forTypeIdentifier: type.identifier, options: nil) { [weak self] value, _ in
                let text: String?
                if let url = value as? URL {
                    text = ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.user == nil && url.password == nil ? url.absoluteString : nil
                } else {
                    text = value as? String
                }
                Task { @MainActor in self?.display(text) }
            }
            return
        }
        display(items.first?.attributedContentText?.string)
    }

    private func display(_ value: String?) {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty, value.utf8.count <= 3500 else {
            preview.text = "Share a web link or up to 3.5 KB of text."
            return
        }
        preview.text = value
        text = value
        save.isEnabled = true
    }

    @objc private func accept() {
        guard let text else { return }
        let key: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                  kSecAttrService as String: "Keyline.Incoming",
                                  kSecAttrAccount as String: "next"]
        let values: [String: Any] = [kSecValueData as String: Data(text.utf8),
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var result = SecItemUpdate(key as CFDictionary, values as CFDictionary)
        if result == errSecItemNotFound {
            result = SecItemAdd(key.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard result == errSecSuccess else {
            preview.text = "Couldn’t save this share. Copy the text and use + → Paste in Keyline."
            return
        }
        close()
    }

    @objc private func close() {
        extensionContext?.completeRequest(returningItems: nil)
    }
}
