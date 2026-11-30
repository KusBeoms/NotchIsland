import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

// MARK: - Small views

class Flip: NSView { override var isFlipped: Bool { true } }

/// Shared white levels, so every bar track and every secondary text reads the same. The track must stay clearly below the
/// secondary text (0.3 vs 0.55) and clearly below the fill (0.9+), also for tinted fills.
enum Tone {
    static let track: CGFloat = 0.3
    static let secondary: CGFloat = 0.55
}

/// For what keeps moving as long as something plays or runs: 60 frames a second looks the same as 120 and costs half.
let ambientFrameRate = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)

/// Rounded album-art tile; shows a music-note placeholder until an image arrives.
final class ArtView: NSView {
    private let note = NSImageView()
    init(radius: CGFloat) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.masksToBounds = true
        layer?.contentsGravity = .resizeAspectFill
        layer?.minificationFilter = .trilinear          // no shimmer while the cover shrinks into its slot
        layer?.backgroundColor = NSColor(white: 0.22, alpha: 1).cgColor
        note.image = NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .semibold))
        note.contentTintColor = NSColor(white: 1, alpha: Tone.secondary)
        addSubview(note)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() { super.layout(); note.frame = bounds }
    private weak var shown: NSImage?
    func setImage(_ img: NSImage?) {
        guard img !== shown else { return }                  // called every refresh: only react when the picture changes
        let first = shown == nil && layer?.contents == nil
        shown = img
        if !first && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { // cross-fade to the new cover instead of cutting
            let t = CATransition(); t.type = .fade; t.duration = 0.4
            t.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer?.add(t, forKey: "cover")
        }
        layer?.contents = img?.cgImage(forProposedRect: nil, context: nil, hints: nil)
        note.isHidden = img != nil
    }
}

final class EqView: NSView {
    private var bars: [CALayer] = []
    private var animating = false, fake = false
    private var timer: Timer?, quietSince: CFAbsoluteTime?, lastTick: CFTimeInterval = 0
    private var levels: [CGFloat] = [CGFloat](repeating: 0.3, count: 5)
    /// How often the levels are read. The bars move between readings on the render server, so they stay smooth at the
    /// screen's own rate.
    private static let sample: CFTimeInterval = 1.0 / 30
    var color: NSColor = accent {
        didSet {
            guard color != oldValue else { return }
            CATransaction.begin()
            CATransaction.setAnimationDuration(Motion.reduce ? 0 : 0.3)
            bars.forEach { $0.backgroundColor = color.cgColor }
            CATransaction.commit()
        }
    }
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        for _ in 0..<5 {
            let l = CALayer()
            l.backgroundColor = color.cgColor
            l.cornerRadius = 1
            l.anchorPoint = CGPoint(x: 0.5, y: 0)
            l.transform = CATransform3DMakeScale(1, 0.3, 1)
            layer?.addSublayer(l)
            bars.append(l)
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        let bw: CGFloat = 2.5, gap = (bounds.width - bw * 5) / 4
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (i, l) in bars.enumerated() {
            l.bounds = CGRect(x: 0, y: 0, width: bw, height: bounds.height)
            l.position = CGPoint(x: bw / 2 + CGFloat(i) * (bw + gap), y: 0)
        }
        CATransaction.commit()
    }
    deinit { if animating { AudioLevels.shared.release() }; timer?.invalidate() }

    func setPlaying(_ p: Bool) {
        if p == animating { return }
        dlog("EQ \(ObjectIdentifier(self).hashValue % 9973) setPlaying(\(p))")
        animating = p
        if p {
            AudioLevels.shared.retain()
            lastTick = 0
            let t = Timer(timeInterval: Self.sample, repeats: true) { [weak self] _ in self?.tick() }
            t.tolerance = 0.004
            RunLoop.main.add(t, forMode: .common); timer = t
        } else {
            AudioLevels.shared.release()
            timer?.invalidate(); timer = nil
            setFake(false)
            levels = [CGFloat](repeating: 0.3, count: 5)
            show(duration: 0.35, timing: Motion.appear)              // the bars settle instead of freezing where they were
        }
    }

    private func tick() {
        guard animating else { return }
        let now = CACurrentMediaTime()
        let dt = lastTick > 0 ? min(0.1, now - lastTick) : Self.sample
        lastTick = now
        let a = AudioLevels.shared
        if a.fresh {
            setFake(false)
            glide(to: a.bands.map { 0.18 + 0.82 * CGFloat($0) }, rate: 0.55, dt: dt)
            quietSince = nil
        } else {
            let clock = CFAbsoluteTimeGetCurrent()
            if quietSince == nil { quietSince = clock }
            if a.failed, clock - quietSince! > 1.0 { setFake(true) }       // still no audio tap after a while (permission missing / unsupported): canned bounce
            else if !a.failed { glide(to: [CGFloat](repeating: 0.18, count: 5), rate: 0.3, dt: dt) }     // restarting the tap: rest, never a canned loop
        }
    }

    /// Eases the bars to `target`; fast on the way up and slower on the way down, like a real meter. `rate` is per 1/30s.
    private func glide(to target: [CGFloat], rate: CGFloat, dt: CFTimeInterval) {
        guard target.count >= bars.count, levels.count >= bars.count else { return }
        let steps = CGFloat(dt / Self.sample)
        for i in 0..<5 {
            let up = target[i] > levels[i]
            levels[i] += (target[i] - levels[i]) * (1 - pow(1 - (up ? rate : rate * 0.45), steps))
        }
        show(duration: Self.sample * 1.5, timing: Motion.linear)        // a little longer than a reading, so it never stands still
    }

    private func show(duration: CFTimeInterval, timing: CAMediaTimingFunction) {
        for i in 0..<5 {
            let bar = bars[i]
            let from = bar.presentation()?.transform ?? bar.transform
            let to = CATransform3DMakeScale(1, max(0.12, min(1, levels[i])), 1)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            bar.transform = to
            CATransaction.commit()
            let a = CABasicAnimation(keyPath: "transform")
            a.fromValue = NSValue(caTransform3D: from); a.toValue = NSValue(caTransform3D: to)
            a.duration = duration; a.timingFunction = timing
            a.preferredFrameRateRange = ambientFrameRate
            bar.add(a, forKey: "level")
        }
    }

