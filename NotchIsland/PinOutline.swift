import AppKit

// MARK: - The outline that pins: dashes flowing along the top of the screen while a tap on the notch would pin the island,
// zipping into a solid line as it does.

/// What the outline along the top of the screen shows.
enum PinOutlineState: Equatable {
    case hidden
    case offer          // the pointer is on the notch: a tap would pin
    case pressing       // held down there: the dashes stretch
    case locked         // pinned: one solid line
    case loosening      // held down on a pinned notch: the line starts to break
}

/// One line from the left screen edge, round under the island, to the right screen edge (never across its top), in a
/// click-through window of its own that keeps one size: only the path inside it moves. Its motion runs on the render server,
/// and all of it runs left to right: the dashes flow that way, stream in that way, and zip shut (and open) that way.
final class PinOutline {
    let window: NSPanel
    /// After a pinning tap: when the closing line clicks shut (media time). nil once something else took over before that.
    private(set) var snapAt: CFTimeInterval?
    private(set) var state: PinOutlineState = .hidden
    private let root = CALayer()                   // fades the whole outline
    private let dashes = CAShapeLayer()            // the flowing dashed line
    private let seal = CAShapeLayer()              // the solid line zipping over it (stroke 0...end)
    private let flash = CAShapeLayer()             // the light that spreads as it clicks shut
    private var geometry: LockBorderGeometry?
    private var generation = 0                     // a newer change cancels what an older one meant to do later

    static let period: CGFloat = 14                               // dash + gap is always one period, so the flow keeps its pace
    private static let dash: CGFloat = 6
    static let flowPeriod: CFTimeInterval = 0.4                   // one period in 0.4s: 35pt a second, rightwards
    private static let width: CGFloat = 4                          // half of it shows beside the island (the rest is under it)
    static let zipDuration: CFTimeInterval = 0.26                  // a tap to pin: the line closes in this long, then 착

    /// The dash pattern `closed` of the way from separate dashes (0) to one line (1).
    static func pattern(closed: CGFloat) -> [NSNumber] {
        let d = dash + (period - dash) * min(max(closed, 0), 1)
        return [NSNumber(value: Double(d)), NSNumber(value: Double(period - d))]
    }

    init() {
        window = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.level = NSWindow.Level(rawValue: 399)              // just under the island
        window.backgroundColor = .clear; window.isOpaque = false; window.hasShadow = false
        window.ignoresMouseEvents = true                          // it covers the menu bar's top edge: never in the way
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        let view = NSView()
        view.wantsLayer = true
        window.contentView = view
        for l in [flash, dashes, seal] {
            l.fillColor = nil; l.lineCap = .round; l.lineWidth = Self.width
            root.addSublayer(l)
        }
        dashes.lineCap = .butt                  // round caps would grow each dash by the line width and close the gaps early
        dashes.lineDashPattern = Self.pattern(closed: 0)
        seal.strokeEnd = 0
        flash.opacity = 0
        root.opacity = 0
        view.layer?.addSublayer(root)
    }

    // MARK: geometry and colour

    func update(_ new: LockBorderGeometry) {
        guard new != geometry else { return }
        geometry = new
        let place = new.window ?? new.strip
        if window.frame != place { window.setFrame(place, display: false) }
        let island = new.island.offsetBy(dx: -new.strip.minX, dy: -new.strip.minY)       // in this window's coordinates
        let path = Self.outline(island: island, width: new.strip.width, height: new.strip.height, earL: new.earLeft, earR: new.earRight)
        let bounds = CGRect(origin: .zero, size: new.strip.size)
        // the shape layers only as big as the line (with room for its pulse and flash): while the dashes march, the window
        // server redraws no more than that. (Their coordinates stay the window's.)
        let box = path.boundingBoxOfPath.insetBy(dx: -12, dy: -12).intersection(bounds)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        root.anchorPoint = .zero; root.position = .zero; root.bounds = bounds
        root.setAffineTransform(CGAffineTransform(scaleX: new.scale, y: new.scale))
        for l in [flash, dashes, seal] { l.frame = box; l.bounds.origin = box.origin; l.path = path }
        CATransaction.commit()
    }

    /// The screen changed: build the path again next time.
    func invalidate() { geometry = nil }

