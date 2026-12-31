import UIKit
import UniformTypeIdentifiers
import ImageIO

final class ShareController: UIViewController {
    private let caption = UILabel()
    private let save = UIButton(configuration: .filled())
    private var clip: IncomingClip?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let title = UILabel()
        title.font = .preferredFont(forTextStyle: .title2)
        title.text = "Save to Keyline"
        caption.text = "Loading…"
        caption.numberOfLines = 4
        caption.font = .preferredFont(forTextStyle: .body)
        caption.textColor = .secondaryLabel
        save.setTitle("Save to Clipboard History", for: .normal)
        save.isEnabled = false
        save.addTarget(self, action: #selector(commit), for: .touchUpInside)
        let cancel = UIButton(type: .system)
        cancel.setTitle("Cancel", for: .normal)
        cancel.addTarget(self, action: #selector(close), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [title, caption, save, cancel])
        stack.spacing = 18
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: guide.topAnchor, constant: 24),
            stack.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -24)
        ])
        preferredContentSize = CGSize(width: 380, height: 320)
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        guard providers.count == 1, let provider = providers.first else {
            caption.text = "Share one link, text selection or image at a time."
            return
        }
        // Files and Photos can offer both a temporary file URL and the
        // underlying image. Keep the image, never the sender's local path.
        let hasImage = provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            provider.loadObject(ofClass: NSURL.self) { [weak self] object, _ in
                let url = object as? URL
                let text = url?.isFileURL == false ? url?.absoluteString : nil
                DispatchQueue.main.async {
                    if let text { self?.show(IncomingClip(text: text)) }
                    else if hasImage { self?.loadImage(from: provider) }
                    else { self?.show(nil) }
                }
            }
        } else if hasImage {
            loadImage(from: provider)
        } else {
            provider.loadObject(ofClass: NSString.self) { [weak self] object, _ in
                let text = object as? String
                DispatchQueue.main.async { self?.show(text.map { IncomingClip(text: $0) }) }
            }
        }
    }

    private func loadImage(from provider: NSItemProvider) {
        provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { [weak self] data, _ in
            var result: IncomingClip?
            if let data, data.count <= 8_000_000,
               let src = CGImageSourceCreateWithData(data as CFData, nil),
               let metadata = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
               let w = metadata[kCGImagePropertyPixelWidth] as? Int,
               let h = metadata[kCGImagePropertyPixelHeight] as? Int,
               w > 0, h > 0, w <= 50_000_000 / h {
                result = IncomingClip(text: "", image: data)
            }
            DispatchQueue.main.async { [result] in self?.show(result) }
        }
    }

    private func show(_ item: IncomingClip?) {
        guard let item, item.valid else {
            caption.text = "Choose text up to 1 MB, a web link or an image up to 8 MB."
            return
        }
        clip = item
        caption.text = item.image == nil ? String(item.text.prefix(300)) : "Image · Available the next time you open Keyline"
        save.isEnabled = true
    }

    @objc private func commit() {
        guard let clip else { return }
        do {
            try clip.stage()
            save.isEnabled = false
            extensionContext?.completeRequest(returningItems: nil)
        } catch {
            caption.text = "Couldn’t save. Open Keyline to import pending items, then try again."
        }
    }

    @objc private func close() { extensionContext?.cancelRequest(withError: CocoaError(.userCancelled)) }
}