    private func setFake(_ on: Bool) {
        guard on != fake else { return }
        fake = on
        dlog("EQ \(ObjectIdentifier(self).hashValue % 9973) setFake(\(on))")
        for (i, l) in bars.enumerated() {
            if let shown = l.presentation() {                     // carry on from what is on screen, not from where it was
                CATransaction.begin(); CATransaction.setDisableActions(true)
                l.transform = shown.transform; levels[i] = shown.transform.m22
                CATransaction.commit()
            }
            l.removeAllAnimations()
            guard on else { continue }
            let a = CABasicAnimation(keyPath: "transform.scale.y")
            a.fromValue = 0.3; a.toValue = 1.0
            a.duration = 0.42 + Double(i) * 0.11
            a.autoreverses = true; a.repeatCount = .infinity
            a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            a.timeOffset = Double(i) * 0.13
            a.isRemovedOnCompletion = false
            l.add(a, forKey: "eq")
        }
    }
}

final class ProgressBar: FocusableControl {
    private let track = CALayer(), fill = CALayer()
    /// The line is thin at rest, thicker under the pointer and thickest while it is being dragged (so it reads as grabbed).
    private var lineH: CGFloat { scrubbing ? 7 : (hovering ? 6 : 4) }
    private var hovering = false { didSet { if hovering != oldValue { thicken() } } }
    private(set) var scrubbing = false { didSet { if scrubbing != oldValue { thicken() } } }
    private var hoverArea: NSTrackingArea?
    /// Called while the pointer scrubs (final == false) and when it lets go (final == true), with the position 0...1.
    var onScrub: ((CGFloat, Bool) -> Void)?
    var fraction: CGFloat = 0 {
        didSet {
            guard fraction != oldValue else { return }
            relayout(animated: !scrubbing)               // under the finger it follows at once
        }
    }
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        track.backgroundColor = NSColor(white: 1, alpha: Tone.track).cgColor
        fill.backgroundColor = NSColor(white: 1, alpha: 0.9).cgColor
        fill.anchorPoint = CGPoint(x: 0, y: 0.5)         // grows from the left edge (a centred anchor made the start wobble)
        layer?.addSublayer(track); layer?.addSublayer(fill)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() { super.layout(); relayout(animated: false) }
    private func relayout(animated: Bool) {
        let width = bounds.width * min(max(fraction, 0), 1), h = lineH
        let from = fill.presentation()?.bounds.width ?? fill.bounds.width
        CATransaction.begin(); CATransaction.setDisableActions(true)
        track.frame = CGRect(x: 0, y: (bounds.height - h) / 2, width: bounds.width, height: h)
        fill.bounds = CGRect(x: 0, y: 0, width: width, height: h)
        fill.position = CGPoint(x: 0, y: bounds.height / 2)
        track.cornerRadius = h / 2; fill.cornerRadius = h / 2
        CATransaction.commit()
        guard animated, !Motion.reduce, window != nil, abs(width - from) > 0.01 else { fill.removeAnimation(forKey: "progress"); return }
        let a = CABasicAnimation(keyPath: "bounds.size.width")
        a.fromValue = from; a.toValue = width
        // playback creeping forward is drawn at a constant speed (an eased step each refresh would pulse); a jump eases
        let creeping = width >= from && width - from < 6
        a.duration = creeping ? 0.12 : 0.3
        a.timingFunction = creeping ? Motion.linear : Motion.appear
        if creeping { a.preferredFrameRateRange = ambientFrameRate }
        fill.add(a, forKey: "progress")
    }
    private func thicken() {
        let h = lineH
        for l in [track, fill] {
            let shown = l.presentation() ?? l
            let (fromH, fromR) = (shown.bounds.height, shown.cornerRadius)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            l.bounds.size.height = h; l.cornerRadius = h / 2
            CATransaction.commit()
            guard !Motion.reduce, window != nil else { continue }
            // only the height: an animation of the whole bounds would cut off the width's own (the playback creeping on)
            for (key, from, to) in [("bounds.size.height", fromH, h), ("cornerRadius", fromR, h / 2)] {
                let a = CABasicAnimation(keyPath: key)
                a.fromValue = from; a.toValue = to; a.duration = 0.22; a.timingFunction = Motion.appear
                l.add(a, forKey: key)
            }
        }
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); hoverArea = area
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .slider }
    override func accessibilityValue() -> Any? { Double(fraction) }
    override func accessibilityMinValue() -> Any? { 0.0 }
    override func accessibilityMaxValue() -> Any? { 1.0 }
    override func accessibilityPerformIncrement() -> Bool { adjust(0.05); return true }
    override func accessibilityPerformDecrement() -> Bool { adjust(-0.05); return true }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawKeyboardFocusRing(inset: 1, radius: 5)
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 123 { adjust(-0.05) }
        else if event.keyCode == 124 { adjust(0.05) }
        else { super.keyDown(with: event) }
    }
    private func adjust(_ delta: CGFloat) {
        fraction = min(1, max(0, fraction + delta)); onScrub?(fraction, true)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private func scrub(_ e: NSEvent, final: Bool) {
        let f = min(max(convert(e.locationInWindow, from: nil).x / max(bounds.width, 1), 0), 1)
        fraction = f
        onScrub?(f, final)
    }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self); scrubbing = true; scrub(event, final: false) }
    override func mouseDragged(with event: NSEvent) { scrub(event, final: false) }
    override func mouseUp(with event: NSEvent) { scrub(event, final: true); scrubbing = false }
}

