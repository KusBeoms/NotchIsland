import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

// MARK: - The island's window and the lock border.

/// The panel's content: a fixed, transparent surface the island moves on. It never takes an event for itself. Clicks on
/// its empty parts (and on the shadow) reach whatever is below: the window server does that for transparent pixels, as long
/// as the panel's `ignoresMouseEvents` is never set (setting it, even to false, turns that off).
final class CanvasView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

extension App {
    func makePanel(_ frame: NSRect) -> NSPanel {
        let p = IslandPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // Windows above the dragging level (500) cannot be drop targets, so stay just below it: still above menus and the Dock.
        p.level = NSWindow.Level(rawValue: 400)
        p.backgroundColor = .clear
        p.isOpaque = false
        p.hasShadow = false                                  // the system shadow draws a light rim; ShadowView draws a soft one instead
        p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        return p
    }

    /// Big enough for every island there can be (the pasted note is the tallest, up to 60% of the screen), with the swell and
    /// the shadow around it. Centred on the notch and hanging from the top of the screen.
    func canvasFrame() -> NSRect {
        let f = screen.frame
        let width = min(f.width, ceil(max(NoteView.maxWidth, expandedCardWidth, notchW + 2 * 110) * 1.1) + 2 * ShadowView.pad)
        let height = min(f.height, ceil(max(f.height * 0.6, notchH + 190) * 1.1) + ShadowView.pad)
        return NSRect(x: (f.midX - width / 2).rounded(), y: f.maxY - height, width: width.rounded(), height: height.rounded())
    }

    /// The window, the island in it with its shadow, the springs and the display link that drives them.
    func makeIsland() {
        panel = makePanel(canvasFrame())
        let canvas = CanvasView(frame: NSRect(origin: .zero, size: panel.frame.size))
        canvas.wantsLayer = true
        view = IslandView(frame: .zero)
        view.content.notchH = notchH
        mainP = Piece(panel: panel); mainP.active = true; mainP.visible = true
        attachShadow(to: mainP) { [weak self] size in
            notchPath(size.width, size.height, earL: self?.view.earLeft ?? true, earR: self?.view.earRight ?? true)
        }
        if let shadow = mainP.shadow { canvas.addSubview(shadow) }
        canvas.addSubview(view)                              // above its shadow
        panel.contentView = canvas
        jumpSprings()
        link = screen.displayLink(target: self, selector: #selector(animTick(_:)))
        link?.preferredFrameRateRange = Motion.frameRate
        link?.add(to: .main, forMode: .common)
        link?.isPaused = true
        applyGeometry()
        panel.orderFrontRegardless()
        makeSticky(panel)
    }

    /// Puts the island where it belongs for the current shape, without animating.
    func jumpSprings() {
        let r = frame(for: shape)
        mainP.x.jump(r.minX); mainP.w.jump(r.width); mainP.h.jump(r.height)
        mainP.band.jump(bandTarget)
    }

    /// Pinned: a click-through outline along the top edge of the screen that detours round the island (never across its top).
    /// Its window keeps one size (only the outline inside it moves), and it is taken off screen once the fade-out has finished.
    func updateLockBorder() {
        if lockBorder == nil {
            if !lockShown { return }
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = NSWindow.Level(rawValue: 399)
            p.backgroundColor = .clear; p.isOpaque = false; p.hasShadow = false
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
            let v = NSView(); v.wantsLayer = true
            let l = CAShapeLayer(); l.fillColor = nil; l.lineWidth = 4; l.lineCap = .round
            v.layer?.addSublayer(l)
            p.contentView = v; p.alphaValue = 0
            lockBorder = p; lockBorderLayer = l
        }
        guard let p = lockBorder, let l = lockBorderLayer else { return }
        if !lockShown && !p.isVisible { return }
        if lockShown {
            let f = screen.frame
            let stripH = min(f.height, max(1, canvasFrame().height))
            let strip = NSRect(x: f.minX, y: f.maxY - stripH, width: f.width, height: stripH)
            let geometry = LockBorderGeometry(strip: strip, island: lockIsland, earLeft: view.earLeft, earRight: view.earRight)
            if geometry != lockBorderGeometry {                            // the path only changes when the island or its ears do
                lockBorderGeometry = geometry
                if p.frame != strip { p.setFrame(strip, display: false) }
                let W = strip.width, H = strip.height
                let R = lockIsland.offsetBy(dx: -strip.minX, dy: -strip.minY)   // the island in this window's coordinates
                let path = CGMutablePath()                                 // screen top edge, detouring round the island (y is up)
                path.move(to: CGPoint(x: 0, y: H)); path.addLine(to: CGPoint(x: R.minX, y: H))
                path.move(to: CGPoint(x: R.maxX, y: H)); path.addLine(to: CGPoint(x: W, y: H))
                path.addPath(notchPath(R.width, R.height, earL: view.earLeft, earR: view.earRight, openTop: true),
                             transform: CGAffineTransform(translationX: R.minX, y: R.minY))
                CATransaction.begin(); CATransaction.setDisableActions(true)
                l.frame = CGRect(origin: .zero, size: strip.size); l.path = path
                CATransaction.commit()
            }
            let color = (body == .media ? artColor : accent).cgColor
            if l.strokeColor == nil { l.strokeColor = color }
            else if l.strokeColor != color {                                    // a new track / card: blend into the new colour
                let a = CABasicAnimation(keyPath: "strokeColor")
                a.fromValue = l.presentation()?.strokeColor ?? l.strokeColor; a.toValue = color
                a.duration = 0.5; a.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                l.strokeColor = color
                l.add(a, forKey: "strokeColor")
            }
            if !p.isVisible { p.orderFrontRegardless(); makeSticky(p) }      // sticky: stays put while Spaces slide, like the island
        }
        let target: CGFloat = lockShown ? 1 : 0
        if p.alphaValue != target && lockBorderTarget != target {
            lockBorderTarget = target
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.2; $0.timingFunction = Motion.ease; p.animator().alphaValue = target }, completionHandler: { [weak self] in
                guard let self, !self.lockShown, p.alphaValue == 0 else { return }
                p.orderOut(nil); self.lockBorderGeometry = nil               // nothing invisible stays in the window list
            })
        }
        lockBorderTarget = target
    }

    /// A soft shadow of `provider`'s shape behind `piece`, in the same window, so the two always move in the same frame.
    func attachShadow(to piece: Piece, _ provider: @escaping (CGSize) -> CGPath) {
        let v = ShadowView(frame: .zero)
        v.pathProvider = provider
        piece.shadow = v
    }
}
