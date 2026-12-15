import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

// MARK: - The small slot views of each activity (icons / details beside the notch).

extension App {
    func symbolView(_ name: String, _ pt: CGFloat, _ tint: NSColor) -> NSImageView {
        let v = NSImageView()
        v.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: pt, weight: .semibold))
        v.contentTintColor = tint
        return v
    }

    /// The slot views of an activity. Files get theirs on demand: the file's own icon, nothing else.
    func slotItem(_ k: ActKind) -> SlotItem? {
        if let it = slotItems[k] { return it }
        if case .otherMedia = k {
            let it = makeMediaSlotItem()
            slotItems[k] = it
            return it
        }
        if case .transfer = k {                                 // a progress ring, and the percentage beside it
            let ring = RingView(); ring.color = transferTint
            let it = SlotItem(icon: ring, detail: makeLabel(13, .semibold, transferTint, mono: true, align: .right), detailSize: CGSize(width: 46, height: 18))
            slotItems[k] = it
            return it
        }
        guard case .file(let u) = k else { return nil }
        // the pocket: the file it shows, with how many it holds on a badge
        let icon = FilePreviewView()
        icon.setFile(u)
        icon.count = files.count
        let tag = makeLabel(12, .semibold, fileTagColor(icon.kind), align: .center)
        tag.stringValue = icon.kind.tag(for: u)
        // as wide as its text: "XLSX" or "PAGES" need more than "PDF"
        let it = SlotItem(icon: icon, detail: tag, detailSize: CGSize(width: min(60, ceil(tag.fittingSize.width)), height: 16))
        slotItems[k] = it
        return it
    }

    /// The tag beside the notch in the kind's colour (its lighter shade reads well on black).
    func fileTagColor(_ kind: FileKind) -> NSColor { kind.usesSystemIcon ? NSColor(white: 1, alpha: 0.75) : kind.colors.0 }

    private func makeMediaSlotItem() -> SlotItem {
        let it = SlotItem(icon: ArtView(radius: 6), detail: EqView(), detailSize: CGSize(width: 20, height: 16))
        it.pair = MediaPairView()
        return it
    }

    private func refreshPlayer(_ it: SlotItem, _ m: Media?, _ picture: NSImage?, _ color: NSColor) {
        let source = others.isEmpty ? nil : m?.bundleID          // one player: the bars follow everything the Mac plays
        var views: [(ArtView?, EqView?)] = [(it.icon as? ArtView, it.detail as? EqView)]
        views.append((it.pair?.art, it.pair?.eq))
        for (art, eq) in views {
            art?.setImage(picture)
            guard let eq else { continue }
            eq.color = color; eq.source = source
            let onScreen = usedViews.contains { $0 === eq || $0 === eq.superview }
            eq.setPlaying(m?.playing == true && !islandUnseen && onScreen)
        }
    }

    func makeSlotItems() {
        slotItems[.media] = makeMediaSlotItem()
        slotItems[.timer] = SlotItem(icon: TimerRing(),
                                     detail: makeLabel(13, .semibold, accent, mono: true, align: .right), detailSize: CGSize(width: 46, height: 18))
        slotItems[.charging] = SlotItem(icon: symbolView("bolt.fill", 15, bannerGreen),
                                        detail: makeLabel(13, .semibold, bannerGreen, mono: true, align: .center), detailSize: CGSize(width: 38, height: 18))
        slotItems[.lowBattery] = SlotItem(icon: symbolView("battery.25percent", 16, bannerRed),
                                          detail: makeLabel(13, .semibold, bannerRed, mono: true, align: .center), detailSize: CGSize(width: 38, height: 18))
        slotItems[.airpods] = SlotItem(icon: symbolView("airpods", 17, .white), detail: RingView(), detailSize: CGSize(width: 24, height: 24))
        let dot = NSView(); dot.wantsLayer = true; dot.layer?.cornerRadius = 5; dot.layer?.backgroundColor = accent.cgColor
        slotItems[.calendar] = SlotItem(icon: symbolView("calendar", 15, calendarTint),
                                        detail: makeLabel(13, .semibold, calendarTint, mono: true, align: .right), detailSize: CGSize(width: 46, height: 18))
        slotItems[.privacy] = SlotItem(icon: symbolView("mic.fill", 15, accent), detail: dot, detailSize: CGSize(width: 10, height: 10))
    }

    /// Camera in use is green, microphone orange (like the system's own indicators); both -> the camera's colour.
    var privacyColor: NSColor { privacy.camera ? bannerGreen : accent }
    var privacySymbol: String { privacy.camera ? "video.fill" : "mic.fill" }
    var calendarTint: NSColor { NSColor(red: 0.45, green: 0.72, blue: 1.0, alpha: 1) }
    var transferTint: NSColor { NSColor(red: 0.3, green: 0.75, blue: 1.0, alpha: 1) }

    /// Updates what the small slot views show.
    func refreshSlots() {
        for (kind, item) in slotItems {
            guard case .file(let url) = kind, let icon = item.icon as? FilePreviewView else { continue }
            icon.setFile(url)
            icon.count = files.count
            if let tag = item.detail as? NSTextField {
                setText(tag, icon.kind.tag(for: url))
                let color = fileTagColor(icon.kind)
                if tag.textColor != color { tag.textColor = color }
            }
        }
        if let it = slotItem(.media) { refreshPlayer(it, media, artwork, artColor) }
        for o in others {
            if let it = slotItem(.otherMedia(o.media.bundleID)) { refreshPlayer(it, o.media, o.artwork, o.color) }
        }
        if let it = slotItem(.timer), let l = it.detail as? NSTextField {
            setText(l, timer.text())
            if let ring = it.icon as? TimerRing {
                ring.countdown = timer.mode == .countdown
                ring.pomodoro = timer.pomodoro?.phase
                ring.fraction = timer.mode == .countdown
                    ? CGFloat(timer.target > 0 ? max(0, timer.target - timer.elapsed) / timer.target : 0)     // shrinks
                    : CGFloat(timer.elapsed.truncatingRemainder(dividingBy: 60) / 60)                           // fills, a lap a minute
            }
        }
        for t in transferMonitor.transfers {
            guard let it = slotItems[.transfer(t.id)], let ring = it.icon as? RingView, let l = it.detail as? NSTextField else { continue }
            ring.fraction = CGFloat(t.fraction ?? 0.25)                    // total unknown: a quarter ring instead of a percentage
            setText(l, t.fraction == nil ? "…" : TransferRules.percentText(t.fraction))
        }
        if let it = slotItem(.calendar), let l = it.detail as? NSTextField, let e = featuredEvent { setText(l, CalendarRules.trail(e, now: Date())) }
        if let it = slotItem(.privacy), let icon = it.icon as? NSImageView {
            if icon.identifier?.rawValue != privacySymbol {
                icon.identifier = NSUserInterfaceItemIdentifier(privacySymbol)       // remembers which glyph is set
                icon.image = NSImage(systemSymbolName: privacySymbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 15, weight: .semibold))
            }
            icon.contentTintColor = privacyColor
            it.detail.layer?.backgroundColor = privacyColor.cgColor
        }
        if let it = slotItem(.charging), let l = it.detail as? NSTextField { setText(l, "\(chargeLevel)%") }
        if let it = slotItem(.lowBattery), let l = it.detail as? NSTextField {
            setText(l, "\(lowLevel)%")
            let col = lowLevel <= 10 ? bannerRed : accent
            l.textColor = col; (it.icon as? NSImageView)?.contentTintColor = col
        }
        if let it = slotItem(.airpods), let d = airInfo, let ring = it.detail as? RingView, let icon = it.icon as? NSImageView {
            ring.fraction = CGFloat(d.level ?? 0) / 100
            if icon.toolTip != d.symbol {
                icon.toolTip = d.symbol
                icon.image = NSImage(systemSymbolName: d.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 17, weight: .semibold))
            }
        }
    }

    func fade(_ v: NSView, to a: CGFloat) {
        v.fade(to: a, duration: a > 0 ? 0.28 : 0.2, delay: a > 0 ? 0.04 : 0, timing: a > 0 ? Motion.appear : Motion.leave)
    }

    /// Hands the slot views to the windows that now show them; views that are no longer shown fade out.
    func placeSlots(_ plan: Plan) {
        // where each small view is on screen now, so that one moving to another slot can travel there
        var shownAt: [ObjectIdentifier: NSRect] = [:]
        if motionVisible { for v in usedViews where v.window === panel && v.alphaValue > 0.5 { shownAt[ObjectIdentifier(v)] = v.presentedRect } }
        let oldLeft = c.leftView, oldRight = c.rightView
        var now: [NSView] = []
        func use(_ v: NSView, in host: NSView) {
            now.append(v)
            var entering = false
            if v.superview !== host {
                v.removeFromSuperview(); host.addSubview(v)
                entering = shownAt[ObjectIdentifier(v)] == nil                 // a view that moves over stays visible
                v.alphaValue = entering ? 0 : 1
            }
            if v.alphaValue < 1 {
                // the row comes in a beat later, once a closing card has left the space it appears in
                v.fade(to: 1, duration: 0.3, delay: host === rowView ? 0.12 : 0.04, timing: Motion.appear, from: entering ? 0 : nil)
            }
        }
        // a time or a number reads from the notch outwards on the side it is given
        func align(_ v: NSView, _ a: NSTextAlignment) {
            if let l = v as? NSTextField, l.alignment != .center, l.alignment != a { l.alignment = a }
        }
        if let lk = plan.left, let it = slotItem(lk) {
            // a single activity: icon on the left, detail on the right. Several: one view each (see `slotView`)
            let v = plan.rightDetail ? (view: it.icon, size: CGSize(width: 24, height: 24)) : slotView(lk)
            c.leftView = v.view; c.leftSize = v.size
            align(v.view, .left)
            use(v.view, in: c)
        } else { c.leftView = nil }
        if let rk = plan.right, let it = slotItem(rk) {
            let v = plan.rightDetail ? (view: it.detail, size: it.detailSize) : slotView(rk)
            c.rightView = v.view; c.rightSize = v.size
            align(v.view, .right)
            use(v.view, in: c)
        } else { c.rightView = nil }
        let pitems = plan.row.compactMap { slotItem($0) }
        for it in pitems { align(it.detail, .right); use(it.icon, in: rowView); use(it.detail, in: rowView) }
        showRow(pitems)
        if plan.more > 0 { setText(c.moreL, "+\(plan.more)") }
        c.moreShown = plan.more > 0
        fade(c.moreL, to: plan.more > 0 ? 1 : 0)
        c.needsLayout = true
        let nowIDs = Set(now.map { ObjectIdentifier($0) })
        let stale = usedViews.filter { !nowIDs.contains(ObjectIdentifier($0)) }
        for v in stale {
            // an opening card takes the row's place at once: what is left in the row goes quickly
            if v.superview === rowView && shape == .expanded { v.fade(to: 0, duration: 0.07, timing: Motion.leave) } else { fade(v, to: 0) }
        }
        // what fades out beside the notch keeps riding on its edge
        func departing(_ list: [NSView], _ old: NSView?) -> [NSView] {
            (list + [old].compactMap { $0 }).filter { !nowIDs.contains(ObjectIdentifier($0)) && $0.superview === c }
        }
        c.departingLeft = departing(c.departingLeft, oldLeft)
        c.departingRight = departing(c.departingRight, oldRight)
        usedViews = now
        if !stale.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let s = self else { return }
                let keep = Set(s.usedViews.map { ObjectIdentifier($0) })
                for v in stale where !keep.contains(ObjectIdentifier(v)) { v.removeFromSuperview() }
                s.c.departingLeft.removeAll { $0.superview == nil }
                s.c.departingRight.removeAll { $0.superview == nil }
            }
        }
        if !shownAt.isEmpty {                                     // moved views glide from where they were
            view.layoutSubtreeIfNeeded()
            for v in now { if let from = shownAt[ObjectIdentifier(v)] { v.travel(from: from) } }
        }
    }

    /// Shows or hides the row of the third and later activities. Its views fade one by one (a view that moves between the
    /// row and a wing stays visible on the way); an emptied row goes once they have faded.
    private func showRow(_ items: [SlotItem]) {
        if items.isEmpty {
            guard !rowView.isHidden else { return }
            func remove() { rowView.items = []; rowView.isHidden = true }
            guard motionVisible else { remove(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, self.lastPlan?.row.isEmpty != false else { return }
                remove()
            }
            return
        }
        rowView.items = items
        rowView.isHidden = false
    }
}