/// Pill-shaped battery with a coloured fill (like the iPhone charging banner). The charge pours in when it appears.
final class BatteryGlyph: NSView {
    private let shell = CALayer(), fill = CALayer(), tip = CALayer()
    var fraction: CGFloat = 0 { didSet { if fraction != oldValue { place() } } }
    var color: NSColor = bannerGreen { didSet { fill.backgroundColor = color.cgColor } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        shell.backgroundColor = NSColor(white: 1, alpha: 0.28).cgColor
        shell.cornerRadius = 5; shell.masksToBounds = true
        fill.anchorPoint = .zero
        fill.backgroundColor = color.cgColor
        tip.backgroundColor = NSColor(white: 1, alpha: 0.28).cgColor
        tip.cornerRadius = 1.5
        shell.addSublayer(fill)
        layer?.addSublayer(shell); layer?.addSublayer(tip)
    }
    required init?(coder: NSCoder) { fatalError() }
    private static let tipW: CGFloat = 3
    private var fillWidth: CGFloat {
        let f = min(max(fraction, 0), 1)
        return f > 0 ? max(5, (bounds.width - Self.tipW - 1) * f) : 0
    }
    override func layout() { super.layout(); place() }
    private func place() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        shell.frame = CGRect(x: 0, y: 0, width: max(0, bounds.width - Self.tipW - 1), height: bounds.height)
        fill.position = .zero
        fill.bounds = CGRect(x: 0, y: 0, width: fillWidth, height: bounds.height)
        tip.frame = CGRect(x: shell.frame.maxX + 1, y: bounds.midY - 2.5, width: Self.tipW, height: 5)
        CATransaction.commit()
    }
    func replay() {
        guard !Motion.reduce, window != nil else { return }
        layoutSubtreeIfNeeded()
        let a = CABasicAnimation(keyPath: "bounds.size.width")
        a.fromValue = 0; a.toValue = fillWidth
        a.duration = 0.7; a.timingFunction = Motion.appear
        a.beginTime = fill.convertTime(CACurrentMediaTime(), from: nil) + 0.12; a.fillMode = .backwards
        fill.add(a, forKey: "pour")
    }
}

/// Circular progress ring (AirPods battery).
final class RingView: NSView {
    private let track = CAShapeLayer(), prog = CAShapeLayer()
    var fraction: CGFloat = 0 {
        didSet {
            guard fraction != oldValue else { return }
            let from = prog.presentation()?.strokeEnd ?? prog.strokeEnd
            let to = min(max(fraction, 0), 1)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            prog.strokeEnd = to; CATransaction.commit()
            animate(from: from, to: to, duration: 0.4)
        }
    }
    private func animate(from: CGFloat, to: CGFloat, duration: CFTimeInterval, delay: CFTimeInterval = 0) {
        guard !Motion.reduce else { return }
        let a = CABasicAnimation(keyPath: "strokeEnd")
        a.fromValue = from; a.toValue = to; a.duration = duration
        a.timingFunction = Motion.appear                  // repeated updates (a download) flow instead of stopping each time
        if delay > 0 { a.beginTime = prog.convertTime(CACurrentMediaTime(), from: nil) + delay; a.fillMode = .backwards }
        prog.add(a, forKey: "level")
    }
    /// The ring sweeps up to its value (when the AirPods card appears).
    func replay() { if window != nil { animate(from: 0, to: prog.strokeEnd, duration: 0.7, delay: 0.12) } }
    var color: NSColor = bannerGreen { didSet { prog.strokeColor = color.cgColor } }
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        for l in [track, prog] { l.fillColor = nil; l.lineWidth = 3.5; l.lineCap = .round; layer?.addSublayer(l) }
        track.strokeColor = NSColor(white: 1, alpha: 0.22).cgColor
        prog.strokeColor = color.cgColor
        prog.strokeEnd = 0
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        let path = CGMutablePath()
        path.addArc(center: CGPoint(x: bounds.midX, y: bounds.midY), radius: bounds.width / 2 - 2.5,
                    startAngle: .pi / 2, endAngle: .pi / 2 - 2 * .pi, clockwise: true)   // from the top, clockwise
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for l in [track, prog] { l.frame = bounds; l.path = path }
        CATransaction.commit()
    }
}

/// A thin, non-interactive progress bar. With no fraction (the total is unknown) a short block keeps sweeping along it.
final class ThinBar: NSView {
    private let fill = CALayer()
    var color: NSColor = accent { didSet { fill.backgroundColor = color.cgColor } }
    /// 0...1, or nil when the total is not known.
    var fraction: Double? { didSet { if fraction != oldValue { refresh(animated: oldValue != nil) } } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 1, alpha: Tone.track).cgColor
        layer?.masksToBounds = true
        fill.backgroundColor = color.cgColor
        fill.anchorPoint = .zero
        layer?.addSublayer(fill)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() { super.layout(); layer?.cornerRadius = bounds.height / 2; refresh(animated: false) }
    private func refresh(animated: Bool) {
        let from = fill.presentation()?.bounds.width ?? fill.bounds.width
        CATransaction.begin(); CATransaction.setDisableActions(true)
        fill.cornerRadius = bounds.height / 2
        if let f = fraction {
            fill.removeAnimation(forKey: "sweep")
            fill.position = .zero
            fill.bounds = CGRect(x: 0, y: 0, width: bounds.width * CGFloat(min(max(f, 0), 1)), height: bounds.height)
            if animated, !Motion.reduce, window != nil {
                let a = CABasicAnimation(keyPath: "bounds.size.width")
                a.fromValue = from; a.toValue = fill.bounds.width
                a.duration = 0.3; a.timingFunction = Motion.appear
                fill.add(a, forKey: "level")
            }
        } else {
            let w = bounds.width * 0.3
            fill.removeAnimation(forKey: "level")
            fill.position = CGPoint(x: -w, y: 0)
            fill.bounds = CGRect(x: 0, y: 0, width: w, height: bounds.height)
            if fill.animation(forKey: "sweep") == nil, bounds.width > 0 {
                let a = CABasicAnimation(keyPath: "position.x")
                a.fromValue = -w; a.toValue = bounds.width
                a.duration = 1.3; a.repeatCount = .infinity
                a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                a.isRemovedOnCompletion = false
                fill.add(a, forKey: "sweep")
            }
        }
        CATransaction.commit()
    }
}

