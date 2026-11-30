import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

// MARK: - Which activities are running, which card shows, and the dial that switches between them.

extension App {
    // MARK: activities

    var chargeLevel: Int { demoActsN != nil ? 55 : (battery?.level ?? 0) }
    var lowLevel: Int { demoActsN != nil ? 12 : (battery?.level ?? 0) }
    var airInfo: AirPodsInfo? { demoActsN != nil ? AirPodsInfo(name: "demo", symbol: "airpodspro", level: 80) : airList.first }

    func isActive(_ k: ActKind) -> Bool {
        switch k {
        case .media: return media != nil
        case .timer: return timer.started
        case .charging, .lowBattery: return demoActsN != nil && demoKinds.contains(k) // preview only; real battery events use transient banners
        case .airpods:    return demoActsN != nil && demoKinds.contains(k)       // real AirPods only show a banner when they connect
        case .privacy: return Settings.privacyEnabled && privacy.isActive
        case .calendar: return Settings.calendarEnabled && featuredEvent != nil
        case .transfer(let id): return Settings.downloadsEnabled && transferMonitor.transfers.contains { $0.id == id }
        case .file(let u): return files.contains(u)
        }
    }

    /// Keeps `actOrder` = the running activities in the order they started.
    func syncActivities() {
        for k in allKinds {
            let on = isActive(k), has = actOrder.contains(k)
            if on && !has { actOrder.append(k) } else if !on && has { actOrder.removeAll { $0 == k } }
        }
        for u in files where !actOrder.contains(.file(u)) { actOrder.append(.file(u)) }
        for t in transferMonitor.transfers where Settings.downloadsEnabled && !actOrder.contains(.transfer(t.id)) { actOrder.append(.transfer(t.id)) }
        func gone(_ k: ActKind) -> Bool {
            switch k {
            case .file(let u): return !files.contains(u)
            case .transfer: return !isActive(k)
            default: return false
            }
        }
        for k in actOrder where gone(k) { if case .transfer = k { slotItems.removeValue(forKey: k) } }     // a transfer's views die with it
        actOrder.removeAll(where: gone)
        rank()
    }

    /// The pocket is one activity, however many files it holds. It shows the file last chosen (otherwise the newest).
    var pocketShown: URL? {
        if case .file(let u)? = selected, files.contains(u) { return u }
        if let u = pocketFile, files.contains(u) { return u }
        return files.last
    }

    private func sameActivity(_ a: ActKind, _ b: ActKind) -> Bool {
        if case .file = a, case .file = b { return true }
        return a == b
    }

    /// Smaller is more pressing: what is about to happen, then what was just looked at, then what is under way, then what
    /// waits, and the pocket last.
    func pressing(_ k: ActKind, now: Date = Date()) -> Int {
        switch k {
        case .timer where timer.finished || (timer.running && timer.mode == .countdown && timer.target - timer.elapsed <= 60): return 0
        case .calendar where featuredEvent.map({ $0.start.timeIntervalSince(now) <= 5 * 60 }) == true: return 0
        case .lowBattery: return 0
        default: break
        }
        if let chosen, sameActivity(chosen.kind, k), now.timeIntervalSince(chosen.at) < 60 { return 1 }
        switch k {
        case .media: return media?.playing == true ? 2 : 3
        case .timer: return timer.running ? 2 : 3
        case .transfer: return 2
        case .file: return 4
        default: return 3
        }
    }

    /// Orders what is running by how pressing it is (the later one first among equals). While a card is open the order
    /// holds still, so that nothing changes places under the pointer; newcomers go to the end.
    private func rank() {
        var running = actOrder.filter { if case .file = $0 { return false }; return true }
        if let u = pocketShown { running.append(.file(u)) }
        let now = Date()
        func key(_ k: ActKind) -> (Int, Int) { (pressing(k, now: now), -(actOrder.firstIndex(of: k) ?? 0)) }
        let ranked = running.sorted { key($0) < key($1) }
        guard shape == .expanded else { rankedOrder = ranked; return }
        let held = rankedOrder.compactMap { old in running.first { sameActivity($0, old) } }
        rankedOrder = held + ranked.filter { !held.contains($0) }
    }

    var acts: [ActKind] {
        // the pocket's entry follows the file it shows now (which may have changed since the order was made)
        let list = rankedOrder.compactMap { k -> ActKind? in
            if case .file = k { return pocketShown.map { .file($0) } }
            return k
        }
        var visible = Array(list.prefix(5))
        if let selected, list.contains(selected), !visible.contains(selected), !visible.isEmpty { visible[visible.count - 1] = selected }
        return visible
    }

    func bodyFor(_ k: ActKind) -> Body {
        switch k {
        case .media: return .media
        case .timer: return .timer
        case .charging, .lowBattery, .airpods: return .banner
        case .privacy, .calendar, .transfer: return .info
        case .file: return .file
        }
    }

