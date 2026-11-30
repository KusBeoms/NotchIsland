import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

// MARK: - Layout plan (which activity goes in which slot) and the island's geometry.

extension App {
    // MARK: layout plan: which activity goes where

    struct Plan: Equatable {
        var left: ActKind?
        var right: ActKind?
        var rightDetail = false         // right slot shows the detail of the same activity (single activity)
        var row: [ActKind] = []         // additional activities inside the extended notch
        var more = 0                    // how many are running but not shown ("+N")
    }

    /// Room for the "+N" at the end of the right side.
    static let moreWidth: CGFloat = 24
    /// How many activities the two sides of the notch leave out (none while the row shows them).
    var moreCount: Int { rowRevealed || acts.count < 2 ? 0 : max(0, rankedOrder.count - 2) }

    func makePlan() -> Plan {
        let a = acts
        if shape == .expanded {
            // an expanded card keeps the other activities as small icons beside the notch
            // only the tall cards have room beside the notch; one-line banners (charging, AirPods...) fill the whole band
            guard !hudActive, banner == nil, alertText == nil, let ck = cardKind, body == .media || body == .timer || body == .file || body == .info else { return Plan() }
            let others = a.filter { $0 != ck }
            switch others.count {
            case 0:  return Plan()
            case 1:  return Plan(left: others[0], right: others[0], rightDetail: true)
            default: return Plan(left: others[0], right: others[1])
            }
        }
        switch a.count {
        case 0:  return Plan()
        case 1:  return Plan(left: a[0], right: a[0], rightDetail: true)
        // one line: the first on the left, the second on the right; the rest only while the pointer stays
        default: return Plan(left: a[0], right: a[1], row: rowRevealed ? Array(a.dropFirst(2)) : [], more: moreCount)
        }
    }

    // MARK: geometry (screen coordinates, y up)

    /// How much lower the island hangs while the pointer is on it, and while it is held.
    static let peekDrop: CGFloat = 4, pressDrop: CGFloat = 7

    var notchLeft: CGFloat { screen.frame.midX - notchW / 2 }
    var notchRight: CGFloat { screen.frame.midX + notchW / 2 }
    /// Height of the compact island. Charging on its own stays within the menu bar (no taller than the notch).
    var compactH: CGFloat { (acts.count == 1 && acts[0] == .charging) ? notchH : notchH + 8 }

    func frame(for s: Shape) -> NSRect {
        let a = acts, n = a.count
        let mid = screen.frame.midX, top = screen.frame.maxY
        func r(_ x: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect { NSRect(x: x, y: top - h, width: w, height: h) }
        func compact(extra: CGFloat, h: CGFloat) -> NSRect {
            switch n {
            case 0: let w = notchW + extra; return r(mid - w / 2, w, h)
            case 1: let w = notchW + 2 * wingWidth(a[0]) + extra; return r(mid - w / 2, w, h)
            default:
                let wl = max(slotWing(a[0]), slotWing(a[1]) + (moreCount > 0 ? App.moreWidth : 0))
                let w = max(notchW + 2 * wl, compactRowWidth + 36) + extra
                return r(mid - w / 2, w, h + compactRowHeight)
            }
        }
        switch s {
        case .collapsed: return r(notchLeft, notchW, notchH)
        case .activity:  return n == 0 ? r(notchLeft, notchW, notchH) : compact(extra: 0, h: compactH)
        case .peek:      return compact(extra: 24, h: (n == 0 ? notchH : compactH) + App.peekDrop)     // wider and a little lower: it reaches for the pointer
        case .pressed:   return compact(extra: 44, h: (n == 0 ? notchH : compactH) + App.pressDrop)    // held: more of both
        case .expanded:
            let (w, h) = expandedSize()
            let k = 1 + expandedSwell                                          // hover / press swell: the whole island scales
            let (sw, sh) = ((w * k).rounded(), (h * k).rounded())              // whole points: text stays sharp at rest
            return r(mid - sw / 2, sw, sh)
        }
    }

    /// Resting size of the open island for the current body (no swell, no lyrics extension).
    func expandedSize() -> (w: CGFloat, h: CGFloat) {
        switch body {
        case .hud:    return (300, notchH + 40)                     // dropped below the notch
        case .note:   return noteSize(note ?? "")
        case .banner:
            if case .airpods? = displayBanner { return (expandedCardWidth, notchH + 64) }
            return (notchW + 2 * bannerWing, notchH)
        default:      return (expandedCardWidth, notchH + expandedExtra)
        }
    }

    var compactRowHeight: CGFloat { rowRevealed && acts.count >= 3 ? 42 : 0 }
    var compactRowWidth: CGFloat {
        guard rowRevealed else { return 0 }
        let items = acts.dropFirst(2).compactMap { slotItem($0) }
        guard !items.isEmpty else { return 0 }
        return 28 + items.reduce(0) { $0 + $1.pillWidth } + 16 * CGFloat(max(items.count - 1, 0))
    }
}