/// The original HUD's bar: 16 flat cells; while the pointer is over the HUD they melt into a smooth slider with a
/// knob. Eased fill; click or drag sets the level. The view is tall (easy to hit) but draws thin.
final class LevelBar: FocusableControl {
    private static let count = 16
    private static let knobW: CGFloat = 18, knobH: CGFloat = 14, lineH: CGFloat = 4
    private let seg = CALayer(), slider = CALayer()
    private var track: [CALayer] = [], fill: [CALayer] = []
    private let sTrack = CALayer(), sFill = CALayer(), knob = CALayer()
    private var shown: Float = 0, target: Float = 0
    private let driver = FrameDriver()
    var onChange: ((Float) -> Void)?

    /// Pointer over the HUD: cells -> slider with a knob.
    var sliderMode = false {
        didSet {
            guard sliderMode != oldValue else { return }
            CATransaction.begin(); CATransaction.setAnimationDuration(Motion.reduce ? 0 : 0.25)
            CATransaction.setAnimationTimingFunction(Motion.ease)
            seg.opacity = sliderMode ? 0 : 1
            slider.opacity = sliderMode ? 1 : 0
            CATransaction.commit()
        }
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.addSublayer(seg); layer?.addSublayer(slider)
        for _ in 0..<LevelBar.count {
            let t = CALayer(); t.backgroundColor = NSColor(white: 1, alpha: Tone.track).cgColor; t.cornerRadius = 1.5; t.masksToBounds = true
            let f = CALayer(); f.backgroundColor = NSColor(white: 1, alpha: 0.95).cgColor
            t.addSublayer(f); seg.addSublayer(t); track.append(t); fill.append(f)
        }
        sTrack.backgroundColor = NSColor(white: 1, alpha: Tone.track).cgColor; sTrack.cornerRadius = LevelBar.lineH / 2
        sFill.backgroundColor = NSColor(white: 1, alpha: 0.95).cgColor;  sFill.cornerRadius = LevelBar.lineH / 2
        knob.backgroundColor = NSColor.white.cgColor; knob.cornerRadius = LevelBar.knobH / 2
        knob.shadowColor = NSColor.black.cgColor; knob.shadowOpacity = 0.35; knob.shadowRadius = 2; knob.shadowOffset = .zero
        slider.addSublayer(sTrack); slider.addSublayer(sFill); slider.addSublayer(knob)
        slider.opacity = 0
    }
    required init?(coder: NSCoder) { fatalError() }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .slider }
    override func accessibilityValue() -> Any? { Double(target) }
    override func accessibilityMinValue() -> Any? { 0.0 }
    override func accessibilityMaxValue() -> Any? { 1.0 }
    override func accessibilityPerformIncrement() -> Bool { adjust(1.0 / 16); return true }
    override func accessibilityPerformDecrement() -> Bool { adjust(-1.0 / 16); return true }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        drawKeyboardFocusRing(inset: 1, radius: 5)
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 123 { adjust(-1.0 / 16) }
        else if event.keyCode == 124 { adjust(1.0 / 16) }
        else { super.keyDown(with: event) }
    }
    private func adjust(_ delta: Float) {
        let value = min(1, max(0, target + delta)); set(value, animated: false); onChange?(value)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() { super.layout(); render() }

    private func render() {
        let n = CGFloat(LevelBar.count), gap: CGFloat = 2, mid = bounds.height / 2
        let cw = (bounds.width - gap * (n - 1)) / n, ch = LevelBar.lineH
        let kw = LevelBar.knobW, kh = LevelBar.knobH
        CATransaction.begin(); CATransaction.setDisableActions(true)
        seg.frame = bounds; slider.frame = bounds
        for i in 0..<LevelBar.count {
            track[i].frame = CGRect(x: CGFloat(i) * (cw + gap), y: mid - ch / 2, width: cw, height: ch)
            let frac = CGFloat(min(max(shown * Float(LevelBar.count) - Float(i), 0), 1))
            fill[i].frame = CGRect(x: 0, y: 0, width: cw * frac, height: ch)
        }
        let cx = kw / 2 + CGFloat(shown) * max(bounds.width - kw, 0)
        sTrack.frame = CGRect(x: 0, y: mid - ch / 2, width: bounds.width, height: ch)
        sFill.frame = CGRect(x: 0, y: mid - ch / 2, width: cx, height: ch)
        knob.frame = CGRect(x: cx - kw / 2, y: mid - kh / 2, width: kw, height: kh)
        CATransaction.commit()
    }

    /// Eased towards the new value, a step per screen refresh; `animated: false` jumps (used while the pointer drags).
    func set(_ v: Float, animated: Bool) {
        target = min(max(v, 0), 1)
        func jump() { shown = target; driver.stop(); render() }
        if !animated || Motion.reduce { jump(); return }
        guard abs(shown - target) > 0.002 else { return }
        let following = driver.start(in: self) { [weak self] dt, _ in
            guard let s = self else { return true }
            s.shown += (s.target - s.shown) * Float(1 - exp(-Double(dt) / 0.045))
            if abs(s.target - s.shown) < 0.002 { s.shown = s.target }
            s.render()
            return s.shown == s.target
        }
        if !following { jump() }                       // not on screen: nothing to animate
    }

    private func pick(_ e: NSEvent) {
        let x = convert(e.locationInWindow, from: nil).x, w = max(bounds.width, 1)
        let frac = sliderMode ? (x - LevelBar.knobW / 2) / max(w - LevelBar.knobW, 1) : x / w   // knob centre follows the pointer
        let v = (Float(frac) * 64).rounded() / 64                                          // 1/64 grid
        set(v, animated: false)
        onChange?(min(max(v, 0), 1))
    }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(self); pick(event) }
    override func mouseDragged(with event: NSEvent) { pick(event) }
}

