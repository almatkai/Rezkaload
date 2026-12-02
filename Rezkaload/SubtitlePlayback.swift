import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers

/// Subtitles of the current video: the choices, the chosen one, and the text
/// for this moment. Files and streams load in the background; playback never waits.
@MainActor
final class SubtitleController: ObservableObject {
    private static let languageKey = "playerSubtitleLanguage"
    private static let positionKey = "playerSubtitlePosition"
    private static let off = "off"

    @Published private(set) var options: [SubtitleOption] = []
    @Published private(set) var selectedID: String?
    @Published private(set) var isLoading = false
    @Published private(set) var failed = false
    @Published private(set) var text: String?
    @Published private(set) var position: SubtitlePosition

    private let player: AVPlayer
    private let http: HTTPClient
    private let defaults: UserDefaults
    private let systemLanguages: [String]
    private var timeObserver: Any?
    private var jumpObservation: AnyCancellable?
    private var key: String?
    private var sidecarVideo: URL?
    private var referer: URL?
    private var custom: [SubtitleOption] = []
    // A choice made for this video beats the remembered language: it must survive
    // a renewed stream link and files that appear after a download finishes.
    private var chosenHere = false
    private var timelines: [String: SubtitleTimeline] = [:]
    private var listTask: Task<Void, Never>?
    private var loadTask: Task<Void, Never>?
    private var panel: NSOpenPanel?

    init(player: AVPlayer, http: HTTPClient, defaults: UserDefaults = .standard,
         systemLanguages: [String] = Locale.preferredLanguages) {
        self.player = player
        self.http = http
        self.defaults = defaults
        self.systemLanguages = systemLanguages
        if let saved = defaults.array(forKey: Self.positionKey) as? [Double], saved.count == 2,
           saved.allSatisfy({ (0...1).contains($0) }) {
            position = SubtitlePosition(centerX: saved[0], bottom: saved[1])
        } else { position = .standard }
        // Also fires right after a seek, so a paused video gets the right line.
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated { self?.updateText(at: time.seconds) }
        }
        // The observer above stays silent while a stream buffers after a seek.
        jumpObservation = NotificationCenter.default.publisher(for: AVPlayerItem.timeJumpedNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self, notification.object as? AVPlayerItem === self.player.currentItem else { return }
                    self.updateText(at: self.player.currentTime().seconds)
                }
            }
    }

    // MARK: Videos

    /// Nothing is loaded yet, or the link is being renewed: hide the text.
    func clear() {
        listTask?.cancel()
        loadTask?.cancel()
        timelines = [:]
        sidecarVideo = nil
        options = []
        isLoading = false
        failed = false
        text = nil
    }

    func show(tracks: [SubtitleTrack], referer: URL?, key: String) {
        begin(key)
        self.referer = referer
        setOptions(tracks.map(SubtitleOption.init))
    }

    func showSidecars(of video: URL, key: String) {
        begin(key)
        sidecarVideo = video
        refreshSidecars()
    }

    /// Looks again: a video can be opened while its subtitles are still downloading.
    func refreshSidecars() {
        guard let video = sidecarVideo else { return }
        listTask?.cancel()
        isLoading = options.isEmpty
        listTask = Task { [weak self] in
            let found = await Task.detached { Subtitles.sidecars(for: video) }.value
            guard let self, !Task.isCancelled else { return }
            self.isLoading = false
            self.setOptions(found)
        }
    }

    private func begin(_ key: String) {
        clear()
        if self.key != key {
            self.key = key
            custom = []
            chosenHere = false
            selectedID = nil
        }
        referer = nil
    }

    private func setOptions(_ found: [SubtitleOption]) {
        let previous = options.first { $0.id == selectedID }
        options = found + custom
        if chosenHere {
            if selectedID == nil { return }
            if options.contains(where: { $0.id == selectedID }) { return load() }
            // A renewed stream has new addresses: the language was remembered.
        } else if let previous, options.contains(previous) { return load() }
        let saved = defaults.string(forKey: Self.languageKey)
        selectedID = saved == Self.off ? nil
            : Subtitles.preferred(options, saved: saved, system: systemLanguages)?.id
        load()
    }

    // MARK: Choice

    func select(_ id: String?) {
        guard id == nil || options.contains(where: { $0.id == id }) else { return }
        chosenHere = true
        failed = false
        selectedID = id
        if let option = options.first(where: { $0.id == id }) {
            if !option.code.isEmpty, !custom.contains(option) {
                defaults.set(Subtitles.language(option.code), forKey: Self.languageKey)
            }
        } else { defaults.set(Self.off, forKey: Self.languageKey) }
        load()
    }

    /// A file of the user's own, for this video only.
    func add(file: URL) {
        let option = SubtitleOption(code: "", label: file.lastPathComponent, url: file)
        if !options.contains(where: { $0.id == option.id }) {
            custom.append(option)
            options.append(option)
        }
        timelines[option.id] = nil
        chosenHere = true
        failed = false
        selectedID = option.id
        load()
    }

    func chooseFile() {
        if let panel { panel.makeKeyAndOrderFront(nil); return }
        let panel = NSOpenPanel()
        panel.title = "Открыть файл субтитров"
        panel.prompt = "Открыть"
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = ["srt", "vtt"].compactMap { UTType(filenameExtension: $0) }
        let video = key
        self.panel = panel
        panel.begin { [weak self] response in
            guard let self else { return }
            self.panel = nil
            guard response == .OK, let url = panel.url, self.key == video else { return }
            self.add(file: url)
        }
    }

    private func load() {
        loadTask?.cancel()
        isLoading = false
        guard let option = options.first(where: { $0.id == selectedID }), timelines[option.id] == nil else {
            updateText(at: player.currentTime().seconds)
            return
        }
        text = nil
        isLoading = true
        let (http, referer) = (http, referer)
        loadTask = Task { [weak self] in
            let result: Result<SubtitleTimeline, Error>
            do {
                let data = option.url.isFileURL
                    ? try await Task.detached { try Data(contentsOf: option.url) }.value
                    : try await http.document(option.url, referer: referer).data
                let timeline = await Task.detached { SubtitleTimeline(Subtitles.parse(Subtitles.decode(data))) }.value
                guard !timeline.cues.isEmpty else { throw MediaFailure("Пустой файл субтитров.") }
                result = .success(timeline)
            } catch { result = .failure(error) }
            guard let self, !Task.isCancelled else { return }
            self.isLoading = false
            switch result {
            case .success(let timeline):
                self.timelines[option.id] = timeline
                self.updateText(at: self.player.currentTime().seconds)
            case .failure:
                // The remembered language stays: other videos may be fine.
                self.failed = true
                self.selectedID = nil
            }
        }
    }

    private func updateText(at time: Double) {
        let lines = selectedID.flatMap { timelines[$0] }?.active(at: time).map(\.text) ?? []
        let new = lines.isEmpty ? nil : lines.joined(separator: "\n")
        if new != text { text = new }
    }

    // MARK: Place

    func move(to position: SubtitlePosition) { self.position = position }

    func savePosition() { defaults.set([position.centerX, position.bottom], forKey: Self.positionKey) }

    func resetPosition() {
        position = .standard
        defaults.removeObject(forKey: Self.positionKey)
    }
}

