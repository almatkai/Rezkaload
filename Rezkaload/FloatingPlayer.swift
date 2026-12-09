import AppKit
import AVFoundation

/// The app's own Picture in Picture. The system PIP window is drawn by a
/// separate macOS process, so the app cannot move it with gestures; this panel
/// is ours: it floats above every app and Space, two fingers on the trackpad
/// move it (like Arc), a pinch resizes it, the mouse drags it.
@MainActor
final class FloatingPlayerController {
    private static let frameKey = "floatingPlayerFrame"

    private let player: AVPlayer
    private let subtitles: SubtitleController
    private let onReturn: () -> Void
    private let onClose: () -> Void
    private let onTransport: (String, Double?) -> Bool
    private var panel: NSPanel?

    init(player: AVPlayer, subtitles: SubtitleController, onReturn: @escaping () -> Void, onClose: @escaping () -> Void,
         onTransport: @escaping (String, Double?) -> Bool = { _, _ in false }) {
        self.player = player
        self.subtitles = subtitles
        self.onReturn = onReturn
        self.onClose = onClose
        self.onTransport = onTransport
    }

    func show() {
        guard panel == nil, let main = NSScreen.main ?? NSScreen.screens.first else { return }
        let aspect = videoAspect
        let screens = NSScreen.screens.map(\.visibleFrame)
        // It reopens where the user left it last time.
        let saved = UserDefaults.standard.string(forKey: Self.frameKey).map(NSRectFromString)
        let frame = if let saved, screens.contains(where: { $0.intersects(saved) }) {
            FloatingWindowGeometry.resized(saved, scale: 1, aspect: aspect, screens: screens)
        } else {
            FloatingWindowGeometry.initial(aspect: aspect, screen: main.visibleFrame)
        }

        let content = FloatingPlayerView(player: player, subtitles: subtitles, aspect: aspect)
        content.onReturn = onReturn
        content.onClose = onClose
        content.onTransport = onTransport
        let panel = FloatingPlayerPanel(frame: frame)
        panel.contentView = content
        panel.contentAspectRatio = NSSize(width: aspect, height: 1)
        panel.contentMinSize = NSSize(width: FloatingWindowGeometry.minWidth,
                                      height: FloatingWindowGeometry.minWidth / aspect)
        panel.orderFrontRegardless()
        self.panel = panel
    }

    func close() {
        guard let panel else { return }
        self.panel = nil
        UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: Self.frameKey)
        (panel.contentView as? FloatingPlayerView)?.detach()
        panel.close()
    }

    private var videoAspect: CGFloat {
        guard let size = player.currentItem?.presentationSize, size.width > 0, size.height > 0 else { return 16 / 9 }
        return size.width / size.height
    }
}

/// Borderless, never activates the app and never takes the keyboard, so
/// dragging it does not interrupt typing in another app.
private final class FloatingPlayerPanel: NSPanel {
    init(frame: CGRect) {
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel, .resizable],
                   backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        animationBehavior = .utilityWindow
    }
}

private final class FloatingPlayerView: NSView {
    var onReturn: (() -> Void)?
    var onClose: (() -> Void)?
    var onTransport: ((String, Double?) -> Bool)?

    private let player: AVPlayer
    private let playerLayer: AVPlayerLayer
    private let subtitles: SubtitleOverlayView
    private let controls = NSView()
    private let elapsed = FloatingPlayerView.timeLabel()
    private let remaining = FloatingPlayerView.timeLabel()
    private let seekBar = SeekBar()
    private var playButton: NSButton!
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var hideControls: DispatchWorkItem?