/// The timer's icon: a ring with a small glyph inside. A stopwatch's ring fills up (one lap per minute); a countdown's ring
/// shrinks as the time runs out.
final class TimerRing: NSView {
    private let track = CAShapeLayer(), prog = CAShapeLayer()
    private let glyph = NSImageView()
    private var glyphName = ""
    var fraction: CGFloat = 0 {
        didSet {
            guard abs(fraction - oldValue) > 0.0005 else { return }
            let from = prog.presentation()?.strokeEnd ?? prog.strokeEnd
            let to = min(max(fraction, 0), 1)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            prog.strokeEnd = to
            CATransaction.commit()
            // the steady creep glides between refreshes; a lap wrapping round (or a new timer) jumps
            guard abs(to - from) < 0.05, window != nil, !Motion.reduce else { prog.removeAnimation(forKey: "creep"); return }
            let a = CABasicAnimation(keyPath: "strokeEnd")
            a.fromValue = from; a.toValue = to; a.duration = 0.12; a.timingFunction = Motion.linear
            a.preferredFrameRateRange = ambientFrameRate
            prog.add(a, forKey: "creep")
        }
    }
    var countdown = false { didSet { refreshStyle() } }
    /// While a Pomodoro set runs: a work phase and a break each get their own glyph and colour.
    var pomodoro: PomodoroState.Phase? { didSet { refreshStyle() } }

    private func refreshStyle() {
        let name: String
        switch pomodoro {
        case .work?: name = "brain.head.profile"
        case .rest?, .longRest?: name = "cup.and.saucer.fill"
        case nil: name = countdown ? "hourglass" : "stopwatch"
        }
        let color = (pomodoro == .rest || pomodoro == .longRest) ? bannerGreen : accent
        CATransaction.begin(); CATransaction.setDisableActions(true)
        track.strokeColor = color.withAlphaComponent(0.25).cgColor
        prog.strokeColor = color.cgColor
        CATransaction.commit()
        glyph.contentTintColor = color
        guard name != glyphName else { return }
        glyphName = name
        glyph.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
    }
    init() {
        super.init(frame: .zero)
        wantsLayer = true
        for l in [track, prog] { l.fillColor = nil; l.lineWidth = 2.4; l.lineCap = .round; layer?.addSublayer(l) }
        track.strokeColor = accent.withAlphaComponent(0.25).cgColor
        prog.strokeColor = accent.cgColor
        prog.strokeEnd = 0
        glyph.contentTintColor = accent
        addSubview(glyph)
        countdown = false
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        let path = CGMutablePath()
        path.addArc(center: CGPoint(x: bounds.midX, y: bounds.midY), radius: min(bounds.width, bounds.height) / 2 - 2.2,
                    startAngle: .pi / 2, endAngle: .pi / 2 - 2 * .pi, clockwise: true)      // from the top, clockwise
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for l in [track, prog] { l.frame = bounds; l.path = path }
        CATransaction.commit()
        glyph.frame = bounds
    }
}

/// A wheel seen edge-on under the island. There is an invisible circle with its centre inside the island; the ticks stand on
/// its rim and point outwards. The rim bulges out below the island in the middle and tucks back in behind the island at both
/// ends, so the dial looks wrapped onto the island. (This view sits behind the island's black body, which hides the ends.)
/// One long tick per live activity; the wheel goes round without an end, so the activities repeat on it.
final class DialView: NSView {
    static let perMajor = 5                                  // ticks from one activity to the next (so that five fit on the visible arc)
    static let gap: CGFloat = 11                             // distance between ticks along the rim
    static let radius: CGFloat = 230                         // radius of the invisible circle
    static let bulge: CGFloat = 38                           // how far the rim hangs below the island's bottom edge
    struct Geometry { var body = NSRect.zero }
    var geometry = Geometry() { didSet { if geometry.body != oldValue.body { relayout() } } }
    private var ticks: [CALayer] = []
    private var lengths = [CGFloat](repeating: 0, count: 60)         // each tick's current length (its shadow path follows it)
    var count = 1 { didSet { if count != oldValue { relayout() } } }
    private(set) var position: CGFloat = 0                   // in activities: 0 = the first, 1 = the second...

