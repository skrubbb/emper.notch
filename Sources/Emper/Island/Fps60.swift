import SwiftUI

/// Steps a SwiftUI animation at most 60 times a second (exp-60fps).
///
/// SwiftUI samples an animation on every display frame: 120 times a second on a ProMotion Retina screen. This
/// wrapper rounds the time it is sampled at down to the last 1/60 s step, so two 120-Hz frames in a row get the
/// same value and SwiftUI has nothing new to draw on the second one. Same curve and duration; on a 60-Hz
/// screen each frame already lands on its own step. EMPER_FPS120=1 turns it off for comparisons.
struct Fps60: CustomAnimation {
    nonisolated static let off = ProcessInfo.processInfo.environment["EMPER_FPS120"] != nil
    let base: Animation

    func animate<V: VectorArithmetic>(value: V, time: TimeInterval, context: inout AnimationContext<V>) -> V? {
        // +0.25 step: 60-Hz frames that land a hair early (timer jitter) still count as their own step.
        base.animate(value: value, time: ((time * 60) + 0.25).rounded(.down) / 60, context: &context)
    }

    func velocity<V: VectorArithmetic>(value: V, time: TimeInterval, context: AnimationContext<V>) -> V? {
        base.velocity(value: value, time: time, context: context)
    }

    func shouldMerge<V: VectorArithmetic>(previous: Animation, value: V, time: TimeInterval,
                                          context: inout AnimationContext<V>) -> Bool {
        base.shouldMerge(previous: previous, value: value, time: time, context: &context)
    }
}

extension Animation {
    /// This animation, stepped at most 60 times a second (see `Fps60`).
    var fps60: Animation { Fps60.off ? self : Animation(Fps60(base: self)) }
}
