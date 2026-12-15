import AppKit
import QuartzCore

// MARK: - Motion: the springs, display-synced stepping and small Core Animation helpers the whole island uses.

/// A spring the way Apple describes one: `response` is the period of one swing in seconds, `damping` how much of that swing
/// is damped away (1 = settles without overshoot, lower = bouncier).
struct SpringSpec: Equatable {
    var response: CGFloat
    var damping: CGFloat
    var stiffness: CGFloat { let w = 2 * .pi / response; return w * w }
    var friction: CGFloat { 4 * .pi * damping / response }

    // the island's shape
    static let open = SpringSpec(response: 0.42, damping: 0.78)       // a card unfolding: a hint of bounce
    static let compact = SpringSpec(response: 0.40, damping: 0.86)    // back to the wings
    static let close = SpringSpec(response: 0.42, damping: 1)         // folding into the notch: no bounce (it would bite into it)
    static let peek = SpringSpec(response: 0.24, damping: 0.66)       // under the pointer: quick, with a little life
    static let unpeek = SpringSpec(response: 0.28, damping: 0.96)     // the pointer left
    static let press = SpringSpec(response: 0.24, damping: 0.86)
    static let swell = SpringSpec(response: 0.24, damping: 0.70)      // under the pointer on the notch
    static let unswell = SpringSpec(response: 0.32, damping: 0.90)
    static let lockSnap = SpringSpec(response: 0.28, damping: 0.50)   // pinned: snaps back like a sticker pressed on
    // what is inside it
    static let dial = SpringSpec(response: 0.36, damping: 1)          // the wheel coasting onto an activity: no wobble
    static let travel = SpringSpec(response: 0.40, damping: 0.84)     // a picture or icon moving to a new place
    static let pop = SpringSpec(response: 0.28, damping: 0.55)        // a released button
}

/// One spring channel, solved exactly: the same motion at any frame rate, however long a frame took, and a change of target
/// keeps the current speed.
struct SpringV {
    var cur: CGFloat = 0, vel: CGFloat = 0, tgt: CGFloat = 0
    /// Advances by `dt` seconds with stiffness `k` and friction `c` (unit mass).
    mutating func step(_ dt: CGFloat, _ k: CGFloat, _ c: CGFloat) {
        let x0 = cur - tgt, v0 = vel
        let w0 = k.squareRoot(), z = c / (2 * w0)
        let x: CGFloat, v: CGFloat
        if z < 0.9999 {                                           // under-damped: swings past and back
            let wd = w0 * (1 - z * z).squareRoot(), e = exp(-z * w0 * dt), cs = cos(wd * dt), sn = sin(wd * dt)
            x = e * (x0 * cs + (v0 + z * w0 * x0) / wd * sn)
            v = e * (v0 * cs - (z * w0 * v0 + w0 * w0 * x0) / wd * sn)
        } else if z <= 1.0001 {                                   // critically damped
            let e = exp(-w0 * dt), b = v0 + w0 * x0
            x = e * (x0 + b * dt)
            v = e * (v0 - w0 * b * dt)
        } else {                                                  // over-damped
            let s = w0 * (z * z - 1).squareRoot(), r1 = -z * w0 + s, r2 = -z * w0 - s
            let c2 = (v0 - r1 * x0) / (r2 - r1), c1 = x0 - c2
            let e1 = exp(r1 * dt), e2 = exp(r2 * dt)
            x = c1 * e1 + c2 * e2
            v = c1 * r1 * e1 + c2 * r2 * e2
        }
        cur = tgt + x; vel = v
    }
    var settled: Bool { abs(cur - tgt) < 0.1 && abs(vel) < 2 }
    mutating func snap() { cur = tgt; vel = 0 }
    mutating func jump(_ v: CGFloat) { cur = v; tgt = v; vel = 0 }
}

enum Motion {
    static var reduce: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    /// ProMotion: up to 120 frames a second while something moves (a 60Hz screen simply runs at 60).
    static let frameRate = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
    static let appear = CAMediaTimingFunction(controlPoints: 0.2, 0, 0, 1)      // quick start, long soft landing
    static let leave = CAMediaTimingFunction(controlPoints: 0.4, 0, 1, 1)       // eases away
    static let ease = CAMediaTimingFunction(name: .easeInEaseOut)
    static let linear = CAMediaTimingFunction(name: .linear)

    static func spring(_ keyPath: String, _ spec: SpringSpec) -> CASpringAnimation {
        let a = CASpringAnimation(keyPath: keyPath)
        a.mass = 1; a.stiffness = spec.stiffness; a.damping = spec.friction
        a.duration = a.settlingDuration
        return a
    }
}

/// Seconds a display-linked step advances: from the previous frame's target to this one, so a dropped frame is caught up
/// with instead of slowing the motion down. Clamped, so a long stall does not teleport.
func frameDelta(_ link: CADisplayLink, _ last: inout CFTimeInterval?) -> CGFloat {
    let dt = link.targetTimestamp - (last ?? link.timestamp)
    last = link.targetTimestamp
    return CGFloat(min(max(dt, 1.0 / 240), 1.0 / 20))
}