    /// What stands on the wheel for an activity: its icon (or picture) and name.
    struct Item: Equatable {
        var key: String                 // changes whenever the look does
        var symbol: String
        var tint: NSColor
        var label: String
        var photo: NSImage?
        static func == (a: Item, b: Item) -> Bool { a.key == b.key }
    }
    var items: [Item] = [] { didSet { if items != oldValue { chipShows.removeAll(); relayout() } } }
    /// A tap (not a drag) on an activity's icon.
    var onTap: ((Int) -> Void)?
    private var chips: [(back: CALayer, glyph: CALayer)] = []
    private var chipShows: [Int: Int] = [:]                  // chip -> the item drawn on it
    private(set) var iconHits: [(index: Int, frame: CGRect)] = []
    private let name = NSTextField(labelWithString: "")
    private var spring = SpringV()
    private let driver = FrameDriver()
    /// Light mode: dark ticks. Dark mode: light ticks. (Each tick also has an outline of the opposite colour, so it reads on
    /// any background without the screen having to be looked at.)
    var lightAppearance = false { didSet { if lightAppearance != oldValue { colour(); relayout() } } }
    override var isHidden: Bool { didSet { if oldValue && !isHidden { relayout() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for _ in 0..<7 {
            let back = CALayer(), glyph = CALayer()
            back.backgroundColor = NSColor(white: 0.06, alpha: 0.92).cgColor
            back.borderColor = NSColor(white: 1, alpha: 0.22).cgColor
            back.borderWidth = 1
            back.shadowColor = NSColor.black.cgColor; back.shadowOpacity = 0.3; back.shadowRadius = 3; back.shadowOffset = .zero
            glyph.contentsGravity = .resizeAspect
            glyph.masksToBounds = true
            back.addSublayer(glyph)
            back.isHidden = true
            chips.append((back, glyph))
        }
        name.font = .systemFont(ofSize: 11, weight: .semibold)
        name.alignment = .center
        for _ in 0..<60 {
            let l = CALayer()
            l.borderWidth = 1
            l.cornerRadius = 2.2
            l.shadowColor = NSColor.black.cgColor; l.shadowOpacity = 0.3; l.shadowRadius = 2; l.shadowOffset = .zero
            l.bounds = CGRect(x: 0, y: 0, width: 4.4, height: 14)
            layer?.addSublayer(l); ticks.append(l)
        }
        for chip in chips { layer?.addSublayer(chip.back) }
        addSubview(name)
        colour()
    }
    required init?(coder: NSCoder) { fatalError() }
    private func colour() {
        let fill = NSColor(white: lightAppearance ? 0.1 : 1, alpha: 1).cgColor
        let outline = NSColor(white: lightAppearance ? 1 : 0, alpha: 0.85).cgColor
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for l in ticks { l.backgroundColor = fill; l.borderColor = outline }
        CATransaction.commit()
        name.textColor = NSColor(white: lightAppearance ? 0.05 : 1, alpha: 1)
        let glow = NSShadow()
        glow.shadowColor = NSColor(white: lightAppearance ? 1 : 0, alpha: 0.9); glow.shadowBlurRadius = 3
        name.shadow = glow
    }
    override func layout() { super.layout(); relayout() }

    /// Click and drag on the ticks turns the wheel: (pointer movement in points, phase 0 = down, 1 = move, 2 = up).
    var onDrag: ((CGFloat, Int) -> Void)?
    override func hitTest(_ p: NSPoint) -> NSView? {
        let b = geometry.body
        guard alphaValue > 0.3, !isHidden, p.y < b.minY + 2, p.y > b.minY - DialView.bulge - 34,
              p.x > b.minX - 24, p.x < b.maxX + 24 else { return nil }
        return self
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    private var lastX: CGFloat = 0, downX: CGFloat = 0
    private var dragged = false
    override func mouseDown(with event: NSEvent) { lastX = event.locationInWindow.x; downX = lastX; dragged = false; onDrag?(0, 0) }
    override func mouseDragged(with event: NSEvent) {
        let x = event.locationInWindow.x
        if abs(x - downX) > 3 { dragged = true }
        if dragged { onDrag?(x - lastX, 1) }
        lastX = x
    }
    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if !dragged, let hit = iconHits.first(where: { $0.frame.contains(p) }) { onTap?(hit.index) } else { onDrag?(0, 2) }
    }

    /// Moves the wheel to `t` (in activities). A finger turning it sets it directly; otherwise it springs there.
    func set(_ t: CGFloat, animated: Bool) {
        spring.tgt = t
        func jump() { driver.stop(); spring.snap(); position = t; relayout() }
        if !animated || Motion.reduce || isHidden { jump(); return }
        if driver.running || (abs(position - t) <= 0.0008 && abs(spring.vel) <= 0.01) { return }
        spring.cur = position
        let following = driver.start(in: self) { [weak self] dt, _ in
            guard let s = self else { return true }
            s.spring.step(dt, SpringSpec.dial.stiffness, SpringSpec.dial.friction)       // a soft spring, a touch of overshoot
            let done = abs(s.spring.cur - s.spring.tgt) < 0.0008 && abs(s.spring.vel) < 0.01
            if done { s.spring.snap() }
            s.position = s.spring.cur
            s.relayout()
            return done
        }
        if !following { jump() }
    }

    private func relayout() {
        let body = geometry.body
        guard body.width > 0, !isHidden else { return }
        let R = DialView.radius, g = DialView.bulge
        let c = CGPoint(x: body.midX, y: body.minY + (R - g))             // the circle's centre, inside the island
        let thetaMax = acos(1 - g / R)                                      // where the rim comes back up to the island's bottom edge
        let gap = DialView.gap, per = DialView.perMajor
        let unit = CGFloat(per) * gap
        let first = Int(floor((position * unit - R * thetaMax) / gap)) - 1
        CATransaction.begin(); CATransaction.setDisableActions(true)
        // each activity stands once on the visible part of the wheel: the places within half a round of the middle
        let running = items.count
        func standsIcon(_ j: Int) -> Bool {
            let offset = CGFloat(j) - position
            return running > 0 && offset > -CGFloat(running) / 2 + 0.001 && offset <= CGFloat(running) / 2 + 0.001
        }
        var used = 0
        var named: (at: CGPoint, text: String)?
        iconHits = []
        for j in Int(floor(position - 3))...Int(ceil(position + 3)) where standsIcon(j) && used < chips.count {
            let offset = CGFloat(j) - position
            let th = offset * unit / R
            guard abs(th) < thetaMax * 1.05 else { continue }
            let index = ((j % running) + running) % running, item = items[index]
            let near = max(0, 1 - abs(offset)), size = 22 + 10 * near          // the one in the middle is the largest
            let at = CGPoint(x: c.x + sin(th) * (R - 6), y: c.y - cos(th) * (R - 6))
            let (back, glyph) = chips[used]
            back.isHidden = false
            back.frame = CGRect(x: at.x - size / 2, y: at.y - size / 2, width: size, height: size)
            back.cornerRadius = item.photo != nil ? size * 0.28 : size / 2
            back.opacity = Float(pow(cos(min(abs(th) / thetaMax, 1) * .pi / 2), 0.5))
            let side = item.photo != nil ? size - 2 : size * 0.58
            glyph.frame = CGRect(x: (size - side) / 2, y: (size - side) / 2, width: side, height: side)
            glyph.cornerRadius = item.photo != nil ? size * 0.26 : 0
            if chipShows[used] != index {
                chipShows[used] = index
                let scale = window?.backingScaleFactor ?? 2
                let image = item.photo ?? NSImage(systemSymbolName: item.symbol, accessibilityDescription: item.label)?
                    .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 16, weight: .semibold).applying(.init(paletteColors: [item.tint])))
                glyph.contents = image?.layerContents(forContentsScale: scale)
                glyph.contentsScale = scale
            }
            iconHits.append((index, back.frame.insetBy(dx: -5, dy: -5)))
            if abs(offset) <= 0.5 { named = (at, item.label) }
            used += 1
        }
        for i in used..<chips.count { chips[i].back.isHidden = true; chipShows[i] = nil }
        name.isHidden = named == nil
        if let named {
            if name.stringValue != named.text { name.stringValue = named.text }
            let size = name.fittingSize
            name.frame = NSRect(x: (named.at.x - size.width / 2).rounded(), y: named.at.y - 16 - 4 - size.height, width: size.width, height: size.height)
        }
        for (i, l) in ticks.enumerated() {
            let k = first + i
            let th = (CGFloat(k) * gap - position * unit) / R               // angle from straight down; ticks are spaced evenly on the rim
            guard abs(th) < thetaMax else { l.isHidden = true; continue }
            let n = CGPoint(x: sin(th), y: -cos(th))                        // outwards from the centre
            let edge = abs(th) / thetaMax                                   // 0 in the middle ... 1 where it tucks in
            // where an icon stands there is no tick (nor right beside it); other long places are ordinary ticks
            let nearest = Int((CGFloat(k) / CGFloat(per)).rounded())
            if standsIcon(nearest) && abs(k - nearest * per) <= 1 { l.isHidden = true; continue }
            let major = items.isEmpty && ((k % per) + per) % per == 0
            // the tick at the middle brightens as it arrives (not all at once half way)
            let chosen = major ? min(1, max(0, (0.6 - abs(CGFloat(k / per) - position)) / 0.2)) : 0
            let len = (major ? 22 : 12) * (1 - 0.3 * edge)
            let mid = R - 3 + len / 2                                       // a tick starts just inside the rim and points outwards
            l.isHidden = false
            l.bounds = CGRect(x: 0, y: 0, width: 4.4, height: len + 2)
            if abs(lengths[i] - len) > 0.05 {                               // a ready shadow path: no offscreen pass per frame
                lengths[i] = len
                l.shadowPath = CGPath(roundedRect: l.bounds, cornerWidth: 2.2, cornerHeight: 2.2, transform: nil)
            }
            l.position = CGPoint(x: c.x + n.x * mid, y: c.y + n.y * mid)
            l.transform = CATransform3DMakeRotation(atan2(n.y, n.x) + .pi / 2, 0, 0, 1)
            l.opacity = Float(pow(cos(edge * .pi / 2), 0.8) * (major ? 0.7 + 0.3 * chosen : 0.5))
        }
        CATransaction.commit()
    }
}

