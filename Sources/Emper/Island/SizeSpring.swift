import AppKit
import SwiftUI

/// Drives the island shape's open/close spring by hand at most 60 times a second (Pang 0.2.0).
///
/// A SwiftUI spring runs at the display's own rate: 120 fps on a ProMotion Retina screen, where every frame
/// also has 4x the pixels of a 1x screen. Measured on the built-in Retina with the top Emper opening and
/// closing every 2 s: WindowServer GPU averaged ~15% (peaks ~41%) with the SwiftUI spring and ~11% (peaks
/// ~28%) here, the same as 0.1.3. Same spring curve; a 60-Hz display link steps it, so on a 60-Hz screen
/// nothing changes. `model.size` stays the target (hover, hitbox and tests read it); the view draws
/// `model.drawSize`. EMPER_FPS120=1 brings back the SwiftUI spring for comparisons.
@MainActor
final class SizeSpring: NSObject {
    static let native = ProcessInfo.processInfo.environment["EMPER_FPS120"] != nil

    private let model: IslandModel
    private weak var host: NSView?
    private var link: CADisplayLink?
    private var velocity = CGVector.zero
    private var last: CFTimeInterval = 0

    var isRunning: Bool { link != nil }
    var onSettle: (() -> Void)?

    init(model: IslandModel, host: NSView?) {
        self.model = model
        self.host = host
    }

    func go(to target: CGSize) {
        // First size, or the SwiftUI path: no hand-driven motion.
        if Self.native || model.drawSize == .zero || host?.window == nil {
            stop()
            if Self.native { model.drawSize = target } else { jump(to: target) }
            return
        }
        if link == nil {
            guard let l = host?.displayLink(target: self, selector: #selector(tick(_:))) else { jump(to: target); return }
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            l.add(to: .main, forMode: .common)
            link = l
            last = 0
        }
        link?.isPaused = false
    }

    /// Straight to `target` with no spring: Pencil-mode resize drags, where the Emper follows the pointer.
    func snap(to target: CGSize) {
        stop()
        jump(to: target)
    }

    private func jump(to target: CGSize) {
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) { model.drawSize = target }
    }

    func stop() {
        link?.invalidate()
        link = nil
        velocity = .zero
    }

    @objc private func tick(_ l: CADisplayLink) {
        let target = model.size
        // Real time since the last step (a dropped frame still lands where the spring would be).
        let dt = last == 0 ? 1.0 / 60 : min(max(l.timestamp - last, 1.0 / 240), 1.0 / 20)
        last = l.timestamp
        let p = model.isExpanded || model.isLive ? IslandMotion.expandSpring : IslandMotion.collapseSpring
        let w = 2 * Double.pi / p.response, k = w * w, c = 2 * p.damping * w
        var cur = model.drawSize
        let n = 8, h = dt / Double(n)
        for _ in 0..<n {
            velocity.dx += (k * (target.width - cur.width) - c * velocity.dx) * h
            velocity.dy += (k * (target.height - cur.height) - c * velocity.dy) * h
            cur.width += velocity.dx * h
            cur.height += velocity.dy * h
        }
        // The bouncy close overshoots past a thin target (a 4-5 pt edge line could go below 0, and the shape
        // draws nothing at 0): hold 1 pt and drop the inward speed there.
        // (A 0 target keeps 0 as the floor, so the spring can still settle there.)
        let lw = min(1, target.width), lh = min(1, target.height)
        if cur.width < lw { cur.width = lw; velocity.dx = max(velocity.dx, 0) }
        if cur.height < lh { cur.height = lh; velocity.dy = max(velocity.dy, 0) }
        let settled = abs(cur.width - target.width) < 0.25 && abs(cur.height - target.height) < 0.25
            && abs(velocity.dx) < 4 && abs(velocity.dy) < 4
        if settled { cur = target; stop() }
        jump(to: cur)
        if settled { onSettle?() }
    }
}