/// The menu behind the button AVKit shows in its own control panel.
@MainActor
final class SubtitleMenu: NSObject {
    private let controller: SubtitleController
    private var observation: AnyCancellable?

    init(controller: SubtitleController, update: @escaping (NSMenu) -> Void) {
        self.controller = controller
        super.init()
        update(build())
        let content = Publishers.CombineLatest4(controller.$options, controller.$selectedID, controller.$isLoading, controller.$failed)
            .map { _ in () }
        let moved = controller.$position.map { $0 != .standard }.removeDuplicates().map { _ in () }
        // Published fires before the value changes; build from the new values.
        observation = content.merge(with: moved).receive(on: DispatchQueue.main).sink { [weak self] in
            MainActor.assumeIsolated { if let self { update(self.build()) } }
        }
    }

    func build() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(disabled("Субтитры"))
        if controller.options.isEmpty {
            menu.addItem(disabled(controller.isLoading ? "Загружаем…" : "Для этого видео субтитров нет"))
        } else {
            let off = item("Выключены", #selector(choose))
            off.state = controller.selectedID == nil ? .on : .off
            menu.addItem(off)
            for option in controller.options {
                let item = item(option.label, #selector(choose))
                item.representedObject = option.id
                item.state = controller.selectedID == option.id ? .on : .off
                menu.addItem(item)
            }
            if controller.isLoading { menu.addItem(disabled("Загружаем…")) }
        }
        if controller.failed { menu.addItem(disabled("Не удалось загрузить субтитры")) }
        menu.addItem(.separator())
        menu.addItem(item("Открыть файл субтитров…", #selector(openFile)))
        let reset = item("Вернуть на место", #selector(resetPlace))
        reset.isEnabled = controller.position != .standard
        menu.addItem(reset)
        return menu
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    @objc private func choose(_ sender: NSMenuItem) { controller.select(sender.representedObject as? String) }
    @objc private func openFile() { controller.chooseFile() }
    @objc private func resetPlace() { controller.resetPosition() }
}

/// Draws the current line over a video. In the player window the text is dragged
/// by itself and the bare picture drags the window; AVKit's panel lies above and
/// keeps its own clicks. The mini player passes the mouse through.
final class SubtitleOverlayView: NSView {
    private let controller: SubtitleController
    private let label: SubtitleLabel
    private let minimumFont: CGFloat
    private let draggable: Bool
    private var observations: Set<AnyCancellable> = []
    private var currentText: String?

    /// Lifts the line above controls that cover the bottom of the picture.
    var bottomInset: CGFloat = 0 { didSet { if bottomInset != oldValue { needsLayout = true } } }

    init(controller: SubtitleController, draggable: Bool, minimumFont: CGFloat) {
        self.controller = controller
        self.draggable = draggable
        self.minimumFont = minimumFont
        label = SubtitleLabel(draggable: draggable)
        super.init(frame: .zero)
        label.isHidden = true
        addSubview(label)
        label.onDrag = { [weak self] point in self?.drag(to: point) }
        label.onDragEnd = { [weak self] in
            self?.controller.savePosition()
            self?.refresh()
        }
        label.onDoubleClick = { [weak self] in self?.controller.resetPosition() }
        controller.$text.sink { [weak self] text in
            MainActor.assumeIsolated {
                self?.currentText = text
                self?.refresh()
            }
        }.store(in: &observations)
        controller.$position.sink { [weak self] _ in
            MainActor.assumeIsolated { self?.needsLayout = true }
        }.store(in: &observations)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func detach() { observations = [] }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard draggable, let superview else { return nil }
        let point = convert(point, from: superview)
        if !label.isHidden, label.frame.contains(point) { return label }
        return bounds.contains(point) ? self : nil
    }

    /// AVKit swallows presses on the picture, so the window is moved from here.
    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 1, let window, !window.styleMask.contains(.fullScreen) else {
            return super.mouseDown(with: event)
        }
        window.performDrag(with: event)
    }

    /// The line under the pointer stays until the drag ends.
    private func refresh() {
        guard !label.isDragging else { return }
        if let currentText { label.text = currentText }
        label.isHidden = currentText == nil
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard !label.isHidden, bounds.width > 0, bounds.height > 0 else { return }
        label.fontSize = SubtitlePosition.fontSize(height: bounds.height, minimum: minimumFont)
        let size = label.size(maxWidth: bounds.width * 0.84)
        var frame = (draggable ? controller.position : .standard).frame(for: size, in: bounds.size)
        frame.origin.y = max(frame.origin.y, min(bottomInset, bounds.height - size.height))
        label.frame = frame
        if draggable { window?.invalidateCursorRects(for: label) }
    }

    private func drag(to point: CGPoint) {
        controller.move(to: .dragged(to: point, size: label.frame.size, in: bounds.size))
        needsLayout = true
        layoutSubtreeIfNeeded()
    }
}

private final class SubtitleLabel: NSView {
    private static let padding = NSSize(width: 10, height: 5)

    var text = "" { didSet { if text != oldValue { needsDisplay = true } } }
    var fontSize: CGFloat = 15 { didSet { if fontSize != oldValue { needsDisplay = true } } }
    var onDrag: ((CGPoint) -> Void)?
    var onDragEnd: (() -> Void)?
    var onDoubleClick: (() -> Void)?
    private(set) var isDragging = false
    private let draggable: Bool
    private var grab = CGPoint.zero
    private var moved = false

    init(draggable: Bool) {
        self.draggable = draggable
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func accessibilityValue() -> Any? { text }

    private var attributed: NSAttributedString {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        return NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.white, .paragraphStyle: style,
        ])
    }

    func size(maxWidth: CGFloat) -> CGSize {
        let limit = NSSize(width: max(1, maxWidth - Self.padding.width * 2), height: .greatestFiniteMagnitude)
        let text = attributed.boundingRect(with: limit, options: [.usesLineFragmentOrigin, .usesFontLeading])
        return CGSize(width: ceil(text.width) + Self.padding.width * 2, height: ceil(text.height) + Self.padding.height * 2)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.55).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6).fill()
        attributed.draw(with: bounds.insetBy(dx: Self.padding.width, dy: Self.padding.height),
                        options: [.usesLineFragmentOrigin, .usesFontLeading])
    }

    // MARK: Dragging

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { draggable }

    override func resetCursorRects() {
        if draggable { addCursorRect(bounds, cursor: isDragging ? .closedHand : .openHand) }
    }

    /// The grip is kept relative to the bottom center: that is what is stored,
    /// and a new line of another width does not shift it.
    override func mouseDown(with event: NSEvent) {
        guard let superview else { return }
        if event.clickCount == 2 { onDoubleClick?(); return }
        let point = superview.convert(event.locationInWindow, from: nil)
        grab = CGPoint(x: frame.midX - point.x, y: frame.minY - point.y)
        isDragging = true
        moved = false
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging, let superview else { return }
        let point = superview.convert(event.locationInWindow, from: nil)
        moved = true
        NSCursor.closedHand.set()
        onDrag?(CGPoint(x: point.x + grab.x, y: point.y + grab.y))
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        if moved { NSCursor.openHand.set() }
        onDragEnd?()
        window?.invalidateCursorRects(for: self)
    }
}