    init(player: AVPlayer, subtitles controller: SubtitleController, aspect: CGFloat) {
        self.player = player
        subtitles = SubtitleOverlayView(controller: controller, draggable: false, minimumFont: 11)
        playerLayer = AVPlayerLayer(player: player)
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        playerLayer.videoGravity = .resizeAspect
        layer?.addSublayer(playerLayer)
        subtitles.autoresizingMask = [.width, .height]
        subtitles.frame = bounds
        addSubview(subtitles)
        buildControls()

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateTime() }
        }
        statusObservation = player.observe(\.timeControlStatus, options: [.initial]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.updatePlayButton() }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func detach() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        statusObservation = nil
        hideControls?.cancel()
        playerLayer.player = nil
        subtitles.detach()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }

    // MARK: Gestures

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Two fingers move the window with the fingers, momentum included. The
    /// pointer travels with it, so the rest of the gesture stays on the player.
    override func scrollWheel(with event: NSEvent) {
        // A mouse wheel only scrolls vertically; mouse users drag the window instead.
        guard event.hasPreciseScrollingDeltas, let window else { return }
        let old = window.frame
        let new = FloatingWindowGeometry.moved(
            old, scrollDeltaX: event.scrollingDeltaX, scrollDeltaY: event.scrollingDeltaY,
            natural: event.isDirectionInvertedFromDevice, screens: NSScreen.screens.map(\.visibleFrame)
        )
        guard new.origin != old.origin else { return }
        window.setFrameOrigin(new.origin)
        movePointer(by: CGVector(dx: new.minX - old.minX, dy: new.minY - old.minY), within: old)
    }

    override func magnify(with event: NSEvent) {
        guard let window else { return }
        let size = window.contentAspectRatio
        let frame = FloatingWindowGeometry.resized(
            window.frame, scale: 1 + event.magnification, aspect: size.width / max(size.height, 1),
            screens: NSScreen.screens.map(\.visibleFrame)
        )
        window.setFrame(frame, display: true)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onReturn?()
        } else {
            window?.performDrag(with: event)
        }
    }

    private func movePointer(by offset: CGVector, within frame: CGRect) {
        let mouse = NSEvent.mouseLocation
        guard frame.contains(mouse), let primary = NSScreen.screens.first else { return }
        // Quartz puts the origin at the top-left of the primary display.
        CGWarpMouseCursorPosition(CGPoint(x: mouse.x + offset.dx, y: primary.frame.maxY - (mouse.y + offset.dy)))
        // A warp freezes the physical pointer for a moment; release it right away.
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    // MARK: Controls

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { showControls() }
    override func mouseMoved(with event: NSEvent) { showControls() }
    override func mouseExited(with event: NSEvent) { setControlsVisible(false) }

    /// Controls appear on hover and fade out after a pause while the video plays.
    private func showControls() {
        setControlsVisible(true)
        hideControls?.cancel()
        let hide = DispatchWorkItem { [weak self] in
            guard let self, self.player.timeControlStatus != .paused, !self.seekBar.isTracking else { return }
            self.setControlsVisible(false)
        }
        hideControls = hide
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: hide)
    }

    private func setControlsVisible(_ visible: Bool) {
        guard visible != (controls.alphaValue > 0) else { return }
        subtitles.bottomInset = visible ? 34 : 0 // above the timeline
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            controls.animator().alphaValue = visible ? 1 : 0
        }
    }

    private func buildControls() {
        controls.wantsLayer = true
        controls.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.25).cgColor
        controls.alphaValue = 0
        controls.translatesAutoresizingMaskIntoConstraints = false
        addSubview(controls)

        let close = roundButton("xmark", size: 28, tip: "Закрыть", action: #selector(closeTapped)).container
        let back = roundButton("pip.exit", size: 28, tip: "Вернуть в окно", action: #selector(returnTapped)).container
        let rewind = roundButton("gobackward.10", size: 36, tip: "Назад 10 с", action: #selector(rewindTapped)).container
        let play = roundButton("pause.fill", size: 46, tip: "Пауза", action: #selector(playTapped))
        playButton = play.button
        let forward = roundButton("goforward.10", size: 36, tip: "Вперёд 10 с", action: #selector(forwardTapped)).container

        let center = NSStackView(views: [rewind, play.container, forward])
        center.spacing = 14
        seekBar.onSeek = { [weak self] fraction in self?.seek(to: fraction) }
        let timeline = NSStackView(views: [elapsed, seekBar, remaining])
        timeline.spacing = 8
        elapsed.setContentHuggingPriority(.required, for: .horizontal)
        remaining.setContentHuggingPriority(.required, for: .horizontal)

        for view in [close, back, center, timeline] {
            view.translatesAutoresizingMaskIntoConstraints = false
            controls.addSubview(view)
        }
        NSLayoutConstraint.activate([
            controls.leadingAnchor.constraint(equalTo: leadingAnchor),
            controls.trailingAnchor.constraint(equalTo: trailingAnchor),
            controls.topAnchor.constraint(equalTo: topAnchor),
            controls.bottomAnchor.constraint(equalTo: bottomAnchor),
            close.leadingAnchor.constraint(equalTo: controls.leadingAnchor, constant: 10),
            close.topAnchor.constraint(equalTo: controls.topAnchor, constant: 10),
            back.trailingAnchor.constraint(equalTo: controls.trailingAnchor, constant: -10),
            back.topAnchor.constraint(equalTo: controls.topAnchor, constant: 10),
            center.centerXAnchor.constraint(equalTo: controls.centerXAnchor),
            center.centerYAnchor.constraint(equalTo: controls.centerYAnchor),
            timeline.leadingAnchor.constraint(equalTo: controls.leadingAnchor, constant: 12),
            timeline.trailingAnchor.constraint(equalTo: controls.trailingAnchor, constant: -12),
            timeline.bottomAnchor.constraint(equalTo: controls.bottomAnchor, constant: -10),
            seekBar.heightAnchor.constraint(equalToConstant: 14),
        ])
    }

    private func roundButton(_ symbol: String, size: CGFloat, tip: String, action: Selector) -> (container: NSView, button: NSButton) {
        let blur = NSVisualEffectView()
        blur.appearance = NSAppearance(named: .darkAqua)
        blur.material = .hudWindow
        blur.blendingMode = .withinWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = size / 2
        blur.layer?.masksToBounds = true

        let button = FirstMouseButton(image: Self.symbol(symbol, size: size), target: self, action: action)
        button.isBordered = false
        button.contentTintColor = .white
        button.toolTip = tip
        button.translatesAutoresizingMaskIntoConstraints = false
        blur.addSubview(button)
        NSLayoutConstraint.activate([
            blur.widthAnchor.constraint(equalToConstant: size),
            blur.heightAnchor.constraint(equalToConstant: size),
            button.leadingAnchor.constraint(equalTo: blur.leadingAnchor),
            button.trailingAnchor.constraint(equalTo: blur.trailingAnchor),
            button.topAnchor.constraint(equalTo: blur.topAnchor),
            button.bottomAnchor.constraint(equalTo: blur.bottomAnchor),
        ])
        return (blur, button)
    }

    private static func symbol(_ name: String, size: CGFloat) -> NSImage {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage()
        return image.withSymbolConfiguration(.init(pointSize: size * 0.42, weight: .semibold)) ?? image
    }

    private static func timeLabel() -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        label.textColor = NSColor.white.withAlphaComponent(0.85)
        return label
    }

    @objc private func closeTapped() { onClose?() }
    @objc private func returnTapped() { onReturn?() }
    @objc private func rewindTapped() { skip(-10) }
    @objc private func forwardTapped() { skip(10) }

    @objc private func playTapped() {
        if onTransport?("toggle", nil) == true { return }
        if player.timeControlStatus == .paused { player.play() } else { player.pause() }
    }

    private func skip(_ seconds: Double) {
        let target = max(0, player.currentTime().seconds + seconds)
        if onTransport?("seek", target) == true { return }
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        updateTime()
    }

    private func seek(to fraction: Double) {
        guard let duration = player.currentItem?.duration.seconds, duration.isFinite, duration > 0 else { return }
        if onTransport?("seek", duration * fraction) == true { return }
        player.seek(to: CMTime(seconds: duration * fraction, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
        showControls()
    }

    private func updatePlayButton() {
        let paused = player.timeControlStatus == .paused
        playButton.image = Self.symbol(paused ? "play.fill" : "pause.fill", size: 46)
        playButton.toolTip = paused ? "Смотреть" : "Пауза"
    }

    private func updateTime() {
        let position = max(0, player.currentTime().seconds)
        guard position.isFinite else { return }
        elapsed.stringValue = PlaybackResume.clock(position)
        guard let duration = player.currentItem?.duration.seconds, duration.isFinite, duration > 0 else { return }
        remaining.stringValue = "−" + PlaybackResume.clock(max(0, duration - position))
        if !seekBar.isTracking { seekBar.fraction = position / duration }
    }
}

private final class FirstMouseButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// A thin timeline: click or drag to jump.
private final class SeekBar: NSView {
    var fraction: Double = 0 { didSet { needsDisplay = true } }
    var onSeek: ((Double) -> Void)?
    private(set) var isTracking = false

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let track = NSRect(x: 0, y: bounds.midY - 2.5, width: bounds.width, height: 5)
        NSColor.white.withAlphaComponent(0.3).setFill()
        NSBezierPath(roundedRect: track, xRadius: 2.5, yRadius: 2.5).fill()
        var played = track
        played.size.width = track.width * min(max(fraction, 0), 1)
        NSColor.white.setFill()
        NSBezierPath(roundedRect: played, xRadius: 2.5, yRadius: 2.5).fill()
    }

    override func mouseDown(with event: NSEvent) {
        isTracking = true
        track(event)
    }

    override func mouseDragged(with event: NSEvent) { track(event) }

    override func mouseUp(with event: NSEvent) {
        track(event)
        isTracking = false
        onSeek?(fraction)
    }

    private func track(_ event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        fraction = Double(min(max(x / max(bounds.width, 1), 0), 1))
    }
}
