import Foundation

/// Geometry of the floating mini player. Frames use AppKit screen coordinates
/// (y points up); `screens` are the visible frames of the connected displays.
enum FloatingWindowGeometry {
    static let minWidth: CGFloat = 240
    static let defaultWidth: CGFloat = 400
    static let margin: CGFloat = 16

    /// Two fingers on the trackpad move the window with the fingers. Scroll
    /// deltas describe content movement: with natural scrolling it follows the
    /// fingers, otherwise it moves against them. The window may straddle adjacent
    /// displays, but never leaves their visible area.
    static func moved(_ frame: CGRect, scrollDeltaX dx: CGFloat, scrollDeltaY dy: CGFloat,
                      natural: Bool, screens: [CGRect]) -> CGRect {
        let sign: CGFloat = natural ? 1 : -1
        // Scroll deltas point down, the screen's y axis points up.
        let target = frame.offsetBy(dx: dx * sign, dy: -dy * sign)
        // Clamping to one screen on every 2–5pt event traps the center at its
        // edge forever. Permit continuous movement when the screen union covers
        // the whole frame; subtract intersections to also handle mirrored screens.
        if covered(target, by: screens) { return target }
        guard let screen = screen(for: target, fallback: frame, screens: screens) else { return target }
        return clamped(target, to: screen)
    }

    /// A pinch scales the window around its center, keeping the video's aspect.
    static func resized(_ frame: CGRect, scale: CGFloat, aspect: CGFloat, screens: [CGRect]) -> CGRect {
        guard aspect > 0, let screen = screen(for: frame, fallback: frame, screens: screens) else { return frame }
        let maxWidth = max(minWidth, min(screen.width, screen.height * aspect))
        let width = min(max(frame.width * scale, minWidth), maxWidth)
        let height = width / aspect
        let result = CGRect(x: frame.midX - width / 2, y: frame.midY - height / 2, width: width, height: height)
        return clamped(result, to: screen)
    }

    /// The first appearance: the bottom-right corner of the main display, like the system PIP.
    static func initial(aspect: CGFloat, screen: CGRect) -> CGRect {
        let width = min(defaultWidth, screen.width - 2 * margin)
        let height = width / max(aspect, 0.1)
        return CGRect(x: screen.maxX - width - margin, y: screen.minY + margin, width: width, height: height)
    }

    static func clamped(_ frame: CGRect, to screen: CGRect) -> CGRect {
        var result = frame
        result.origin.x = min(max(frame.minX, screen.minX), screen.maxX - frame.width)
        result.origin.y = min(max(frame.minY, screen.minY), screen.maxY - frame.height)
        return result
    }

    private static func covered(_ frame: CGRect, by screens: [CGRect]) -> Bool {
        var remaining = [frame]
        for screen in screens {
            remaining = remaining.flatMap { rect -> [CGRect] in
                let cut = rect.intersection(screen)
                guard !cut.isNull, cut.width > 0, cut.height > 0 else { return [rect] }
                return [
                    CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: cut.minY - rect.minY),
                    CGRect(x: rect.minX, y: cut.maxY, width: rect.width, height: rect.maxY - cut.maxY),
                    CGRect(x: rect.minX, y: cut.minY, width: cut.minX - rect.minX, height: cut.height),
                    CGRect(x: cut.maxX, y: cut.minY, width: rect.maxX - cut.maxX, height: cut.height)
                ].filter { $0.width > 0 && $0.height > 0 }
            }
            if remaining.isEmpty { return true }
        }
        return false
    }

    private static func screen(for frame: CGRect, fallback: CGRect, screens: [CGRect]) -> CGRect? {
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let previous = CGPoint(x: fallback.midX, y: fallback.midY)
        return screens.first { $0.contains(center) } ?? screens.first { $0.contains(previous) } ?? screens.first
    }
}