func makeLabel(_ size: CGFloat, _ weight: NSFont.Weight, _ color: NSColor, mono: Bool = false,
               align: NSTextAlignment = .left) -> NSTextField {
    let l = NSTextField(labelWithString: "")
    l.font = mono ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.alignment = align
    l.isBezeled = false
    l.lineBreakMode = .byTruncatingTail
    return l
}

func makeSymbolButton(_ name: String, _ pt: CGFloat, _ tint: NSColor) -> NSButton {
    let b = FeedbackButton()
    b.isBordered = false
    b.imagePosition = .imageOnly
    b.imageScaling = .scaleNone
    b.contentTintColor = tint
    b.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: pt, weight: .bold))
    return b
}

/// A capsule button with words (30pt tall). `primary`: the main action, light with dark words.
func makeTextButton(_ title: String, primary: Bool = false) -> NSButton {
    let b = FeedbackButton()
    b.isBordered = false
    b.imagePosition = .noImage
    b.capsule = true
    b.title = title
    b.wantsLayer = true
    b.layer?.cornerRadius = 15
    styleTextButton(b, primary: primary)
    return b
}

func styleTextButton(_ b: NSButton, primary: Bool) {
    (b as? FeedbackButton)?.shade = primary ? .black : .white
    b.attributedTitle = NSAttributedString(string: b.title, attributes: [
        .font: NSFont.systemFont(ofSize: 12.5, weight: .semibold),
        .foregroundColor: primary ? NSColor.black : NSColor.white])
    b.layer?.backgroundColor = NSColor(white: 1, alpha: primary ? 0.92 : 0.16).cgColor
}

/// Where a dragged file lands: dashes in the pin outline's rhythm round a faint patch, marching clockwise all the way
/// round while it is on offer.
final class DropZoneView: NSView {
    private static let radius: CGFloat = 14
    private let line = CAShapeLayer()
    private var period = PinOutline.period        // one dash and gap, stretched so a whole number of them goes round
    init(color: NSColor) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = color.withAlphaComponent(0.1).cgColor
        layer?.cornerRadius = Self.radius
        line.fillColor = nil; line.strokeColor = color.cgColor; line.lineWidth = 2
        line.lineDashPattern = PinOutline.pattern(closed: 0)
        layer?.addSublayer(line)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsLayout = true }
    }
    override func layout() {
        super.layout()
        let r = bounds.insetBy(dx: 1, dy: 1)
        guard r.width > 0, r.height > 0 else { return }
        let rad = min(Self.radius - 1, r.height / 2, r.width / 2)
        // one closed loop, clockwise on screen (y up): along the top, down the right, back along the bottom, up the left
        let corners = [CGPoint(x: r.maxX, y: r.maxY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.minX, y: r.maxY)]
        let path = CGMutablePath()
        path.move(to: CGPoint(x: r.minX + rad, y: r.maxY))
        for i in 0..<4 { path.addArc(tangent1End: corners[i], tangent2End: corners[(i + 1) % 4], radius: rad) }
        path.closeSubpath()
        // a whole number of dashes round the loop, so there is no seam where it meets itself
        let length = 2 * (r.width - 2 * rad) + 2 * (r.height - 2 * rad) + 2 * .pi * rad
        let step = length / max(1, (length / PinOutline.period).rounded())
        let dash = step * CGFloat(PinOutline.pattern(closed: 0)[0].doubleValue) / PinOutline.period
        CATransaction.begin(); CATransaction.setDisableActions(true)
        line.frame = bounds; line.path = path
        line.lineDashPattern = [NSNumber(value: Double(dash)), NSNumber(value: Double(step - dash))]
        CATransaction.commit()
        if step != period {
            period = step
            if isFlowing { line.removeAnimation(forKey: "flow"); setFlowing(true) }
        }
    }
    var isFlowing: Bool { line.animation(forKey: "flow") != nil }
    /// The dashes march only while the zone is shown (stopping leaves them where they are; never under Reduce Motion).
    func setFlowing(_ on: Bool) {
        if on && !Motion.reduce {
            guard !isFlowing else { return }
            let a = CABasicAnimation(keyPath: "lineDashPhase")      // a falling phase moves the dashes towards the path's end
            a.fromValue = line.lineDashPhase; a.toValue = line.lineDashPhase - period
            a.duration = PinOutline.flowPeriod * Double(period / PinOutline.period); a.repeatCount = .infinity      // 35pt a second
            a.isRemovedOnCompletion = false
            a.preferredFrameRateRange = ambientFrameRate
            line.add(a, forKey: "flow")
        } else if isFlowing {
            let phase = line.presentation()?.lineDashPhase ?? line.lineDashPhase
            CATransaction.begin(); CATransaction.setDisableActions(true)
            line.lineDashPhase = phase
            CATransaction.commit()
            line.removeAnimation(forKey: "flow")
        }
    }
}

