import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Geometry is computed from the actual safe area, including compact host views.
// Test the same frames on macOS without booting a simulator.
struct KeyLayout {
    static let letters = ["qwertyuiop", "asdfghjkl", "zxcvbnm"].map(Array.init)
    static let symbols = ["1234567890", ".-_/:@#+?", ",&!%()="].map(Array.init)

    let header, results, board: CGRect
    var keyWidth: CGFloat { board.width / 10 }
    var keyHeight: CGFloat { board.height / 4 }

    init(area: CGRect) {
        let wide = area.width > 510
        let leftWidth = wide ? max(222, floor(area.width * 0.38)) : area.width
        let boardHeight = wide ? area.height : max(120, min(182, floor(area.height * 0.52), area.height - 152))
        let resultsHeight = wide ? area.height : area.height - boardHeight - 3
        header = CGRect(x: area.minX, y: area.minY, width: leftWidth, height: 44)
        results = CGRect(x: area.minX + 2, y: header.maxY + 1, width: leftWidth - 4, height: max(0, resultsHeight - 45))
        board = CGRect(x: wide ? header.maxX + 5 : area.minX, y: area.maxY - boardHeight,
                       width: wide ? area.width - leftWidth - 5 : area.width, height: boardHeight)
    }

    func letter(row: Int, index: Int) -> CGRect {
        let margin = (10 - CGFloat(Self.letters[row].count)) * keyWidth / 2
        return CGRect(x: margin + CGFloat(index) * keyWidth, y: CGFloat(row) * keyHeight, width: keyWidth, height: keyHeight)
    }

    func controls(showGlobe: Bool) -> [CGRect] {
        let narrow = max(44, keyWidth * 1.35)
        var x: CGFloat = 0
        let space = board.width - (showGlobe ? 4.5 : 3.5) * narrow
        return [showGlobe ? narrow : 0, narrow, space, narrow, narrow * 1.5].map { width in
            defer { x += width }
            return CGRect(x: x, y: 3 * keyHeight, width: width, height: keyHeight)
        }
    }
}

// Main-thread state. Hold one active read and replace any waiting request with the
// newest one. Cancelling invalidates the response without starting a second read.
struct KeyboardRequests {
    enum Action: Equatable {
        case load
        case insert(document: UUID, row: Int, id: String)
    }
    struct Request: Equatable {
        let generation: Int
        let action: Action

        func matches(document: UUID?, items: [Item]) -> Bool {
            guard case let .insert(target, row, id) = action else { return false }
            return document == target && items.indices.contains(row) && items[row].id == id
        }
    }
    enum Completion: Equatable { case apply, discard, start(Request) }
    private var generation = 0
    private var running: Request?
    private var pending: Request?

    mutating func enqueue(_ action: Action) -> Request? {
        generation += 1
        let job = Request(generation: generation, action: action)
        guard running == nil else { pending = job; return nil }
        running = job
        return job
    }

    mutating func finish(_ job: Request) -> Completion {
        guard running == job else { return .discard }
        running = pending
        pending = nil
        if let running { return .start(running) }
        return generation == job.generation ? .apply : .discard
    }

    mutating func cancelInsertion() {
        guard case .insert = (pending ?? running)?.action else { return }
        invalidate()
    }

    mutating func invalidate() {
        generation += 1
        pending = nil
    }
}

#if canImport(UIKit)
import UIKit

private extension UIColor {
    static var keylineTint: UIColor {
        UIColor { traits in
            traits.userInterfaceStyle == .dark
                ? UIColor(red: 0.52, green: 0.85, blue: 0.80, alpha: 1)
                : UIColor(red: 0.09, green: 0.39, blue: 0.38, alpha: 1)
        }
    }
}

// Keep the spaces between keycaps tappable. An ordinary tap fires on release,
// so sliding off cancels. A hold starts repeating after a short delay.
private final class Key: UIButton {
    private let cap = UIView()
    private let base: UIColor
    private let fire: (() -> Void)?
    private var timer: Timer?
    private var repeated = false

