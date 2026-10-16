import AppKit
import AVKit
import SwiftUI

// Compiled with the production PlayerSurface. A white video must remain white
// when its real AVKit controls appear, both windowed and in full screen.
@main
@MainActor
struct PlayerBrightnessHarness {
    struct Failure: Error, CustomStringConvertible { let description: String }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let player = AVPlayer(url: URL(fileURLWithPath: CommandLine.arguments[1]))
        let window = NSWindow(contentRect: NSRect(x: 100, y: 120, width: 960, height: 540),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Rezkaload brightness regression"
        window.acceptsMouseMovedEvents = true
        window.contentView = NSHostingView(rootView: PlayerSurface(player: player))
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        player.play()

        Task { @MainActor in
            var result: Int32 = 0
            do {
                try await Task.sleep(for: .seconds(2))
                guard let root = window.contentView, let surface = findSurface(root) else {
                    throw Failure(description: "Production PlayerSurface did not create an AVPlayerView")
                }
                try await check(window: window, surface: surface, name: "windowed")
                PinchToFullScreen.allowFullScreen(window)
                window.toggleFullScreen(nil)
                try await Task.sleep(for: .seconds(2))
                guard window.styleMask.contains(.fullScreen) else {
                    throw Failure(description: "Window did not enter full screen")
                }
                try await check(window: window, surface: surface, name: "fullscreen")
            } catch {
                print("FAIL: \(error)")
                result = 1
            }
            if window.styleMask.contains(.fullScreen) {
                window.toggleFullScreen(nil)
                try? await Task.sleep(for: .seconds(1))
            }
            player.pause()
            fflush(stdout)
            exit(result)
        }
        app.run()
    }

    private static func findSurface(_ view: NSView) -> AVPlayerView? {
        if let surface = view as? AVPlayerView { return surface }
        return view.subviews.lazy.compactMap(findSurface).first
    }

    private static func visibleButtons(in view: NSView) -> Int {
        guard !view.isHidden, view.alphaValue > 0.01 else { return 0 }
        let own = view is NSButton && !view.bounds.isEmpty ? 1 : 0
        return own + view.subviews.reduce(0) { $0 + visibleButtons(in: $1) }
    }

    private static func check(window: NSWindow, surface: AVPlayerView, name: String) async throws {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        // Re-apply the production style to reveal its controls, then deliver the
        // same mouse movement AVKit receives when the user hovers over the movie.
        surface.controlsStyle = surface.controlsStyle
        let point = surface.convert(NSPoint(x: surface.bounds.midX, y: surface.bounds.midY), to: nil)
        let screenPoint = window.convertPoint(toScreen: point)
        let cursor = CGPoint(x: screenPoint.x, y: NSScreen.screens[0].frame.maxY - screenPoint.y)
        CGWarpMouseCursorPosition(cursor)
        CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: cursor, mouseButton: .left)?.post(tap: .cghidEventTap)
        let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil,
                                      eventNumber: 1, clickCount: 0, pressure: 0)!
        window.sendEvent(event)
        try await Task.sleep(for: .milliseconds(600))
        guard visibleButtons(in: surface) >= 3 else {
            throw Failure(description: "\(name): controls were not visible; brightness check would be inconclusive")
        }

        let path = URL(fileURLWithPath: CommandLine.arguments[2]).appendingPathComponent("\(name).png")
        let capture = Process()
        capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        capture.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", path.path]
        try capture.run()
        capture.waitUntilExit()
        guard capture.terminationStatus == 0,
              let bitmap = NSBitmapImageRep(data: try Data(contentsOf: path)),
              let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB) else {
            throw Failure(description: "\(name): screenshot unavailable; allow Screen Recording for the terminal")
        }
        let brightness = min(color.redComponent, color.greenComponent, color.blueComponent)
        guard brightness >= 0.97 else {
            throw Failure(description: "\(name): controls dimmed the white frame to \(Int(brightness * 100))%")
        }
        print("PASS: \(name), controls visible, white frame brightness \(Int((brightness * 100).rounded()))%")
    }
}