/// Swaps the glyph in one step: no cross-fade, and no stale glyph left behind in the layer (play drawn over pause).
func setSymbol(_ b: NSButton, _ name: String, _ pt: CGFloat) {
    let key = "\(name)@\(pt)"
    let feedback = b as? FeedbackButton
    // unchanged and still showing our glyph: do not touch the image (refreshUI runs very often)
    if let feedback, feedback.symbolKey == key, feedback.symbolImage != nil, feedback.image === feedback.symbolImage { return }
    let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: pt, weight: .bold))
    b.layer?.removeAnimation(forKey: "surface")       // a hover fade in flight would cross-fade the two glyphs
    NSAnimationContext.beginGrouping()
    NSAnimationContext.current.allowsImplicitAnimation = false
    CATransaction.begin(); CATransaction.setDisableActions(true)
    b.image = image                                   // no cross-fade; the press animation keeps running
    b.needsDisplay = true
    CATransaction.commit()
    NSAnimationContext.endGrouping()
    feedback?.symbolKey = key; feedback?.symbolImage = image
}


/// A subtle hover surface and a short press response keep icon-only controls discoverable.
final class FeedbackButton: NSButton {
    override var focusRingType: NSFocusRingType { get { .none } set {} }   // the system ring follows the glyph's old shape; we draw our own
    /// The glyph `setSymbol` last installed; a different image (set elsewhere) invalidates it.
    fileprivate var symbolKey: String?
    fileprivate weak var symbolImage: NSImage?
    private var hoverArea: NSTrackingArea?
    private var hovering = false
    /// A button with words is a capsule that is filled all the time: its hover / press shade takes the same shape.
    var capsule = false
    var shade: NSColor = .white                  // what that shade is made of (black on a light capsule)
    // a disabled capsule keeps the click: passed on, it would count as a tap on the card and close the island
    override func mouseDown(with event: NSEvent) { if isEnabled || !capsule { super.mouseDown(with: event) } }
    override func mouseUp(with event: NSEvent) { if isEnabled || !capsule { super.mouseUp(with: event) } }
    override var acceptsFirstResponder: Bool { isEnabled }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area); hoverArea = area
    }
    override func mouseEntered(with event: NSEvent) { hovering = true; fadeSurface(0.14); needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovering = false; fadeSurface(0.24); needsDisplay = true }
    /// The hover / press surface appears and goes softly: cross-fades to the next drawing.
    private func fadeSurface(_ duration: CFTimeInterval) {
        guard let layer else { return }
        let t = CATransition(); t.type = .fade; t.duration = duration
        layer.add(t, forKey: "surface")
    }
    override func draw(_ dirtyRect: NSRect) {
        if isEnabled && (hovering || isHighlighted) {
            shade.withAlphaComponent(isHighlighted ? 0.22 : 0.1).setFill()
            let inset: CGFloat = capsule ? 0 : 2, r = capsule ? bounds.height / 2 : 10
            NSBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: r, yRadius: r).fill()
        }
        if capsule {            // the words as given: the cell would grey a disabled title on top of our own dimming
            let size = attributedTitle.size()
            attributedTitle.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
        } else {
            super.draw(dirtyRect)
        }
        drawKeyboardFocusRing(inset: capsule ? 1 : 2, radius: capsule ? bounds.height / 2 - 1 : 10)
    }
    override func highlight(_ flag: Bool) {
        super.highlight(flag); fadeSurface(flag ? 0.05 : 0.2); needsDisplay = true
        guard !Motion.reduce else { return }
        wantsLayer = true
        // A layer-backed view's layer keeps its anchor point at the corner, so a plain scale would shrink towards the corner:
        // scale about the centre by wrapping it in translations. The end state is held (fill) so a long press stays pressed.
        func about(_ scale: CGFloat) -> CATransform3D {
            let c = CGPoint(x: bounds.midX, y: bounds.midY)
            var t = CATransform3DMakeTranslation(c.x, c.y, 0)
            t = CATransform3DScale(t, scale, scale, 1)
            return CATransform3DTranslate(t, -c.x, -c.y, 0)
        }
        // from wherever it is now, so a quick tap never jumps; it dips fast and springs back
        let from = layer?.presentation()?.transform ?? CATransform3DIdentity
        let animation: CABasicAnimation
        if flag {
            animation = CABasicAnimation(keyPath: "transform")
            animation.duration = 0.1; animation.timingFunction = Motion.appear
        } else {
            animation = Motion.spring("transform", .pop)
        }
        animation.fromValue = NSValue(caTransform3D: from); animation.toValue = NSValue(caTransform3D: about(flag ? 0.88 : 1))
        animation.fillMode = .both; animation.isRemovedOnCompletion = false
        layer?.add(animation, forKey: "buttonPress")
    }
}

/// The focus ring appears only after the user starts Tab navigation, not when the island is merely opened with the shortcut.
enum KeyboardFocus { static var visible = false }       // main thread only, like all the UI that reads it

/// Shared by every focusable control: no system ring (it follows the glyph's old shape), our own ring only after Tab.
class FocusableControl: NSView {
    override var focusRingType: NSFocusRingType { get { .none } set {} }
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
}

extension NSView {
    /// Draws the keyboard focus ring when this view is the first responder of the key window and Tab navigation is active.
    func drawKeyboardFocusRing(inset: CGFloat, radius: CGFloat) {
        guard KeyboardFocus.visible, window?.isKeyWindow == true, window?.firstResponder === self else { return }
        NSColor.keyboardFocusIndicatorColor.setStroke()
        let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: inset), xRadius: radius, yRadius: radius)
        ring.lineWidth = 2; ring.stroke()
    }
}