    init(_ title: String = "", icon: String? = nil, label: String? = nil,
         special: Bool = false, repeats: Bool = false, fire: (() -> Void)? = nil) {
        self.fire = fire
        base = special ? .quaternaryLabel : .secondarySystemGroupedBackground
        super.init(frame: .zero)
        cap.isUserInteractionEnabled = false
        cap.backgroundColor = base
        cap.layer.cornerCurve = .continuous
        cap.layer.cornerRadius = 7
        insertSubview(cap, at: 0)
        setTitle(title, for: .normal)
        if let icon { setImage(UIImage(systemName: icon), for: .normal) }
        accessibilityLabel = label ?? title
        tintColor = .label
        setTitleColor(.label, for: .normal)
        setTitleColor(.tertiaryLabel, for: .disabled)
        titleLabel?.font = .systemFont(ofSize: special ? 15 : 21, weight: special ? .medium : .regular)
        titleLabel?.adjustsFontSizeToFitWidth = true
        titleLabel?.minimumScaleFactor = 0.7
        if fire != nil { addTarget(self, action: #selector(tap), for: .touchUpInside) }
        if repeats {
            addTarget(self, action: #selector(begin), for: .touchDown)
            addTarget(self, action: #selector(stop), for: [.touchCancel, .touchDragExit, .touchUpOutside])
        }
    }

    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        // iOS can hide the globe and give it a zero-width frame.
        cap.frame = bounds.width > 4.5 && bounds.height > 6 ? bounds.insetBy(dx: 2.25, dy: 3) : .zero
        sendSubviewToBack(cap)
    }

    override var isHighlighted: Bool {
        didSet { cap.backgroundColor = isHighlighted ? .systemGray3 : base }
    }

    @objc private func begin() {
        stop()
        let timer = Timer(timeInterval: 0.085, target: self, selector: #selector(repeatKey),
                          userInfo: nil, repeats: true)
        timer.fireDate = Date(timeIntervalSinceNow: 0.38)
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func repeatKey() {
        guard isTracking, isTouchInside, isEnabled, window != nil else { stop(); return }
        repeated = true
        fire?()
    }

    @objc private func tap() {
        let shouldFire = !repeated
        stop()
        if shouldFire { fire?() }
    }

    @objc func stop() {
        timer?.invalidate()
        timer = nil
        repeated = false
    }
}

private final class ResultCell: UITableViewCell {
    var identity: String?
    private let remove = UIButton(type: .system)
    var onDelete: ((String) -> Void)?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: .subtitle, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        remove.frame.size = CGSize(width: 44, height: 44)
        remove.tintColor = .systemRed
        remove.setImage(UIImage(systemName: "trash"), for: .normal)
        remove.addAction(UIAction { [weak self] _ in
            guard let self, let identity = self.identity else { return }
            self.onDelete?(identity)
        }, for: .touchUpInside)
    }

    required init?(coder: NSCoder) { fatalError() }
    func bind(_ item: Item, queue: Bool) {
        identity = item.id
        var config = defaultContentConfiguration()
        config.image = UIImage(systemName: queue ? "list.number" : item.isPinned ? "pin.fill" : item.kind.symbol)
        config.imageProperties.tintColor = item.isPinned ? .systemOrange : .keylineTint
        config.imageProperties.reservedLayoutSize = CGSize(width: 20, height: 20)
        config.directionalLayoutMargins = .init(top: 2, leading: 10, bottom: 2, trailing: 10)
        config.imageToTextPadding = 10
        config.text = item.alias.isEmpty ? item.title : "\(item.alias)  ·  \(item.title)"
        config.textProperties.font = .systemFont(ofSize: 15, weight: .semibold)
        config.textProperties.numberOfLines = 1
        config.secondaryText = item.preview
        config.secondaryTextProperties.font = .systemFont(ofSize: 13)
        config.secondaryTextProperties.numberOfLines = 1
        config.secondaryTextProperties.color = .secondaryLabel
        contentConfiguration = config
        accessibilityLabel = [item.isPinned ? "Pinned" : "", item.kind.rawValue, item.title, item.alias, item.value]
            .filter { !$0.isEmpty }.joined(separator: ", ")
        if queue { accessibilityLabel = item.title + ", " + item.preview }
        accessibilityHint = queue && item.value.isEmpty ? "Restart without inserting" : "Insert at cursor"
        accessibilityTraits = .button
        accessoryView = item.isSession ? remove : nil
        remove.accessibilityLabel = "Delete session clip, \(item.preview)"
        if item.isSession {
            accessibilityCustomActions = [UIAccessibilityCustomAction(name: "Delete session clip") { [weak self] _ in
                self?.onDelete?(item.id)
                return true
            }]
        } else { accessibilityCustomActions = nil }
    }
}

// Text stays in the search buffer. Only a result or Date inserts into the host.
final class Panel: UIView, UITableViewDataSource, UITableViewDelegate {
    var insert: ((String) -> Void)?
    var move: ((Int) -> Void)?
    var readSelection: (() -> String?)?
    var documentID: (() -> UUID?)?
    private let switchKey = Key(icon: "globe", label: "Switch keyboard", special: true)
    var globe: UIButton { switchKey }
    private let prompt = UILabel()
    private let count = UILabel()
    private let table = UITableView(frame: .zero, style: .plain)
    private let placeholder = UILabel()
    private let header = UIView()
    private let board = UIView()
    private var letters = [[Key]]()
    private var footer = [Key]()
    private var filters = [Key]()
    private lazy var filter = Key(icon: "line.3.horizontal.decrease.circle", label: "Filter by kind", special: true) { [weak self] in
        self?.cancelInsertion()
        self?.choosing = true
        self?.confirmClear = false
        self?.setNeedsLayout()
    }
    private lazy var clear = Key(icon: "xmark.circle.fill", label: "Clear search and filter", special: true) { [weak self] in
        self?.resetQuery()
    }
    private lazy var capture = Key("Clip +", label: "Save selected text for ten minutes", special: true) { [weak self] in
        self?.saveSelection()
    }
    private lazy var trash = Key(icon: "trash", label: "Clear session clips", special: true) { [weak self] in
        guard let self else { return }
        if self.confirmClear {
            self.engine.clearClips()
            self.resetQuery()
            self.announce("Session cleared")
        } else {
            self.confirmClear = true
            self.announce("Tap again to clear")
        }
    }
    private lazy var erase = Key(icon: "delete.left", label: "Erase search character", special: true, repeats: true) { [weak self] in
        guard let self, !self.engine.query.isEmpty else { return }
        self.engine.erase()
        self.redraw()
    }
    private lazy var mode = Key("123", label: "Numbers and symbols", special: true) { [weak self] in
        self?.cancelInsertion()
        self?.symbols.toggle()
        self?.updateKeys()
    }
    private var symbols = false
    private var choosing = false
    private var confirmClear = false {
        didSet {
            guard oldValue != confirmClear else { return }
            trash.accessibilityLabel = confirmClear ? "Confirm clearing session clips" : "Clear session clips"
            trash.setImage(UIImage(systemName: confirmClear ? "trash.fill" : "trash"), for: .normal)
        }
    }
    private var kind: Item.Kind?
    private var engine: Engine
    private var items = [Item]()
    private var expiry: Timer?
    private var message: Timer?
    private let defaults: Data
    private struct Snapshot: Equatable {
        let catalog: Data?
        let history: Data?
        let queue: Data?
    }
    // A keyboard can be recreated between text fields. Share only random,
    // memory-only progress tokens across instances in the same process.
    private static var cursor = KeyboardQueueCursor()
    private var ordered: [KeyboardPasteQueue.Entry] = []
    private var queueRow: Item?
    private var snapshotData: Snapshot?
    private var unavailable = false
    private var samples = true
    private var loading = false
    private var requests = KeyboardRequests()
    private let reader = DispatchQueue(label: "Keyline.catalog", qos: .userInitiated)
    private var resultLimit: Int { Catalog.entryLimit + 2 * Engine.capacity + KeyboardHistory.capacity }

    init(bundle: Bundle) throws {
        guard let url = bundle.url(forResource: "fixtures", withExtension: "json")
        else { throw Engine.Problem.invalidCatalog }
        defaults = try Data(contentsOf: url)
        engine = try Engine(catalog: Catalog(), defaults: defaults)
        super.init(frame: .zero)
        backgroundColor = .systemGroupedBackground
        [header, table, board].forEach { addSubview($0) }
        prompt.font = .systemFont(ofSize: 16, weight: .medium)
        prompt.lineBreakMode = .byTruncatingHead
        prompt.isAccessibilityElement = true
        count.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        count.textColor = .secondaryLabel
        count.textAlignment = .right
        count.adjustsFontSizeToFitWidth = true
        capture.setTitleColor(.keylineTint, for: .normal)
        trash.tintColor = .systemRed
        [filter, prompt, count, clear, capture, trash].forEach { header.addSubview($0) }
        for selection: Item.Kind? in [nil, .history, .snippet, .link, .file, .clip] {
            let label = selection == .history ? "History" : selection.map { $0.rawValue.capitalized + "s" } ?? "All"
            let key = Key(label, special: true) { [weak self] in
                self?.kind = selection
                self?.redraw()
            }
            filters.append(key)
            header.addSubview(key)
        }
        table.backgroundColor = .secondarySystemGroupedBackground
        table.layer.cornerRadius = 11
        table.layer.cornerCurve = .continuous
        table.separatorInset.left = 40
        table.showsVerticalScrollIndicator = true
        table.contentInsetAdjustmentBehavior = .never
        table.rowHeight = 52
        table.estimatedRowHeight = 0
        table.register(ResultCell.self, forCellReuseIdentifier: "item")
        table.delegate = self
        table.dataSource = self
        placeholder.textColor = .secondaryLabel
        placeholder.font = .systemFont(ofSize: 15, weight: .medium)
        placeholder.textAlignment = .center
        placeholder.numberOfLines = 2
        table.backgroundView = placeholder

        for row in KeyLayout.letters.indices {
            var keys = [Key]()
            for offset in KeyLayout.letters[row].indices {
                let key = Key { [weak self] in
                    guard let self else { return }
                    let layout = self.symbols ? KeyLayout.symbols : KeyLayout.letters
                    self.type(String(layout[row][offset]))
                }
                key.accessibilityTraits.insert(.keyboardKey)
                keys.append(key)
                board.addSubview(key)
            }
            letters.append(keys)
        }
        switchKey.addTarget(self, action: #selector(cancelInsertion), for: .touchDown)
        board.addSubview(erase)
        board.addSubview(mode)
        let left = Key(icon: "arrow.left", label: "Move cursor left", special: true, repeats: true) { [weak self] in
            self?.cancelInsertion()
            self?.move?(-1)
        }
        let right = Key(icon: "arrow.right", label: "Move cursor right", special: true, repeats: true) { [weak self] in
            self?.cancelInsertion()
            self?.move?(1)
        }
        let space = Key("space", label: "Search space", special: true) { [weak self] in self?.type(" ") }
        let date = Key("Date", label: "Insert today’s date", special: true) { [weak self] in self?.commit(Engine.day()) }
        date.setTitleColor(.keylineTint, for: .normal)
        footer = [switchKey, left, space, right, date]
        footer.forEach { board.addSubview($0) }
        updateKeys()
        redraw()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let area = bounds.inset(by: safeAreaInsets).insetBy(dx: 4, dy: 2)
        guard area.width > 200, area.height > 120 else { return }
        let layout = KeyLayout(area: area)
        header.frame = layout.header
        table.frame = layout.results
        board.frame = layout.board
        layoutHeader()
        let w = layout.keyWidth
        let h = layout.keyHeight
        for (row, keys) in letters.enumerated() {
            for (index, key) in keys.enumerated() {
                key.frame = layout.letter(row: row, index: index)
            }
        }
        mode.frame = CGRect(x: 0, y: 2 * h, width: w * 1.5, height: h)
        erase.frame = CGRect(x: w * 8.5, y: 2 * h, width: w * 1.5, height: h)
        for (key, frame) in zip(footer, layout.controls(showGlobe: !switchKey.isHidden)) {
            key.frame = frame
        }
    }

    private func layoutHeader() {
        let width = header.bounds.width
        for (i, key) in filters.enumerated() {
            key.isHidden = !choosing
            let cell = width / CGFloat(filters.count)
            key.frame = CGRect(x: CGFloat(i) * cell, y: 0, width: cell, height: 44)
        }
        filter.isHidden = choosing
        capture.isHidden = choosing
        trash.isHidden = choosing || !engine.hasSession || width < 305
        clear.isHidden = choosing || (engine.query.isEmpty && kind == nil)
        prompt.isHidden = choosing
        count.isHidden = choosing || width < 305
        filter.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        var trailing = width
        for element: UIView in [trash, capture, clear, count] where !element.isHidden {
            let size: CGFloat = element === capture ? 57 : (element === count ? 36 : 44)
            trailing -= size
            element.frame = CGRect(x: trailing, y: 0, width: size, height: 44)
        }
        prompt.frame = CGRect(x: 51, y: 0, width: max(0, trailing - 55), height: 44)
    }

    private func updateKeys() {
        mode.setTitle(symbols ? "ABC" : "123", for: .normal)
        mode.accessibilityLabel = symbols ? "Letters" : "Numbers and symbols"
        let layout = symbols ? KeyLayout.symbols : KeyLayout.letters
        for (row, keys) in letters.enumerated() {
            for (key, character) in zip(keys, layout[row]) {
                key.setTitle(String(character), for: .normal)
                key.accessibilityLabel = String(character)
            }
        }
    }

    private func type(_ text: String) {
        guard engine.query.count < 64 else { announce("64 character limit"); return }
        engine.type(text)
        redraw()
    }

    private enum Response {
        case current, stale, unavailable
        case indexed(Snapshot, Engine, samples: Bool)
    }

    func reload() {
        loading = true
        resetQuery()
        if let job = requests.enqueue(.load) { perform(job) }
    }

    @objc func cancelInsertion() { requests.cancelInsertion() }

    private func perform(_ job: KeyboardRequests.Request) {
        let previous = snapshotData
        let fallback = unavailable
        let checkingQueue = queueRow != nil && {
            if case .insert(_, 0, _) = job.action { return true }
            return false
        }()
        let defaults = self.defaults
        reader.async { [weak self] in
            let response: Response
            do {
                if checkingQueue {
                    // A queue tap only needs the bounded queue snapshot.
                    let current = try KeyboardPasteQueue.snapshot(by: Catalog.storeURL())
                    response = current != nil && current == previous?.queue ? .current : .stale
                } else if job.action != .load && fallback {
                    // Bundled samples and memory-only selections have no shared snapshot.
                    response = .current
                } else {
                    let url = try Catalog.storeURL()
                    let data = Snapshot(catalog: try Catalog.snapshot(at: url),
                                        history: try? KeyboardHistory.snapshot(by: url),
                                        queue: try? KeyboardPasteQueue.snapshot(by: url))
                    if data == previous && !fallback {
                        response = .current
                    } else if job.action == .load {
                        let catalog = try Catalog.decode(data.catalog)
                        let history = (try? KeyboardHistory.decode(data.history)) ?? []
                        let replacement = try Engine(catalog: catalog, defaults: defaults, history: history)
                        response = .indexed(data, replacement, samples: catalog.entries.isEmpty && history.isEmpty)
                    } else {
                        response = .stale
                    }
                }
            } catch { response = .unavailable }
            DispatchQueue.main.async { [weak self] in self?.finish(job, response: response) }
        }
    }

    private func finish(_ job: KeyboardRequests.Request, response: Response) {
        switch requests.finish(job) {
        case .discard: return
        case .start(let next): perform(next); return
        case .apply: break
        }

        if case let .insert(_, row, id) = job.action {
            // A tap authorizes this exact live row in this exact document only.
            guard window != nil, !loading, job.matches(document: documentID?(), items: items) else { return }
            guard case .current = response else { reload(); return }
            if row == 0, let queueRow, queueRow.id == id {
                if queueRow.value.isEmpty {
                    Self.cursor = KeyboardQueueCursor()
                    redraw()
                    announce("Queue restarted")
                } else if let token = UUID(uuidString: id), insert != nil,
                          let text = Self.cursor.take(token, in: ordered) {
                    commit(text)
                } else { redraw() }
                return
            }
            if let text = engine.take(id, kind: kind, limit: resultLimit) { commit(text) }
            else { redraw() }
            return
        }

        switch response {
        case .current: break
        case let .indexed(data, replacement, samples):
            engine.replace(with: replacement)
            self.samples = samples
            snapshotData = data
            ordered = (try? KeyboardPasteQueue.decode(data.queue)) ?? []
            unavailable = false
        case .unavailable, .stale:
            try? engine.refresh(Catalog(), defaults: defaults)
            snapshotData = nil
            ordered = []
            unavailable = true
            samples = true
        }
        loading = false
        redraw()
    }

    func suspend() {
        requests.invalidate()
        expiry?.invalidate()
        footer.forEach { $0.stop() }
        erase.stop()
        loading = true
        resetQuery()
    }

    private func resetQuery() {
        kind = nil
        engine.reset()
        if symbols { symbols = false; updateKeys() }
        redraw()
    }

    private func announce(_ text: String) {
        cancelInsertion()
        message?.invalidate()
        prompt.text = text
        prompt.textColor = .label
        UIAccessibility.post(notification: .announcement, argument: text)
        message = Timer.scheduledTimer(withTimeInterval: confirmClear ? 6 : 2, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.showQuery() }
        }
    }

    private func saveSelection() {
        confirmClear = false
        guard let text = readSelection?(), !text.isEmpty else { announce("Select text first"); return }
        do {
            try engine.save(text)
            resetQuery()
            announce("Clipped · 10 min")
        } catch { announce("Use 1–2,048 bytes") }
    }

    private func commit(_ text: String) {
        insert?(text)
        resetQuery()
        UIAccessibility.post(notification: .announcement, argument: "Inserted")
    }

    private func showQuery() {
        confirmClear = false
        let hint = unavailable ? "Samples only" : (samples ? "Search samples" : "Search library")
        let source = kind == .history ? "History" : kind.map { $0.rawValue.capitalized + "s" } ?? hint
        prompt.adjustsFontSizeToFitWidth = engine.query.isEmpty
        prompt.minimumScaleFactor = 0.75
        prompt.lineBreakMode = engine.query.isEmpty ? .byTruncatingTail : .byTruncatingHead
        prompt.text = engine.query.isEmpty ? source : engine.query
        prompt.textColor = engine.query.isEmpty ? .secondaryLabel : .label
    }

    private func redraw() {
        cancelInsertion()
        choosing = false
        if loading { engine.purge(Date()) }
        items = loading ? [] : engine.results(kind: kind, limit: resultLimit)
        queueRow = nil
        let now = Date()
        ordered.removeAll { $0.expires <= now }
        if !loading, !ordered.isEmpty, engine.query.isEmpty, kind == nil {
            if let next = Self.cursor.next(in: ordered, now: now),
               let index = ordered.firstIndex(where: { $0.token == next.token }) {
                queueRow = Item(id: next.token.uuidString, kind: .history,
                                title: "Paste Next · \(index + 1) of \(ordered.count)", alias: "", value: next.text)
            } else {
                // Keep a second tap from inserting an unrelated snippet.
                queueRow = Item(id: "queue-restart", kind: .history, title: "Queue complete · Restart",
                                alias: "", value: "")
            }
            if let queueRow { items.insert(queueRow, at: 0) }
        }
        message?.invalidate()
        showQuery()
        count.text = loading ? "" : "\(items.count)"
        count.accessibilityLabel = "\(items.count) results"
        filter.setImage(UIImage(systemName: kind?.symbol ?? "line.3.horizontal.decrease.circle"), for: .normal)
        filter.accessibilityValue = kind?.rawValue ?? "All kinds"
        filter.tintColor = kind == nil ? .label : .keylineTint
        erase.isEnabled = !engine.query.isEmpty
        erase.tintColor = erase.isEnabled ? .label : .tertiaryLabel
        let empty = kind == .history && engine.query.isEmpty
            ? "No recent text. Share clipboard history with the keyboard in Keyline."
            : "No matches\nTry a shorter search or clear the filter."
        placeholder.text = loading ? "Loading library…" : empty
        placeholder.isHidden = !items.isEmpty
        table.reloadData()
        table.contentOffset = .zero
        setNeedsLayout()
        expiry?.invalidate()
        let nextQueueExpiry = ordered.map(\.expires).min()
        if let deadline = [engine.nextExpiry, nextQueueExpiry].compactMap({ $0 }).min() {
            let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.redraw() }
            }
            expiry = timer
            RunLoop.main.add(timer, forMode: .common)
        }
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { items.count }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = tableView.dequeueReusableCell(withIdentifier: "item", for: indexPath) as! ResultCell
        cell.bind(items[indexPath.row], queue: queueRow != nil && indexPath.row == 0)
        cell.onDelete = { [weak self] id in
            self?.engine.delete(id)
            self?.redraw()
            self?.announce("Clip deleted")
        }
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: false)
        guard !loading, let cell = tableView.cellForRow(at: indexPath) as? ResultCell,
              let id = cell.identity, let document = documentID?(),
              items.indices.contains(indexPath.row), items[indexPath.row].id == id else { return }
        if let job = requests.enqueue(.insert(document: document, row: indexPath.row, id: id)) {
            perform(job)
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        cancelInsertion()
    }
}
#endif