    /// The dial is shown along the bottom of an open activity card when there is more than one activity to choose from.
    var dialShown: Bool { !hudActive && !dropping && note == nil && banner == nil && alertText == nil && acts.count >= 2 && cardKind != nil }
    var dialMargin: CGFloat { (shape == .expanded && dialShown) ? 76 : 0 }       // room under the island for the dial's icons and name
    var scrollHolding: Bool { dialShown && shape == .expanded && Date().timeIntervalSince(lastScrollAt) < 1.0 }

    /// Two fingers sideways over the dial turn the wheel: it follows the fingers (and keeps going when they flick it), every tick
    /// is a little magnet, the long ticks (the running activities) also tap the trackpad, and when it stops it settles on the
    /// nearest activity.
    func handleScroll(_ e: NSEvent) {
        if body == .note { c.noteView.scroll(by: -e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 1 : 10)); return }
        guard e.hasPreciseScrollingDeltas, abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) else { return }   // sideways swipes only
        let finger = e.isDirectionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX     // fingers moving left < 0
        if hudActive {                                                       // volume / brightness HUD: sideways = the slider
            hudDragged(min(1, max(0, hudValue + Float(finger) / 400)))
            return
        }
        guard shape == .expanded else { return }
        if lyricsVisible, let media = c.cards[.media], c.lyricsPane.frame.contains(media.convert(e.locationInWindow, from: nil)) { return }
        guard dialShown, view.convert(e.locationInWindow, from: nil).y < view.bottomInset + 66 else {           // on the card itself
            if cardKind == .media, let m = media, m.duration > 0 { scrubBy(finger / 450, m) }
            return
        }
        let now = Date()
        let fresh = e.phase == .began || e.phase == .mayBegin || now.timeIntervalSince(lastScrollAt) > 0.3
        if fresh { dialPos = view.dial.position; dialLastTick = Int((dialPos * CGFloat(DialView.perMajor)).rounded()) }
        lastScrollAt = now
        holdH = max(holdH, mainP.h.cur, mainP.h.tgt)
        let unit = DialView.gap * CGFloat(DialView.perMajor)
        dialPos -= finger / (unit * 1.9)                                                       // fingers left: on to the next (and round again); a gentle ratio
        turnDial()
        dialSettle?.invalidate()
        let t = Timer(timeInterval: 0.14, repeats: false) { [weak self] _ in self?.settleDial() }   // no more events (or momentum): settle
        RunLoop.main.add(t, forMode: .common); dialSettle = t
    }

    /// What stands for an activity on the dial.
    func dialItem(_ k: ActKind) -> DialView.Item {
        var symbol = "circle", tint = NSColor.white, label = ""
        var photo: NSImage?
        switch k {
        case .media: symbol = "music.note"; tint = artColor; label = "음악"; photo = artwork
        case .timer:
            symbol = timer.pomodoro != nil ? "brain.head.profile" : (timer.mode == .countdown ? "hourglass" : "stopwatch")
            tint = accent; label = timer.pomodoro != nil ? "포모도로" : "타이머"
        case .calendar: symbol = "calendar"; tint = calendarTint; label = "일정"
        case .privacy: symbol = privacySymbol; tint = privacyColor; label = privacy.camera ? "카메라" : "마이크"
        case .transfer: symbol = "arrow.down"; tint = transferTint; label = "다운로드"
        case .file(let u):
            let kind = FileKind.of(u, isDirectory: FileLookup.shared.facts(u).isDirectory)
            symbol = kind.symbol; tint = kind.usesSystemIcon ? .white : kind.colors.0
            label = files.count > 1 ? "보관함 \(files.count)" : "파일"
        case .charging: symbol = "bolt.fill"; tint = bannerGreen; label = "충전"
        case .lowBattery: symbol = "battery.25percent"; tint = bannerRed; label = "배터리"
        case .airpods: symbol = airInfo?.symbol ?? "airpods"; label = "AirPods"
        }
        let key = "\(symbol)|\(label)|\(tint)|\(photo.map { "\(ObjectIdentifier($0))" } ?? "")"
        return DialView.Item(key: key, symbol: symbol, tint: tint, label: label, photo: photo)
    }

    /// A tap on an activity's icon on the dial: go straight to it.
    func dialTapped(_ index: Int) {
        let a = acts
        guard shape == .expanded, dialShown, a.indices.contains(index) else { return }
        dialSettle?.invalidate()
        lastScrollAt = .distantPast                        // the wheel turns to what is shown, the short way round
        selected = a[index]; pinned = true
        haptic(.levelChange)
        refreshUI(); applyShape(); wake()
    }

    /// Click and drag on the dial's ticks: the ticks follow the pointer one to one.
    func dialDragged(_ dx: CGFloat, _ phase: Int) {
        guard shape == .expanded, dialShown else { return }
        lastScrollAt = Date()
        switch phase {
        case 0:
            dialSettle?.invalidate()
            dialPos = view.dial.position; dialLastTick = Int((dialPos * CGFloat(DialView.perMajor)).rounded())
            holdH = max(holdH, mainP.h.cur, mainP.h.tgt)
        case 1:
            dialPos -= dx / (DialView.gap * CGFloat(DialView.perMajor))
            turnDial()
        default:
            settleDial()
        }
    }

    /// Shows the wheel where the fingers have it, pulled towards the nearest tick like a detent, and follows it with the card.
    func turnDial() {
        let per = CGFloat(DialView.perMajor)
        let t = dialPos * per
        let n = t.rounded(), f = t - n
        let pulled = n + (f < 0 ? -1 : 1) * 0.5 * pow(min(2 * abs(f), 1), 2.0)       // it dwells on a tick, then slips to the next
        view.dial.set(pulled / per, animated: false)
        let tick = Int(n), perI = DialView.perMajor
        if tick != dialLastTick {
            // the little magnets on the ordinary ticks are silent; a tap on the trackpad only when the wheel catches on one of the
            // long ticks, i.e. on a running activity (also when a quick turn skips past several ticks in one go)
            let lo = min(tick, dialLastTick), hi = max(tick, dialLastTick)
            let caught = (lo...hi).contains { $0 % perI == 0 && $0 != dialLastTick }
            dialLastTick = tick
            if caught, Date().timeIntervalSince(lastDialHaptic) > 0.03 {
                lastDialHaptic = Date()
                haptic(.levelChange)
            }
        }
        let a = acts
        guard !a.isEmpty else { return }
        let idx = ((Int(dialPos.rounded()) % a.count) + a.count) % a.count          // endless: past the last comes the first
        if a[idx] != cardKind { selected = a[idx]; wake() }
    }

    func settleDial() {
        guard shape == .expanded, dialShown, !acts.isEmpty else { return }
        let r = dialPos.rounded()
        let idx = ((Int(r) % acts.count) + acts.count) % acts.count
        dialPos = r
        selected = acts[idx]
        view.dial.set(r, animated: true)
        wake()
    }

    var cardKind: ActKind? { if let s = selected, acts.contains(s) { return s }; return acts.first }

    func bannerFor(_ k: ActKind) -> BannerKind? {
        switch k {
        case .charging:   return .battery(title: "충전 중", level: chargeLevel, color: bannerGreen)
        case .lowBattery: return .battery(title: "배터리 부족", level: lowLevel, color: lowLevel <= 10 ? bannerRed : accent)
        case .airpods:    let d = airInfo; return .airpods(symbol: d?.symbol ?? "airpods", level: d?.level)
        default:          return nil
        }
    }
    /// What the banner body shows: a one-off banner, or the selected charging / AirPods activity.
    var displayBanner: BannerKind? {
        if let b = banner { return b }
        guard !hudActive, alertText == nil, let k = cardKind else { return nil }
        return bannerFor(k)
    }

    var body: Body {
        if hudActive { return .hud }
        if dropping { return .drop }
        if note != nil { return .note }
        if banner != nil { return .banner }
        if timer.finished, cardKind == .timer { return .timer }
        if alertText != nil { return .alert }
        switch cardKind {
        case .media?: return .media
        case .timer?: return .timer
        case .file(_)?: return .file
        case .charging?, .lowBattery?, .airpods?: return .banner
        case .privacy?, .calendar?, .transfer?: return .info
        case nil: return .none
        }
    }
    var hudActive: Bool { Date() < hudUntil }
    var liveActivity: Bool { hudActive || banner != nil || alertText != nil || !acts.isEmpty }
    /// Space beside the notch when a single activity shows its icon on the left and its detail on the right.
    func wingWidth(_ k: ActKind) -> CGFloat {
        // a file's type tag needs room for its whole text, or it slips under the hardware notch
        if case .file = k { return max(50, (slotItem(k)?.detailSize.width ?? 0) + 26) }
        switch k { case .timer, .calendar, .transfer: return 66; case .charging: return 58; case .lowBattery: return 62; case .airpods: return 44; default: return 50 }
    }
    /// What stands for an activity that has one side of the notch: its time or number where that says more than its icon.
    func showsDetail(_ k: ActKind) -> Bool {
        switch k { case .timer, .calendar, .transfer, .charging, .lowBattery: return true; default: return false }
    }
    func slotView(_ k: ActKind) -> (view: NSView, size: CGSize) {
        guard let it = slotItem(k) else { return (NSView(), .zero) }
        return showsDetail(k) ? (it.detail, it.detailSize) : (it.icon, CGSize(width: 24, height: 24))
    }
    func slotWing(_ k: ActKind) -> CGFloat {                       // room beside the notch for that slot
        showsDetail(k) ? (slotItem(k)?.detailSize.width ?? 38) + 20 : iconWing
    }
    var bannerWing: CGFloat { if case .airpods? = displayBanner { return 42 }; return 110 }       // AirPods: just the icon and the ring
    var expandedExtra: CGFloat { expandedExtraFor(body) }
    func expandedExtraFor(_ b: Body) -> CGFloat {
        switch b {
        case .media:  return 122
        case .file: return files.count > 1 ? 150 : 114          // several files: a row of them to pick from
        case .drop: return 62
        case .alert: return Content.alertNeedsTwoLines(alertText ?? "") ? 56 : 38
        case .timer:  return 62
        case .info:   return 66
        case .banner, .hud: return 0
        default:      return 38
        }
    }
}
