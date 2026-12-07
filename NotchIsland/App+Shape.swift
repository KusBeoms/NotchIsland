import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

// MARK: - Which shape the island takes, and the animation tick.

extension App {
    func desiredShape() -> Shape {
        if pinned && !liveActivity && !forceOpen { pinned = false }   // nothing left to show
        if !pinned { selected = nil; locked = false; lyricsRequested = false }     // so an ended activity also releases the lock
        if mirrorHidden { return .collapsed }                          // nothing to draw: state is kept, the loop rests
        if missionControl { return acts.isEmpty ? .collapsed : .activity }   // pinned / locked state is kept, only hidden meanwhile
        if forceOpen || pinned || hudActive || dropping || note != nil { return .expanded }
        if pressing || idleHold != nil || Date() < popUntil { return .pressed }
        if Date() < hoverUntil { return .peek }       // hovering only nudges it; a long press opens it
        if !acts.isEmpty { return .activity }
        return .collapsed
    }

    /// Mission Control (three fingers up) puts a full-screen shield window of the WindowManager at layer 19 on screen, and
    /// nothing else does. The Dock's own full-screen window at layer 20 is NOT a sign: with the Dock always showing it is
    /// there all the time. Window names are not used (they are hidden without the screen recording permission).
    /// (Safe to ask on any thread.)
    static func missionControlUp(screen size: CGSize) -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        return missionControlUp(in: list, screen: size)
    }

    static func missionControlUp(in list: [[String: Any]], screen size: CGSize) -> Bool {
        list.contains { w in
            guard (w[kCGWindowOwnerName as String] as? String) == "WindowManager", (w[kCGWindowLayer as String] as? Int) == 19,
                  let b = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: b) else { return false }
            return r.width >= size.width - 1 && r.height >= size.height - 1
        }
    }

    /// The pointer is on the real (hardware) notch.
    var overRealNotch: Bool {
        if let probe = notchPointerProbe { return probe() }
        return NSRect(x: notchLeft, y: screen.frame.maxY - notchH, width: notchW, height: notchH + 4).contains(designPointer)
    }

    func spring(_ s: SpringSpec) { stiffness = s.stiffness; damping = s.friction }

    func applyShape() {
        syncActivities()                             // the list must be current before deciding what is on screen
        let target = desiredShape()
        if target != shape {
            let was = shape
            shape = target
            if target != .peek && target != .pressed { rowRevealed = false }
            if target != .expanded { dialTracking = false; dialCaptured = false }
            if target != .expanded && panel.isKeyWindow { releaseKeyboardFocus() }
            if target == .expanded { fileInfo.removeAll(); c.fileShown = nil }   // size / folder may have changed since it was last opened
            refreshUI()                                // wings/body change with the shape
            switch target {
            case .pressed:   spring(.press)
            case .peek:      spring(.peek)
            case .expanded:  spring(.open)
            case .collapsed: spring(was == .peek ? .unpeek : .close)
            default:         spring(was == .peek ? .unpeek : .compact)
            }
            switch target {                            // resting it is part of the notch: no shadow
            case .peek, .pressed: mainP.shadow?.depth = .lifted
            case .expanded:       mainP.shadow?.depth = .floating
            default:              mainP.shadow?.depth = .flat
            }
        }
        // a longer stay on the island lets the third and later activities down
        let reveal = (shape == .peek || shape == .pressed) && acts.count >= 3
            && hoverEnteredAt.map({ Date().timeIntervalSince($0) >= HoverDwell.rowAfter }) == true
        if reveal != rowRevealed {
            rowRevealed = reveal
            spring(.compact)
            refreshUI()
        }
        let onNotch = overRealNotch
        if !onNotch && !pinClosing { swellSuppressed = false }
        let wantSwell = pinSwell(onNotch: onNotch)
        if wantSwell != expandedSwell {
            if shape == .expanded {
                if wantSwell > expandedSwell { spring(pressedWhileExpanded || pinClosing ? .press : .swell) }  // swells under the pointer, tenses when held
                else if locked { spring(.lockSnap) }                     // pinned: snaps back like a sticker pressed on (착)
                else { spring(.unswell) }
            }
            expandedSwell = wantSwell
        }
        if pinned || locked || pinOutline != nil { updateLockBorder() }          // the pointer may have reached or left the notch
        aimSprings()
    }

    /// The band beside the notch the wings sit in: as tall as the compact island (the wings go down with it while it swells
    /// under the pointer), as tall as the notch otherwise.
    var bandTarget: CGFloat {
        switch shape {
        case .expanded, .collapsed: return notchH
        case .peek:                 return compactH + App.peekDrop
        case .pressed:              return compactH + App.pressDrop
        default:                    return compactH
        }
    }

    /// Points the springs at the current shape and wakes the animation when anything has to move.
    func aimSprings() {
        var wake = false
        func aim(_ s: inout SpringV, _ t: CGFloat) { if abs(t - s.tgt) > 0.01 { s.tgt = t; wake = true } }
        let r = frame(for: shape)
        // While the dial is turned the island keeps the height of its tallest card, so the wheel never moves under the
        // fingers. It is let go a moment after the wheel comes to rest.
        if !scrollHolding { holdH = 0 }
        aim(&mainP.m, dialMargin)
        aim(&mainP.x, r.minX); aim(&mainP.w, r.width); aim(&mainP.h, max(r.height, holdH))
        aim(&mainP.band, bandTarget)
        updateEdgeWidths(r)
        if wake { atRest = false; link?.isPaused = false }
    }

    /// For what rides on the island's edges: beside an open card it stays put while the island swells, and a row that is
    /// fading out keeps its width.
    func updateEdgeWidths(_ r: NSRect) {
        let inner = r.width - 2 * earRadius(r.height)
        if shape == .expanded {
            let s = expandedSize()
            c.restingWidth = s.w - 2 * earRadius(s.h); c.targetWidth = inner
        } else { c.restingWidth = nil; c.targetWidth = nil }
        if lastPlan?.row.isEmpty == false { c.rowWidth = inner - 16 }
    }

    @objc func animTick(_ l: CADisplayLink) {
        pinSnapIfClosed(by: l.targetTimestamp + l.duration)     // what is drawn here is on screen a frame after the target
        let dt = frameDelta(l, &lastFrame)
        let p = mainP!
        if Motion.reduce { p.snap() } else { p.step(dt, stiffness, damping) }
        // Momentum from an interrupted move must never uncover the hardware notch.
        if p.x.cur > notchLeft { p.x.cur = notchLeft; if p.x.vel > 0 { p.x.vel = 0 } }
        if p.x.cur + p.w.cur < notchRight { p.w.cur = notchRight - p.x.cur; if p.w.vel < 0 { p.w.vel = 0 } }
        if p.h.cur < notchH { p.h.cur = notchH; if p.h.vel < 0 { p.h.vel = 0 } }
        let done = p.settled
        if done { p.snap() }
        applyGeometry()
        atRest = done
        if done && !pinClosing { l.isPaused = true; lastFrame = nil }      // (the swelled island rests while the line closes)
    }

    /// Puts what the springs say on screen, all in one transaction: the island, its shadow, the pin outline and what rides
    /// on the island's edges. Nothing here is rounded: layers move between pixels smoothly.
    func applyGeometry() {
        let p = mainP!
        let island = NSRect(x: p.x.cur, y: screen.frame.maxY - p.ty.cur - p.h.cur, width: max(p.w.cur, 1), height: max(p.h.cur, 1))
        let margin = max(p.m.cur, 0)
        CATransaction.begin(); CATransaction.setDisableActions(true)
        c.bandH = p.band.cur
        if view.superview is CanvasView {
            let origin = toDesign(panel.frame).origin
            let local = island.offsetBy(dx: -origin.x, dy: -origin.y)
            view.bottomInset = margin
            view.frame = NSRect(x: local.minX, y: local.minY - margin, width: local.width, height: local.height + margin)
            view.layoutSubtreeIfNeeded()
            if let shadow = p.shadow {
                shadow.frame = local.insetBy(dx: -ShadowView.pad, dy: -ShadowView.pad)
                shadow.needsLayout = true
                shadow.layoutSubtreeIfNeeded()
            }
            updateCardScale(height: island.height)
        }
        if lockIsland != island { lockIsland = island; if pinOutline?.window.isVisible == true { updateOutlineGeometry() } }
        CATransaction.commit()
    }

    /// The open card grows out of the notch with the island, and shrinks back into it as the island closes. (Cards that are
    /// fading out keep the scale they had.)
    func updateCardScale(height: CGFloat) {
        guard let kind = c.activeCard, let card = c.cards[kind] else { return }
        let full = card.frame.height
        let progress = full > notchH ? min(1, max(0, (height - notchH) / (full - notchH))) : 1
        card.setScale(Motion.reduce ? 1 : 0.9 + 0.1 * progress)
    }
}
