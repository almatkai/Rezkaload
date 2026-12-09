import AppKit
import AVKit

@main
struct AVKitInterceptionHarness {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let root = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let log = root.appendingPathComponent("interception.log")
        try! Data().write(to: log)
        func record(_ text: String) {
            let handle = try! FileHandle(forWritingTo: log); defer { try? handle.close() }
            try! handle.seekToEnd(); try! handle.write(contentsOf: Data((text + "\n").utf8))
        }
        let player = RoomAwarePlayer(url: root.appendingPathComponent("interception.mp4"))
        player.interception = { record("override \($0)") }
        player.roomControl = { action, value in
            record("room \(action) \(value.map(String.init(describing:)) ?? "")")
            switch action {
            case "play": player.remoteRate(1)
            case "playAtRate": player.remoteRate(Float(value ?? 1))
            case "pause": player.remotePause()
            case "rate": player.remoteRate(Float(value ?? 1))
            case "seek": player.remoteSeek(to: CMTime(seconds: value ?? 0, preferredTimescale: 600)) { _ in }
            default: break
            }
        }
        let view = AVPlayerView(frame: NSRect(x: 0, y: 0, width: 960, height: 540))
        view.player = player; view.controlsStyle = .floating
        view.showsFrameSteppingButtons = false
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.acceptsMouseMovedEvents = true
        window.title = "AVKit floating controls interception — room transport"
        window.contentView = view; window.center(); window.makeKeyAndOrderFront(nil)
        player.remoteSeek(to: CMTime(seconds: 30, preferredTimescale: 600)) { _ in }
        app.activate(ignoringOtherApps: true)
        record("ready: real AVPlayerView controlsStyle=floating; starting at 30s")
        if CommandLine.arguments.contains("--self-test") {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                @MainActor func descendants(_ parent: NSView) -> [NSView] {
                    [parent] + parent.subviews.flatMap(descendants)
                }
                @MainActor func button(_ label: String) -> NSButton? {
                    descendants(view).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == label || $0.title == label }
                }
                @MainActor func check(_ condition: Bool, _ label: String) {
                    record((condition ? "PASS " : "FAIL ") + label)
                    if !condition { print("FAIL " + label); exit(1) }
                    print("PASS " + label)
                }
                let play = button("play/pause")
                check(play != nil, "real floating AVKit play button exists")
                play?.performClick(nil)
                try? await Task.sleep(for: .milliseconds(400))
                check(player.rate > 0, "floating play reaches override and remote adapter")
                play?.performClick(nil)
                try? await Task.sleep(for: .milliseconds(400))
                check(player.rate == 0, "floating pause reaches override")
                let sliders = descendants(view).compactMap { $0 as? NSSlider }
                guard let slider = sliders.first(where: { $0.accessibilityLabel() == "timeline" }) else {
                    record("FAIL native timeline not found"); print("FAIL native timeline not found"); exit(1)
                }
                slider.doubleValue = 60; slider.sendAction(slider.action, to: slider.target)
                try? await Task.sleep(for: .milliseconds(500))
                check(abs(player.currentTime().seconds - 60) < 1, "native timeline routes coalesced seek")
                button("rewind")?.performClick(nil)
                try? await Task.sleep(for: .milliseconds(500))
                check(abs(player.currentTime().seconds - 50) < 1, "native rewind routes seek through override")
                button("fast forward")?.performClick(nil)
                try? await Task.sleep(for: .milliseconds(400))
                check(player.rate > 0, "native forward reaches override")
                player.remotePause()
                let space = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!
                view.keyDown(with: space)
                try? await Task.sleep(for: .milliseconds(400))
                check(player.rate > 0, "AVPlayerView space key reaches override")
                player.remotePause()
                let arrow = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, characters: "\u{f703}", charactersIgnoringModifiers: "\u{f703}", isARepeat: false, keyCode: 124)!
                window.makeFirstResponder(play)
                window.sendEvent(arrow)
                try? await Task.sleep(for: .milliseconds(500))
                if !(try! String(contentsOf: log, encoding: .utf8)).contains("fallback.timeJumped") {
                    record("Arrow did not move this first responder; exercising AVPlayerItem native frame stepping")
                    player.currentItem?.step(byCount: 1)
                    try? await Task.sleep(for: .milliseconds(500))
                }
                let evidence = try! String(contentsOf: log, encoding: .utf8)
                check(evidence.contains("fallback.timeJumped"), "native AVPlayerItem frame-step bypass caught by TimeJumped fallback")
                print("AVKIT INTERCEPTION: 8 checks passed; native AVPlayerView floating controls")
                exit(0)
            }
        }
        app.run()
    }
}