/// Calls a closure on every refresh of the view's screen until it reports that it has come to rest. (A plain timer drifts
/// against the screen's refresh and judders.)
final class FrameDriver: NSObject {
    private var link: CADisplayLink?
    private var last: CFTimeInterval?
    private var body: ((CGFloat, CADisplayLink) -> Bool)?
    var running: Bool { link != nil }

    /// `body` gets the frame's duration and returns true when it is done. False: there is no screen to follow (the view is
    /// in no window), so the caller should jump to the end.
    @discardableResult func start(in view: NSView, rate: CAFrameRateRange = Motion.frameRate,
                                  _ body: @escaping (CGFloat, CADisplayLink) -> Bool) -> Bool {
        guard view.window != nil else { return false }
        self.body = body
        if link == nil {
            let l = view.displayLink(target: self, selector: #selector(tick(_:)))
            l.preferredFrameRateRange = rate
            l.add(to: .main, forMode: .common)
            link = l; last = nil
        }
        return true
    }
    func stop() { link?.invalidate(); link = nil; last = nil; body = nil }
    @objc private func tick(_ l: CADisplayLink) {
        if body?(frameDelta(l, &last), l) ?? true { stop() }
    }
}

// MARK: - Core Animation helpers for views (all of them layer-backed)

extension NSView {
    /// A view just added to a window gets its layer only at the next display; an animation needs it now.
    var motionLayer: CALayer? {
        if layer == nil && window != nil { wantsLayer = true }
        return layer
    }

    /// Sets `alphaValue` at once (hit testing follows immediately) and eases what is on screen there from wherever it is
    /// (`start`: from that instead, for a view that is only just coming in).
    func fade(to alpha: CGFloat, duration: TimeInterval, delay: TimeInterval = 0, timing: CAMediaTimingFunction = Motion.ease, from start: Float? = nil) {
        let layer = motionLayer
        let from = start ?? layer?.presentation()?.opacity ?? Float(alphaValue)
        layer?.removeAnimation(forKey: "fade")
        alphaValue = alpha
        guard duration > 0, let layer, abs(CGFloat(from) - alpha) > 0.001 else { return }
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = from; a.toValue = Float(alpha); a.duration = duration; a.timingFunction = timing
        if delay > 0 { a.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay; a.fillMode = .backwards }
        layer.add(a, forKey: "fade")
    }

    /// A short slide on top of wherever the view is: in from `offset` (`leaving: false`) or out towards it.
    func slide(dx: CGFloat = 0, dy: CGFloat = 0, leaving: Bool = false, duration: TimeInterval = 0.34, delay: TimeInterval = 0) {
        guard !Motion.reduce, let layer = motionLayer, dx != 0 || dy != 0 else { return }
        let offset = dx != 0 ? dx : dy
        let a = CABasicAnimation(keyPath: dx != 0 ? "transform.translation.x" : "transform.translation.y")
        a.fromValue = leaving ? 0 : offset; a.toValue = leaving ? offset : 0
        a.isAdditive = true
        a.duration = duration; a.timingFunction = leaving ? Motion.leave : Motion.appear
        if delay > 0 { a.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay; a.fillMode = .backwards }
        layer.add(a, forKey: "slide")
    }

    /// Where the view is drawn right now, in window coordinates, including animations in flight.
    var presentedRect: NSRect {
        guard let layer, let root = window?.contentView?.layer, let shown = layer.presentation(), let canvas = root.presentation()
        else { return convert(bounds, to: nil) }
        return shown.convert(shown.bounds, to: canvas)
    }

    /// The view already sits where it belongs; it appears to start at `source` (window coordinates) and springs home, so a
    /// picture that moves to another place is seen travelling there.
    /// - content: the part of the view that corresponds to `source` (a label's text, for instance); nil = the whole view
    /// - uniform: keep the aspect ratio (text must not be squashed)
    /// - parent: a transform the superview's sublayers are currently shown with (undone, so the start matches exactly)
    func travel(from source: NSRect, content: NSRect? = nil, uniform: Bool = false, parent: CGAffineTransform = .identity) {
        guard !Motion.reduce, let layer = motionLayer, let superview, source.width > 0, source.height > 0 else { return }
        let from = superview.convert(source, from: nil).applying(parent.inverted())
        let own = convert(content ?? bounds, to: superview)
        guard own.width > 0, own.height > 0 else { return }
        let sy = from.height / own.height
        let sx = uniform ? sy : from.width / own.width
        let origin = frame.origin                                  // AppKit's layers are anchored at the frame's origin
        let tx = from.midX - origin.x - sx * (own.midX - origin.x)
        let ty = from.midY - origin.y - sy * (own.midY - origin.y)
        guard abs(tx) > 0.5 || abs(ty) > 0.5 || abs(sx - 1) > 0.01 || abs(sy - 1) > 0.01 else { return }
        let a = Motion.spring("transform", .travel)
        a.fromValue = NSValue(caTransform3D: CATransform3DMakeAffineTransform(CGAffineTransform(a: sx, b: 0, c: 0, d: sy, tx: tx, ty: ty)))
        a.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        layer.add(a, forKey: "travel")
    }
}
