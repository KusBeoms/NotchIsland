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
        case .otherMedia(let app): return media != nil && other(app) != nil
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
        for o in others where media != nil && !actOrder.contains(.otherMedia(o.media.bundleID)) { actOrder.append(.otherMedia(o.media.bundleID)) }
        func gone(_ k: ActKind) -> Bool {
            switch k {
            case .file(let u): return !files.contains(u)
            case .transfer, .otherMedia: return !isActive(k)
            default: return false
            }
        }
        for k in actOrder where gone(k) {          // the views of a transfer or a further player die with it
            switch k {
            case .transfer, .otherMedia: slotItems.removeValue(forKey: k)
            default: break
            }
        }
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
        case .otherMedia(let app): return other(app)?.media.playing == true ? 2 : 3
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
        case .media, .otherMedia: return .media
        case .timer: return .timer
        case .charging, .lowBattery, .airpods: return .banner
        case .privacy, .calendar, .transfer: return .info
        case .file: return .file
        }
    }

    /// The dial is shown along the bottom of an open activity card when there is more than one activity to choose from.
    var dialShown: Bool { !hudActive && !dropping && note == nil && banner == nil && alertText == nil && acts.count >= 2 && cardKind != nil }
    var dialMargin: CGFloat { (shape == .expanded && dialShown) ? 62 : 0 }       // room under the island for the dial's ticks
    var scrollHolding: Bool { dialShown && shape == .expanded && (dialTracking || Date().timeIntervalSince(lastScrollAt) < 0.8) }

    // MARK: the dial
    // It behaves like Apple's dials (the camera's zoom dial, a picker): the wheel follows the finger one to one and never
    // moves by itself while touched; a flick coasts and comes to rest exactly on an activity; past the first or the last it
    // gives like a rubber band; the trackpad ticks as each activity passes the mark.

    /// Finger travel (and travel along the rim) from one activity to the next.
    static let dialStep = DialView.gap * CGFloat(DialView.perMajor)

    /// Two fingers sideways: the dial (or the HUD's slider, or the song position).
    func handleScroll(_ e: NSEvent) {
        if body == .note { c.noteView.scroll(by: -e.scrollingDeltaY * (e.hasPreciseScrollingDeltas ? 1 : 10)); return }
        guard e.hasPreciseScrollingDeltas else { return }
        let finger = e.isDirectionInvertedFromDevice ? e.scrollingDeltaX : -e.scrollingDeltaX     // fingers moving left < 0
        if !e.momentumPhase.isEmpty && dialSwallow {                      // the wheel coasts by itself, not on the system's
            if e.momentumPhase.contains(.ended) || e.momentumPhase.contains(.cancelled) { dialSwallow = false }
            return
        }
        if e.phase.contains(.began) || e.phase.contains(.mayBegin) {
            dialSwallow = false; dialCaptured = false
            // a finger on a coasting wheel stops it (and lifting then settles it)
            if shape == .expanded && dialShown && view.dial.isCoasting && overDial(e) { dialBegin(); dialCaptured = true }
        }
        if dialCaptured {                                                 // a swipe that began on the dial stays the dial's
            guard shape == .expanded, dialShown else { dialCaptured = false; dialTracking = false; return }
            if e.phase.contains(.ended) || e.phase.contains(.cancelled) {
                dialCaptured = false; dialSwallow = true
                dialRelease()
            } else {
                dialMove(finger)
                if e.phase.isEmpty { dialReleaseSoon() }
            }
            return
        }
        guard abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) else { return }   // sideways swipes only
        if hudActive {                                                       // volume / brightness HUD: sideways = the slider
            hudDragged(min(1, max(0, hudValue + Float(finger) / 400)))
            return
        }
        guard shape == .expanded else { return }
        if lyricsVisible, let media = c.cards[.media], c.lyricsPane.frame.contains(media.convert(e.locationInWindow, from: nil)) { return }
        guard dialShown, overDial(e) else {                                  // on the card itself
            if cardKind == .media, let m = media, m.duration > 0 { scrubBy(finger / 450, m) }
            return
        }
        guard e.momentumPhase.isEmpty else { return }                      // momentum from a swipe elsewhere does not turn it
        dialBegin(); dialCaptured = true
        dialMove(finger)
        if e.phase.isEmpty { dialReleaseSoon() }                           // (a device without phases: gone quiet = let go)
    }

    /// Over the dial, or the lower part of the card just above it.
    private func overDial(_ e: NSEvent) -> Bool { view.convert(e.locationInWindow, from: nil).y < view.bottomInset + 66 }

    private func dialReleaseSoon() {
        dialSettle?.invalidate()
        let t = Timer(timeInterval: 0.18, repeats: false) { [weak self] _ in
            guard let s = self, s.dialCaptured else { return }
            s.dialCaptured = false; s.dialRelease()
        }
        RunLoop.main.add(t, forMode: .common); dialSettle = t
    }

    /// Click and drag on the dial: the same wheel, held by the pointer.
    func dialDragged(_ dx: CGFloat, _ phase: Int) {
        guard shape == .expanded, dialShown else { return }
        switch phase {
        case 0: dialBegin()
        case 1: dialMove(dx)
        default: dialRelease()
        }
    }

    /// A click on the wheel (no drag) turns to the activity there.
    func dialTapped(_ offset: CGFloat) {
        dialTracking = false
        guard shape == .expanded, dialShown else { return }
        let target = Int(min(max((view.dial.position + offset).rounded(), 0), CGFloat(acts.count - 1)))
        dialPos = CGFloat(target); lastScrollAt = Date()
        view.dial.coast(to: CGFloat(target), velocity: 0)
        if target != dialIndex { haptic(.alignment) }
        dialIndex = target
        dialShow(target)
    }

    private func dialBegin() {
        view.dial.hold()
        dialSettle?.invalidate()
        dialTracking = true
        dialPos = view.dial.position
        dialIndex = Int(min(max(dialPos.rounded(), 0), CGFloat(max(acts.count - 1, 0))))
        dialStart = dialIndex; dialPastEnd = false
        dialSamples = [(CACurrentMediaTime(), dialPos)]
        lastScrollAt = Date()
        wake()
    }

    /// The fingers moved by `finger` points.
    private func dialMove(_ finger: CGFloat) {
        lastScrollAt = Date()
        holdH = max(holdH, tallestCard)           // turning: the island is as tall as it can get, so the wheel stays put
        let now = CACurrentMediaTime(), end = CGFloat(max(acts.count - 1, 0))
        dialPos -= finger / App.dialStep
        dialSamples.append((now, dialPos))
        while dialSamples.count > 2 && now - dialSamples[0].t > 0.1 { dialSamples.removeFirst() }
        view.dial.set(App.rubberBand(dialPos, end), animated: false)
        let index = Int(min(max(dialPos.rounded(), 0), end))
        if index != dialIndex { dialIndex = index; haptic(.alignment); dialShow(index) }
        let past = dialPos < -0.15 || dialPos > end + 0.15
        if past && !dialPastEnd { haptic(.levelChange) }                  // one knock at the end
        dialPastEnd = past
    }

    /// Past either end the wheel gives less and less, like a rubber band.
    static func rubberBand(_ x: CGFloat, _ end: CGFloat) -> CGFloat {
        func give(_ over: CGFloat) -> CGFloat { (1 - 1 / (over * 0.55 / 0.8 + 1)) * 0.8 }
        if x < 0 { return -give(-x) }
        if x > end { return end + give(x - end) }
        return x
    }

    /// Let go: a flick carries on to where its speed takes it, a still finger settles on the nearest.
    func dialRelease() {
        dialTracking = false
        dialSettle?.invalidate()
        lastScrollAt = Date()
        guard shape == .expanded, dialShown else { return }
        var velocity: CGFloat = 0                                         // activities per second, over the last moments
        if let first = dialSamples.first, let last = dialSamples.last, CACurrentMediaTime() - last.t < 0.07, last.t - first.t > 0.001 {
            velocity = (last.pos - first.pos) / CGFloat(last.t - first.t)
        }
        // where a flick would coast to at Apple's fast deceleration (UIScrollView's `.fast`: speed x 0.1s)
        var target = Int((dialPos + velocity * 0.1).rounded())
        // a flick moves at least one in its direction
        if abs(velocity) > 2, target == dialStart, (velocity > 0) == (dialPos > CGFloat(dialStart)) { target += velocity > 0 ? 1 : -1 }
        target = min(max(target, 0), acts.count - 1)
        dialPos = CGFloat(target); dialIndex = target
        view.dial.coast(to: CGFloat(target), velocity: velocity)
        dialShow(target)                                                  // the card goes straight there, not through the others
    }

    private func dialShow(_ index: Int) {
        let a = acts
        guard a.indices.contains(index), a[index] != cardKind else { return }
        selected = a[index]; wake()
    }

    /// The tallest the open island can get while turning through the running activities.
    var tallestCard: CGFloat {
        (acts.map { notchH + expandedExtraFor(bodyFor($0)) }.max() ?? 0) * (1 + expandedSwell)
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
        case .media?, .otherMedia?: return .media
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
    /// While several play, a player's side of the notch shows its cover and its own bars.
    func pairsMedia(_ k: ActKind) -> Bool { !others.isEmpty && App.isMedia(k) }
    func slotView(_ k: ActKind) -> (view: NSView, size: CGSize) {
        guard let it = slotItem(k) else { return (NSView(), .zero) }
        if pairsMedia(k), shape != .expanded, let pair = it.pair { return (pair, MediaPairView.size) }
        return showsDetail(k) ? (it.detail, it.detailSize) : (it.icon, CGSize(width: 24, height: 24))
    }
    func slotWing(_ k: ActKind) -> CGFloat {                       // room beside the notch for that slot
        if pairsMedia(k) { return MediaPairView.size.width + 22 }
        return showsDetail(k) ? (slotItem(k)?.detailSize.width ?? 38) + 20 : iconWing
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