    /// The line from the left screen edge, down round the island and back up, to the right screen edge: one path, so
    /// everything along it runs one way. `island` is in the window's coordinates (y up), its top on the screen's top edge.
    static func outline(island r: CGRect, width: CGFloat, height: CGFloat, earL: Bool, earR: Bool) -> CGPath {
        let t = earRadius(r.height)
        let tl = earL ? t : 0, tr = earR ? t : 0
        let b = max(0, min(bottomRadius(r.height), r.height - t, (r.width - tl - tr) / 2))
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 0, y: height))
        p.addLine(to: CGPoint(x: r.minX, y: height))
        if earL { p.addArc(center: CGPoint(x: r.minX, y: height - t), radius: t, startAngle: .pi / 2, endAngle: 0, clockwise: true) }
        p.addLine(to: CGPoint(x: r.minX + tl, y: r.minY + b))
        p.addArc(center: CGPoint(x: r.minX + tl + b, y: r.minY + b), radius: b, startAngle: .pi, endAngle: .pi * 1.5, clockwise: false)
        p.addLine(to: CGPoint(x: r.maxX - tr - b, y: r.minY))
        p.addArc(center: CGPoint(x: r.maxX - tr - b, y: r.minY + b), radius: b, startAngle: -.pi / 2, endAngle: 0, clockwise: false)
        p.addLine(to: CGPoint(x: r.maxX - tr, y: height - (earR ? t : 0)))
        if earR { p.addArc(center: CGPoint(x: r.maxX, y: height - t), radius: t, startAngle: .pi, endAngle: .pi / 2, clockwise: true) }
        p.addLine(to: CGPoint(x: width, y: height))
        return p
    }

    func setColor(_ color: CGColor) {
        guard dashes.strokeColor != color else { return }
        let blend = dashes.strokeColor != nil && window.isVisible      // a new track / card: blend into the new colour
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for l in [flash, dashes, seal] {
            if blend {
                let a = CABasicAnimation(keyPath: "strokeColor")
                a.fromValue = l.presentation()?.strokeColor ?? l.strokeColor; a.toValue = color
                a.duration = 0.5; a.timingFunction = Motion.ease
                l.add(a, forKey: "strokeColor")
            }
            l.strokeColor = color
        }
        CATransaction.commit()
    }

    // MARK: states

    /// Brings the outline to `next`. `tapped`: the user just pinned or unpinned with a click, so the line zips shut or open.
    func show(_ next: PinOutlineState, tapped: Bool = false) {
        guard next != state || tapped else { return }
        let old = state
        state = next
        generation += 1
        cancelSnap()                                  // let go of before it closed: no 착
        let wasSolid = old == .locked || old == .loosening
        if next == .hidden {
            if tapped && wasSolid {                  // unpinned with the pointer already gone: zip open, then fade
                unzip()
                morph(to: 0, duration: 0.32, timing: Motion.appear)
                flow(true)
                conceal(after: 0.3)
            } else { conceal(after: 0) }
            return
        }
        if old == .hidden { reveal(solid: next == .locked && !tapped, streamIn: next != .locked) }
        else { fade(to: 1, duration: 0.15) }
        switch next {
        case .offer:
            flow(true)
            tense(Self.width)
            if tapped && wasSolid { unzip() } else { open() }
            morph(to: 0, duration: tapped ? 0.34 : 0.22, timing: Motion.appear)
        case .pressing:
            flow(true)
            open()
            tense(Self.width * 1.25)                     // taut under the finger
            morph(to: 0.45, duration: 0.2, timing: Motion.appear)
        case .loosening:
            flow(true)
            dim(seal, to: 0.15, duration: 0.14)          // the dashes show through the line as it gives
            tense(Self.width * 1.25)
            morph(to: 0.55, duration: 0.14, timing: Motion.appear)
        case .locked:
            tense(Self.width)
            if tapped {                                  // the dashes stretch and a solid line zips along them: 착
                flow(true)
                zip(duration: Self.zipDuration)
                snap(at: CACurrentMediaTime() + Self.zipDuration)
                morph(to: 1, duration: 0.24, timing: CAMediaTimingFunction(controlPoints: 0.5, 0, 0.9, 0.6)) { [weak self] in self?.flow(false) }
            } else {                                     // back after Mission Control and the like: quietly
                setSeal(0, 1, opacity: 1)
                morph(to: 1, duration: 0.2, timing: Motion.ease) { [weak self] in self?.flow(false) }
            }
        case .hidden:
            break
        }
    }

    /// Mirroring or a locked screen: gone at once, with nothing left half way.
    func hideNow() {
        state = .hidden
        generation += 1
        snapAt = nil
        for l in [root, flash, dashes, seal] { l.removeAllAnimations() }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        root.opacity = 0
        CATransaction.commit()
        window.orderOut(nil)
    }

    private func reveal(solid: Bool, streamIn: Bool) {
        for l in [dashes, seal] { l.removeAllAnimations() }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        dashes.lineDashPattern = Self.pattern(closed: solid ? 1 : 0)
        for l in [dashes, seal] { l.lineWidth = Self.width }
        CATransaction.commit()
        setSeal(0, solid ? 1 : 0, opacity: 1)
        if !window.isVisible {
            window.orderFrontRegardless()
            makeSticky(window)                                    // stays put while Spaces slide, like the island
        }
        fade(to: 1, duration: 0.1)
        guard streamIn, !Motion.reduce else { return }
        let a = CABasicAnimation(keyPath: "strokeEnd")            // the dashes stream across from the left edge, quickly
        a.fromValue = 0; a.toValue = 1; a.duration = 0.3; a.timingFunction = Motion.appear
        dashes.add(a, forKey: "stream")
    }

    private func conceal(after delay: CFTimeInterval) {
        let mine = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.generation == mine else { return }
            self.fade(to: 0, duration: 0.2)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.22) { [weak self] in
                guard let self, self.generation == mine else { return }
                self.flow(false)
                self.window.orderOut(nil)                         // nothing invisible stays in the window list
            }
        }
    }

    // MARK: pieces of the motion

    private func setSeal(_ start: CGFloat, _ end: CGFloat, opacity: Float) {
        seal.removeAnimation(forKey: "zip")
        seal.removeAnimation(forKey: "dim")
        CATransaction.begin(); CATransaction.setDisableActions(true)
        seal.strokeStart = start; seal.strokeEnd = end; seal.opacity = opacity
        CATransaction.commit()
    }

    /// Animates one property of the seal from what is on screen.
    private func sweep(_ keyPath: String, from: CGFloat, to: CGFloat, duration: CFTimeInterval, timing: CAMediaTimingFunction) {
        guard !Motion.reduce, abs(from - to) > 0.001 else { return }
        let a = CABasicAnimation(keyPath: keyPath)
        a.fromValue = from; a.toValue = to; a.duration = duration; a.timingFunction = timing
        seal.add(a, forKey: "zip")
    }

    /// The solid line runs along the dashes from the left edge to the right.
    private func zip(duration: CFTimeInterval) {
        let end = seal.presentation()?.strokeEnd ?? seal.strokeEnd
        let start = seal.presentation()?.strokeStart ?? seal.strokeStart
        let from = start < 0.001 ? end : 0                        // (reversing an unzip starts over from the left)
        dissolveIfStill()
        setSeal(0, 1, opacity: 1)
        sweep("strokeEnd", from: from, to: 1, duration: duration, timing: CAMediaTimingFunction(controlPoints: 0.45, 0, 0.8, 0.7))
    }

    /// The solid line lets go from the left edge to the right, leaving the dashes.
    private func unzip() {
        let start = seal.presentation()?.strokeStart ?? seal.strokeStart
        let opacity = seal.presentation()?.opacity ?? seal.opacity
        dissolveIfStill()
        setSeal(1, 1, opacity: opacity)
        sweep("strokeStart", from: start, to: 1, duration: 0.3, timing: Motion.ease)
    }

    /// No solid line (a dashed one is on offer).
    private func open() {
        guard seal.strokeEnd > seal.strokeStart else { return }
        dim(seal, to: 0, duration: 0.15)
        let mine = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) { [weak self] in
            guard let self, self.generation == mine else { return }
            self.setSeal(0, 0, opacity: 1)
        }
    }

    private func dim(_ layer: CALayer, to opacity: Float, duration: CFTimeInterval) {
        let from = layer.presentation()?.opacity ?? layer.opacity
        layer.removeAnimation(forKey: "dim")
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.opacity = opacity
        CATransaction.commit()
        guard abs(from - opacity) > 0.001 else { return }
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = from; a.toValue = opacity; a.duration = duration; a.timingFunction = Motion.ease
        layer.add(a, forKey: "dim")
    }

    private func fade(to opacity: Float, duration: CFTimeInterval) { dim(root, to: opacity, duration: duration) }

    /// A little thicker while held.
    private func tense(_ width: CGFloat) {
        for l in [dashes, seal] {
            let from = l.presentation()?.lineWidth ?? l.lineWidth
            CATransaction.begin(); CATransaction.setDisableActions(true)
            l.lineWidth = width
            CATransaction.commit()
            guard !Motion.reduce, abs(from - width) > 0.01 else { continue }
            let a = CABasicAnimation(keyPath: "lineWidth")
            a.fromValue = from; a.toValue = width; a.duration = 0.16; a.timingFunction = Motion.appear
            l.add(a, forKey: "tense")
        }
    }

    /// Under Reduce Motion changes dissolve instead of moving.
    private func dissolveIfStill() {
        guard Motion.reduce else { return }
        let t = CATransition(); t.type = .fade; t.duration = 0.2
        root.add(t, forKey: "dissolve")
    }

    /// Stretches or shrinks the dashes (Core Animation interpolates the dash pattern itself).
    private func morph(to closed: CGFloat, duration: CFTimeInterval, timing: CAMediaTimingFunction, completion: (() -> Void)? = nil) {
        let target = Self.pattern(closed: closed)
        let from = dashes.presentation()?.lineDashPattern ?? dashes.lineDashPattern ?? target
        let mine = generation
        dissolveIfStill()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if let completion {
            CATransaction.setCompletionBlock { [weak self] in if self?.generation == mine { completion() } }
        }
        dashes.lineDashPattern = target
        if !Motion.reduce && from != target {
            let a = CABasicAnimation(keyPath: "lineDashPattern")
            a.fromValue = from; a.toValue = target; a.duration = duration; a.timingFunction = timing
            dashes.add(a, forKey: "morph")
        } else {
            dashes.removeAnimation(forKey: "morph")
        }
        CATransaction.commit()
    }

    /// The dashes march rightwards (not under Reduce Motion).
    private func flow(_ on: Bool) {
        guard on && !Motion.reduce else { dashes.removeAnimation(forKey: "flow"); return }
        guard dashes.animation(forKey: "flow") == nil else { return }
        let a = CABasicAnimation(keyPath: "lineDashPhase")        // a falling phase moves the dashes towards the path's end
        a.fromValue = 0; a.toValue = -Double(Self.period)
        a.duration = Self.flowPeriod; a.repeatCount = .infinity
        a.isRemovedOnCompletion = false
        a.preferredFrameRateRange = ambientFrameRate
        dashes.add(a, forKey: "flow")
    }

    /// 착: as the line closes it thickens for an instant with a flash of light (the island settles then too, see animTick).
    /// Booked ahead together with the closing, so the render server goes straight from one into the other: started from the
    /// closing's completion block it came late, and everything on screen stood still for three frames (50ms) first.
    private func snap(at time: CFTimeInterval) {
        snapAt = time
        guard !Motion.reduce else { return }
        for l in [dashes, seal] {
            let pulse = CAKeyframeAnimation(keyPath: "lineWidth")
            pulse.values = [Self.width, Self.width * 2.2, Self.width * 0.8, Self.width]
            pulse.keyTimes = [0, 0.2, 0.6, 1]
            pulse.timingFunctions = [Motion.appear, Motion.ease, Motion.ease]
            pulse.duration = 0.34
            pulse.beginTime = l.convertTime(time, from: nil)
            l.add(pulse, forKey: "snap")
        }
        let spread = CABasicAnimation(keyPath: "lineWidth"); spread.fromValue = Self.width; spread.toValue = 18
        let fadeOut = CABasicAnimation(keyPath: "opacity"); fadeOut.fromValue = 0.5; fadeOut.toValue = 0
        let burst = CAAnimationGroup(); burst.animations = [spread, fadeOut]; burst.duration = 0.45; burst.timingFunction = Motion.appear
        burst.beginTime = flash.convertTime(time, from: nil)
        flash.add(burst, forKey: "snap")
    }

    /// Takes back a 착 that has not happened yet (one already playing is left to finish).
    private func cancelSnap() {
        if let time = snapAt, time > CACurrentMediaTime() {
            for l in [flash, dashes, seal] { l.removeAnimation(forKey: "snap") }
        }
        snapAt = nil
    }
}
