import AppKit

/// Main-thread, per-flight animation clock. The rail owns the current
/// endpoint and can replace it without replacing this clock. Explicit
/// tracking mode lets the animation run during AppKit mouse tracking.
final class RailPreviewFlight: NSAnimation {
    static let length: TimeInterval = 0.160
    var tick: (@MainActor (RailPreviewFlight, NSAnimation.Progress) -> Void)?

    override var runLoopModesForAnimating: [RunLoop.Mode]? { [.default, .eventTracking] }

    override var currentProgress: NSAnimation.Progress {
        get { super.currentProgress }
        set {
            super.currentProgress = newValue
            MainActor.assumeIsolated {
                tick?(self, newValue >= 1 ? 1 : max(0, min(1, currentValue)))
            }
        }
    }

    /// Interpolate the actual panel rectangle, not an animation proxy's
    /// model value, so retargets start from the last painted rectangle.
    static func frame(from start: NSRect, to end: NSRect, progress: Progress) -> NSRect {
        let t = CGFloat(progress)
        func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * t }
        return NSRect(x: mix(start.minX, end.minX), y: mix(start.minY, end.minY),
                      width: mix(start.width, end.width), height: mix(start.height, end.height))
    }
}
