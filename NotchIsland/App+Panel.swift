import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

// MARK: - The island's window, pinning it, and its shadow.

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
        let f = designScreen
        let width = min(f.width, ceil(max(NoteView.maxWidth, expandedCardWidth, notchW + 2 * 110) * 1.1) + 2 * ShadowView.pad)
        let height = min(f.height, ceil(max(f.height * 0.6, notchH + 190) * 1.1) + ShadowView.pad)
        return NSRect(x: (f.midX - width / 2).rounded(), y: f.maxY - height, width: width.rounded(), height: height.rounded())
    }

    /// The window, the island in it with its shadow, the springs and the display link that drives them.
    func makeIsland() {
        panel = makePanel(toScreen(canvasFrame()))
        let root = CanvasView(frame: NSRect(origin: .zero, size: panel.frame.size))     // window coordinates
        root.wantsLayer = true
        let canvas = CanvasView(frame: root.bounds)                                    // design coordinates
        canvas.wantsLayer = true
        view = IslandView(frame: .zero)
        view.content.notchH = notchH
        mainP = Piece(panel: panel); mainP.active = true; mainP.visible = true
        attachShadow(to: mainP) { [weak self] size in
            notchPath(size.width, size.height, earL: self?.view.earLeft ?? true, earR: self?.view.earRight ?? true)
        }
        if let shadow = mainP.shadow { canvas.addSubview(shadow) }
        canvas.addSubview(view)                              // above its shadow
        root.addSubview(canvas)
        panel.contentView = root
        layoutCanvas()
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

    // MARK: pinning (the outline, see PinOutline.swift)

    /// What the outline round the island should show now.
    var pinOutlineState: PinOutlineState {
        if islandSuppressed || missionControl { return .hidden }
        if locked { return pressingNotch ? .loosening : .locked }
        // offered only where a tap on the notch would pin it (see pressEnded)
        guard pinned, shape == .expanded, !hudActive, note == nil, !dropping, overRealNotch else { return .hidden }
        return pressingNotch ? .pressing : .offer
    }

    static let swellOffered: CGFloat = 0.04, swellPressed: CGFloat = 0.08, swellClosing: CGFloat = 0.095

    /// The open island swells under the pointer on its notch (a pin is on offer), tenses further while it is held and
    /// while the line is closing, and then lets go with the 착 into its pinned size.
    func pinSwell(onNotch: Bool) -> CGFloat {
        guard shape == .expanded, !hudActive else { return 0 }
        if pinClosing { return Self.swellClosing }
        guard !swellSuppressed, onNotch else { return 0 }
        return pressedWhileExpanded ? Self.swellPressed : Self.swellOffered
    }

    /// The finger is down on the notch of the open island.
    var pressingNotch: Bool { notchPress && pressedWhileExpanded && overRealNotch }

    /// Brings the outline up to date: created when first needed, taken off screen once it has faded.
    /// `tapped`: the user has just pinned or unpinned it.
    func updateLockBorder(tapped: Bool = false) {
        let state = pinOutlineState
        if state != .locked && state != .loosening { pinClosing = false }         // hidden or let go meanwhile
        if pinOutline == nil {
            guard state != .hidden else { return }
            pinOutline = PinOutline()
        }
        guard let outline = pinOutline else { return }
        if state != .hidden {
            updateOutlineGeometry()
            outline.setColor((body == .media ? shownArtColor : accent).cgColor)
        }
        outline.show(state, tapped: tapped)
    }

    /// The outline follows the island's edges while the island moves.
    func updateOutlineGeometry() {
        guard let outline = pinOutline else { return }
        let f = designScreen
        let height = min(f.height, max(1, canvasFrame().height))          // one size: only the paths move
        let strip = NSRect(x: f.minX, y: f.maxY - height, width: f.width, height: height)
        outline.update(LockBorderGeometry(strip: strip, island: lockIsland, scale: uiScale, window: toScreen(strip),
                                          earLeft: view.earLeft, earRight: view.earRight))
    }

    /// A tap on the notch of the open island pins it, or lets it go again.
    func togglePin() {
        locked.toggle()
        pinClosing = locked && !Motion.reduce            // hold the swell until the line has closed
        swellSuppressed = locked && Motion.reduce
        haptic(.levelChange)
        pinTaps += 1
        updateLockBorder(tapped: true)
        if pinClosing {
            link?.isPaused = false                       // animTick watches for the frame in which the line closes
            let tap = pinTaps                            // (in case that frame never comes)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                if self?.pinTaps == tap { self?.releasePinSwell() }
            }
        } else if locked { haptic(.alignment) }          // Reduce Motion: nothing zips shut, it is pinned at once
    }

    /// Asked for every animation frame (`time`: when that frame will be on screen): the island lets go in the very frame
    /// the closing line clicks shut, so the two move as one.
    func pinSnapIfClosed(by time: CFTimeInterval) {
        if pinClosing, let closes = pinOutline?.snapAt, time >= closes { pinSnapped() }
    }

    /// 착: as the line closes the island lets go of its swell and snaps down into its pinned size.
    func pinSnapped() {
        guard locked else { return }
        haptic(.alignment)
        releasePinSwell()
    }

    func releasePinSwell() {
        guard pinClosing else { return }
        pinClosing = false
        swellSuppressed = true                           // stays small until the pointer has left
        applyShape()
        wake()
    }

    /// A soft shadow of `provider`'s shape behind `piece`, in the same window, so the two always move in the same frame.
    func attachShadow(to piece: Piece, _ provider: @escaping (CGSize) -> CGPath) {
        let v = ShadowView(frame: .zero)
        v.pathProvider = provider
        piece.shadow = v
    }
}
