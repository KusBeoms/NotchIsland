import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

// MARK: - Content (flipped: y grows downward from the top of the island)

/// A view that can pick up a file and drag it out. The file under the pointer is decided by `fileForDrag`; once the drop
/// has been accepted somewhere else, `onDragFinished` is told (the file then leaves the pocket).
class FileDragView: NSView, NSDraggingSource {
    var fileForDrag: ((NSEvent) -> URL?)?
    var onDragBegan: (() -> Void)?
    var onPressMoved: (() -> Void)?
    var onDragFinished: ((URL, Bool) -> Void)?
    var downPoint: NSPoint?
    private var draggingURL: URL?

    /// How far the pointer may wander during a press before it counts as a drag, not a tap or a hold.
    static let dragThreshold: CGFloat = 4

    override func mouseDragged(with event: NSEvent) {
        guard draggingURL == nil, let d = downPoint, hypot(event.locationInWindow.x - d.x, event.locationInWindow.y - d.y) > Self.dragThreshold else { return }
        guard let u = fileForDrag?(event) else {
            downPoint = nil; onPressMoved?()                  // dragging, but not a file: the press can no longer become a tap or a long press
            return
        }
        downPoint = nil; draggingURL = u
        onDragBegan?()
        let item = NSDraggingItem(pasteboardWriter: u as NSURL)
        let img = (FilePreviews.shared.cached(for: u) ?? NSWorkspace.shared.icon(forFile: u.path)).copy() as! NSImage
        img.size = NSSize(width: 48, height: 48)
        let at = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: at.x - 24, y: at.y - 24, width: 48, height: 48), contents: img)
        beginDraggingSession(with: [item], event: event, source: self)
    }
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if let u = draggingURL { onDragFinished?(u, !operation.isEmpty) }
        draggingURL = nil
    }
}

/// `.info` is the one generic card of the activities that only report something: an icon, two lines, a value on the right and
/// optionally a thin progress bar (microphone / camera in use, the next calendar event, a download).
enum Body { case none, hud, banner, alert, media, timer, file, drop, info, note }
enum LevelKind { case volume, brightness }

/// Everything that can be a live activity, in the order they are listed when several run at once.
enum ActKind: Hashable { case media, timer, charging, lowBattery, airpods, privacy, calendar, transfer(Int), file(URL) }     // every file in the pocket, and every running transfer, is an activity
let allKinds: [ActKind] = [.media, .timer, .charging, .airpods, .lowBattery, .privacy, .calendar]

/// The two small views an activity can be drawn with: a 24pt icon, and a detail (time, %, equalizer, ring).
final class SlotItem {
    let icon: NSView
    let detail: NSView
    let detailSize: CGSize
    init(icon: NSView, detail: NSView, detailSize: CGSize) { self.icon = icon; self.detail = detail; self.detailSize = detailSize }
    var pillWidth: CGFloat { 24 + 6 + detailSize.width }
}

/// One critically-damped-ish spring channel.
struct SpringV {
    var cur: CGFloat = 0, vel: CGFloat = 0, tgt: CGFloat = 0
    mutating func step(_ h: CGFloat, _ k: CGFloat, _ c: CGFloat) { vel += (-k * (cur - tgt) - c * vel) * h; cur += vel * h }
    var settled: Bool { abs(cur - tgt) < 0.1 && abs(vel) < 2 }
    mutating func snap() { cur = tgt; vel = 0 }
    mutating func jump(_ v: CGFloat) { cur = v; tgt = v; vel = 0 }
}

/// A soft shadow behind an island: a bigger, click-through window that draws the island's own shape with a blurred shadow.
/// (The system window shadow draws a light hairline around the shape, which does not suit something that merges with the notch.)
final class ShadowView: NSView {
    static let pad: CGFloat = 36                                  // room around the island for the blur
    var pathProvider: ((CGSize) -> CGPath)?
    private let shape = CAShapeLayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(shape)
        shape.fillColor = NSColor.black.cgColor
        shape.shadowColor = NSColor.black.cgColor
        shape.shadowOpacity = 0.4
        shape.shadowRadius = 12
        shape.shadowOffset = CGSize(width: 0, height: -5)       // falls a little downwards
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        let pad = ShadowView.pad
        let size = CGSize(width: max(bounds.width - 2 * pad, 1), height: max(bounds.height - 2 * pad, 1))
        let path = pathProvider?(size) ?? CGPath(rect: CGRect(origin: .zero, size: size), transform: nil)
        var move = CGAffineTransform(translationX: pad, y: pad)
        let placed = path.copy(using: &move) ?? path
        CATransaction.begin(); CATransaction.setDisableActions(true)
        shape.frame = bounds
        shape.path = placed
        shape.shadowPath = placed
        CATransaction.commit()
    }
}

/// A window (the island itself, the detached icon, the pill under the notch) and the springs that move it.
final class Piece {
    let panel: NSPanel
    var shadow: NSPanel?
    var x = SpringV(), w = SpringV(), h = SpringV(), ty = SpringV()    // left edge, width, height, distance from the top of the screen
    var m = SpringV()                                                  // extra room under the island (for the dial)
    var fullW: CGFloat = 1
    var active = false      // wants to be on screen
    var visible = false     // is on screen (an inactive piece stays until it has shrunk away)
    init(panel: NSPanel) { self.panel = panel }
    var settled: Bool { x.settled && w.settled && h.settled && ty.settled && m.settled }
    func snap() { x.snap(); w.snap(); h.snap(); ty.snap(); m.snap() }
}

/// A second activity row embedded in the notch body.
final class ActivityRowView: FileDragView {
    var onPress: (() -> Void)?
    var onRelease: ((Bool) -> Void)?
    var items: [SlotItem] = [] { didSet { needsLayout = true } }
    private(set) var itemFrames: [NSRect] = []
    var withDetail = false { didSet { needsLayout = true } }
    private let shapeMask = CAShapeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.mask = shapeMask
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let r = bounds.height / 2
        CATransaction.begin(); CATransaction.setDisableActions(true)
        shapeMask.frame = bounds
        shapeMask.path = CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil)
        CATransaction.commit()
        let widths = items.map { withDetail ? $0.pillWidth : 24 }
        let total = widths.reduce(0, +) + 16 * CGFloat(max(items.count - 1, 0))
        var x = (bounds.width - total) / 2
        itemFrames = []
        for (it, wd) in zip(items, widths) {
            itemFrames.append(NSRect(x: x - 8, y: 0, width: wd + 16, height: bounds.height))
            it.icon.frame = NSRect(x: x, y: (bounds.height - 24) / 2, width: 24, height: 24)
            if withDetail {
                it.detail.frame = NSRect(x: x + 30, y: (bounds.height - it.detailSize.height) / 2,
                                         width: it.detailSize.width, height: it.detailSize.height)
            }
            x += wd + 16
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let sv = superview else { return nil }
        return bounds.contains(convert(point, from: sv)) ? self : nil
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { downPoint = event.locationInWindow; onPress?() }
    override func mouseUp(with event: NSEvent) { onRelease?(bounds.contains(convert(event.locationInWindow, from: nil))) }
}

final class Content: Flip {
    let activityRow = ActivityRowView(frame: .zero)
    var notchH: CGFloat = 32
    var bandH: CGFloat = 32          // height of the top band the wings live in (taller while compact)
    var body: Body = .none
    var ending = false               // everything is going away: fade slowly
    var leftView: NSView?            // slot views drawn beside the notch (managed by App)
    var rightView: NSView?
    var rightSize = CGSize(width: 24, height: 24)
    var bannerSymbol = ""
    var fileShown: URL?
    static let dimmedAlpha: CGFloat = 0.35                  // a disabled button that is otherwise shown (file gone: Reveal is off)
    /// Enables / disables "Reveal in Finder" and keeps its dimming in step with the fade logic below, which would otherwise
    /// overwrite a dim set directly (the next visibility pass animates the alpha back to 1).
    func setRevealEnabled(_ enabled: Bool) {
        fRevealB.isEnabled = enabled
        let key = ObjectIdentifier(fRevealB)
        if let shown = lastAlpha[key], shown > 0 { let a = enabled ? 1 : Self.dimmedAlpha; lastAlpha[key] = a; fRevealB.alphaValue = a }
    }
    private var lastVisibilityBody: Body?                 // the body the last `applyVisibility` showed
    var leftSize = CGSize(width: 24, height: 24)
    private var lastAlpha: [ObjectIdentifier: CGFloat] = [:]

    private var transitionKey = ""

    func transition(to key: String) {
        guard transitionKey != key else { return }
        let hadContent = !transitionKey.isEmpty
        transitionKey = key
        guard hadContent, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        for v in [art, titleL, artistL, fIcon, fName, fSub, tTime, tLabel] where v.alphaValue > 0.3 {
            v.wantsLayer = true
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.25; fade.toValue = 1; fade.duration = 0.22
            v.layer?.add(fade, forKey: "activityChange")
            let slide = CABasicAnimation(keyPath: "transform.translation.y")
            slide.fromValue = 5; slide.toValue = 0; slide.duration = 0.24
            slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
            v.layer?.add(slide, forKey: "activitySlide")
        }
    }

    var lyricsVisible = false { didSet { if lyricsVisible != oldValue { slideSideColumn = true; needsLayout = true } } }
    private var slideSideColumn = false      // the next layout moves the cover and the level bars instead of jumping
    var mediaCardWidth: CGFloat?
    let lyricsB = makeSymbolButton("quote.bubble", 14, .white)
    let lyricsPane = LyricsPanelView(frame: .zero)

    // media body
    let art = ArtView(radius: 10)
    let titleL = makeLabel(15, .semibold, .white)
    let artistL = makeLabel(14, .regular, NSColor(white: 1, alpha: Tone.secondary))
    let bodyEq = EqView()
    let progress = ProgressBar()
    let elapsedL = makeLabel(11, .medium, NSColor(white: 1, alpha: Tone.secondary), mono: true)
    let remainL = makeLabel(11, .medium, NSColor(white: 1, alpha: Tone.secondary), mono: true, align: .right)
    let prevB = makeSymbolButton("backward.fill", 24, .white)
    let playB = makeSymbolButton("pause.fill", 30, .white)
    let nextB = makeSymbolButton("forward.fill", 24, .white)
    // timer body
    let pauseB = makeSymbolButton("pause.fill", 20, accent)
    let cancelB = makeSymbolButton("xmark", 18, .white)
    let tLabel = makeLabel(13, .semibold, accent, align: .right)
    let tTime = makeLabel(30, .semibold, accent, mono: true, align: .right)
    // banner body (charging / AirPods): a pill as tall as the notch, content on both sides of it
    var bannerIsAir = false
    let bTitle = makeLabel(16, .semibold, .white)
    let bPct = makeLabel(16, .semibold, bannerGreen, mono: true, align: .right)
    let bGlyph = BatteryGlyph()
    let bAir = NSImageView()
    let bRing = RingView()
    let aTitle = makeLabel(14, .semibold, .white)
    let aState = makeLabel(12, .medium, .white)
    let aBattery = makeLabel(11, .medium, NSColor(white: 1, alpha: 0.6), align: .right)
    // volume / brightness HUD: icon on the left of the notch, level bar on the right
    let hIcon = NSImageView()
    let hBar = LevelBar()
    var hIconName = ""
    // alert body
    let alertL = makeLabel(15, .semibold, .white, align: .center)
    // file body: the file's icon, name and where it lives; buttons to show it in Finder / let it go
    let fIcon = FilePreviewView()
    let fName: NSTextField = { let l = makeLabel(15, .semibold, .white); l.lineBreakMode = .byTruncatingMiddle; return l }()     // keeps the extension visible
    let fSub = makeLabel(12, .regular, NSColor(white: 1, alpha: Tone.secondary))
    let fRevealB = makeSymbolButton("magnifyingglass", 15, .white)
    let fRemoveB = makeSymbolButton("xmark", 14, .white)
    // info body (see `Body.info`)
    let iIcon = NSImageView()
    let iTitle = makeLabel(15, .semibold, .white)
    let iSub = makeLabel(12, .regular, NSColor(white: 1, alpha: Tone.secondary))
    let iTrail = makeLabel(18, .semibold, .white, mono: true, align: .right)
    let iBar = ThinBar()
    var infoShowsBar = false
    var iIconName = ""
    // note body: pasted text (see PasteNote.swift)
    let noteView = NoteView(frame: .zero)
    // drop body: shown while a file is being dragged towards the notch
    let dropIcon = NSImageView()
    let dropHint = makeLabel(14, .medium, NSColor(white: 1, alpha: 0.75))

    override init(frame: NSRect) {
        super.init(frame: frame)
        for b in [pauseB, cancelB] { b.wantsLayer = true; b.layer?.cornerRadius = 22 }
        pauseB.layer?.backgroundColor = accent.withAlphaComponent(0.28).cgColor
        cancelB.layer?.backgroundColor = NSColor(white: 1, alpha: 0.2).cgColor
        hIcon.contentTintColor = .white
        dropIcon.image = NSImage(systemSymbolName: "tray.and.arrow.down.fill", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 26, weight: .semibold))
        dropIcon.contentTintColor = NSColor(red: 0.45, green: 0.72, blue: 1.0, alpha: 1)
        dropHint.stringValue = "여기에 놓으세요"
        activityRow.withDetail = true
        activityRow.isHidden = true
        addSubview(activityRow)
        fIcon.imageScaling = .scaleProportionallyUpOrDown
        for v in all { addSubview(v); v.alphaValue = 0 }
    }
    required init?(coder: NSCoder) { fatalError() }

    var all: [NSView] {
        [art, titleL, artistL, bodyEq, progress, elapsedL, remainL,
         prevB, playB, nextB, pauseB, cancelB, tLabel, tTime, alertL, bTitle, bPct, bGlyph, bAir, bRing, aTitle, aState, aBattery, hIcon, hBar]
            + [fIcon, fName, fSub, fRevealB, fRemoveB, lyricsPane, lyricsB, dropIcon, dropHint]
            + [iIcon, iTitle, iSub, iTrail, iBar, noteView]
    }

    /// Cover + title + artist: tapping it opens the app that is playing.
    var sourceRect: NSRect { lyricsVisible ? art.frame : art.frame.union(titleL.frame).union(artistL.frame) }

    override func layout() {
        super.layout()
        let w = body == .media ? min(bounds.width, mediaCardWidth ?? bounds.width) : bounds.width
        let pad: CGFloat = 16, top = notchH + 2
        // Lyrics replace the media card's content in place, at the card's own size.
        // The cover and the level bars stay in a column on the left; the lyrics take the rest.
        let sideW: CGFloat = lyricsVisible ? pad + 48 + 4 : 0
        let paneH = max(0, bounds.height - top - 8)
        lyricsPane.frame = NSRect(x: sideW, y: top, width: max(0, w - sideW), height: paneH)
        // wings: the icon tile gets the same margin on the left, top and bottom
        let tile: CGFloat = 24
        let m = max((bandH - tile) / 2, 0)
        let leftInset: CGFloat = bandH > notchH ? m : 14        // compact pill: even margins; expanded: wing icons
        let rightInset: CGFloat = bandH > notchH ? (rightSize.width > tile ? m + 6 : m) : 14
        leftView?.frame = NSRect(x: leftInset, y: (bandH - leftSize.height) / 2, width: leftSize.width, height: leftSize.height)
        rightView?.frame = NSRect(x: w - rightInset - rightSize.width, y: (bandH - rightSize.height) / 2,
                                  width: rightSize.width, height: rightSize.height)
        activityRow.frame = NSRect(x: 8, y: bandH + 1, width: max(0, w - 16), height: 34)
        // media
        let oldArt = art.frame, oldEq = bodyEq.frame
        let sideTop = top + max(0, (paneH - 78) / 2)          // cover (48) + gap (10) + bars (20), centred beside the lyrics
        art.frame = NSRect(x: pad, y: lyricsVisible ? sideTop : top, width: 48, height: 48)
        let tx = pad + 48 + 12, tw = max(0, w - tx - pad - 26)
        titleL.frame = NSRect(x: tx, y: top + 4, width: tw, height: 20)
        artistL.frame = NSRect(x: tx, y: top + 25, width: tw, height: 18)
        bodyEq.frame = lyricsVisible ? NSRect(x: pad + 14, y: sideTop + 58, width: 20, height: 20)
                                     : NSRect(x: w - pad - 20, y: top + 6, width: 20, height: 20)
        progress.frame = NSRect(x: pad, y: top + 50, width: w - 2 * pad, height: 22)      // a taller hit area around the 4pt line
        elapsedL.frame = NSRect(x: pad, y: top + 62, width: 60, height: 14)
        remainL.frame = NSRect(x: w - pad - 60, y: top + 62, width: 60, height: 14)
        let cy = top + 76
        // Keep the original three transport controls centred; lyrics is a small trailing accessory.
        playB.frame = NSRect(x: w / 2 - 25, y: cy, width: 50, height: 40)
        prevB.frame = NSRect(x: w / 2 - 25 - 70, y: cy, width: 50, height: 40)
        nextB.frame = NSRect(x: w / 2 - 25 + 70, y: cy, width: 50, height: 40)
        // While the lyrics are shown the toggle moves to the card's top corner, where the other controls are hidden.
        lyricsB.frame = lyricsVisible ? NSRect(x: w - pad - 24, y: top - 2, width: 24, height: 28)
                                      : NSRect(x: w - pad - 24, y: cy + 6, width: 24, height: 28)
        if slideSideColumn {
            slideSideColumn = false
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, window != nil {
                let targets: [(NSView, NSRect, NSRect)] = [(art, art.frame, oldArt), (bodyEq, bodyEq.frame, oldEq)]
                for (v, _, old) in targets { v.frame = old }           // start from where they were ...
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = 0.22; ctx.allowsImplicitAnimation = true
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    for (v, new, _) in targets { v.animator().frame = new }     // ... and glide to the new spot
                }
            }
        }
        // timer
        pauseB.frame = NSRect(x: pad, y: top + 2, width: 44, height: 44)
        cancelB.frame = NSRect(x: pad + 52, y: top + 2, width: 44, height: 44)
        tLabel.frame = NSRect(x: w - pad - 150, y: top - 2, width: 150, height: 16)
        tTime.frame = NSRect(x: w - pad - 158, y: top + 10, width: 158, height: 42)
        // banner (left/right inset 14 inside the body)
        bTitle.frame = NSRect(x: 14, y: (notchH - 20) / 2, width: 100, height: 20)
        bAir.frame = NSRect(x: 6, y: (notchH - 26) / 2, width: 28, height: 26)
        bGlyph.frame = NSRect(x: w - 14 - 34, y: (notchH - 15) / 2, width: 34, height: 15)
        bPct.frame = NSRect(x: w - 14 - 34 - 8 - 56, y: (notchH - 20) / 2, width: 56, height: 20)
        bRing.frame = NSRect(x: w - 6 - 26, y: (notchH - 26) / 2, width: 26, height: 26)
        if bannerIsAir {
            bAir.frame = NSRect(x: pad, y: top + 9, width: 32, height: 32)
            aTitle.frame = NSRect(x: pad + 44, y: top + 7, width: max(0, w - pad * 2 - 102), height: 18)
            aState.frame = NSRect(x: pad + 44, y: top + 29, width: max(0, w - pad * 2 - 102), height: 16)
            bRing.frame = NSRect(x: w - pad - 28, y: top + 5, width: 28, height: 28)
            aBattery.frame = NSRect(x: w - pad - 70, y: top + 36, width: 70, height: 16)
        }
        // HUD
        hIcon.frame = NSRect(x: pad, y: top + 6, width: 24, height: 24)          // below the notch, icon on the left
        hBar.frame = NSRect(x: pad + 24 + 14, y: top + 7, width: max(0, w - pad - 24 - 14 - pad), height: 22)
        // alert
        alertL.frame = NSRect(x: pad, y: notchH + 6, width: w - 2 * pad, height: 22)
        // file
        fIcon.frame = NSRect(x: pad, y: top, width: 48, height: 48)
        let fx = pad + 48 + 12, fw = max(0, w - fx - pad)
        fName.frame = NSRect(x: fx, y: top + 4, width: fw, height: 20)
        fSub.frame = NSRect(x: fx, y: top + 25, width: fw, height: 16)
        fRevealB.frame = NSRect(x: w - pad - 88, y: top + 52, width: 40, height: 40)
        fRemoveB.frame = NSRect(x: w - pad - 40, y: top + 52, width: 40, height: 40)
        // info
        // the value sits on the title's line, so the second line can use the whole width
        let trailW: CGFloat = 72, ix = pad + 32 + 12
        iIcon.frame = NSRect(x: pad, y: top + 2, width: 32, height: 32)
        iTitle.frame = NSRect(x: ix, y: top + 1, width: max(0, w - ix - pad - trailW - 4), height: 20)
        iSub.frame = NSRect(x: ix, y: top + 22, width: max(0, w - ix - pad), height: 16)
        iTrail.frame = NSRect(x: w - pad - trailW, y: top, width: trailW, height: 22)
        iBar.frame = NSRect(x: pad, y: top + 46, width: max(0, w - 2 * pad), height: 6)
        // note
        noteView.frame = NSRect(x: NoteView.pad, y: top, width: max(0, w - 2 * NoteView.pad), height: max(0, bounds.height - top - 12))
        // drop hint
        dropIcon.frame = NSRect(x: pad, y: top + 6, width: 36, height: 36)
        dropHint.frame = NSRect(x: pad + 46, y: top + 14, width: max(0, w - pad * 2 - 46), height: 20)
    }

    /// Cross-fade every element to what the current shape/body/wings need.
    func applyVisibility(expanded: Bool) {
        let b = body
        let card = expanded && b == .media && !lyricsVisible        // the card's own content; lyrics take its place
        let lyrics = expanded && b == .media && lyricsVisible       // ... except the cover and the level bars, which stay
        let want: [(NSView, Bool)] = [
            (art, card || lyrics), (titleL, card), (artistL, card),
            (bodyEq, card || lyrics), (progress, card),
            (elapsedL, card), (remainL, card),
            (lyricsB, expanded && b == .media), (lyricsPane, expanded && b == .media && lyricsVisible),
            (prevB, card), (playB, card), (nextB, card),
            (pauseB, expanded && b == .timer), (cancelB, expanded && b == .timer),
            (tLabel, expanded && b == .timer), (tTime, expanded && b == .timer),
            (alertL, expanded && b == .alert),
            (bTitle, expanded && b == .banner && !bannerIsAir), (bPct, expanded && b == .banner && !bannerIsAir),
            (bGlyph, expanded && b == .banner && !bannerIsAir),
            (bAir, expanded && b == .banner && bannerIsAir), (bRing, expanded && b == .banner && bannerIsAir),
            (aTitle, expanded && b == .banner && bannerIsAir),
            (aState, expanded && b == .banner && bannerIsAir),
            (aBattery, expanded && b == .banner && bannerIsAir),
            (hIcon, expanded && b == .hud), (hBar, expanded && b == .hud),
            (fIcon, expanded && b == .file), (fName, expanded && b == .file), (fSub, expanded && b == .file),
            (fRevealB, expanded && b == .file), (fRemoveB, expanded && b == .file),
            (dropIcon, expanded && b == .drop), (dropHint, expanded && b == .drop),
            (iIcon, expanded && b == .info), (iTitle, expanded && b == .info), (iSub, expanded && b == .info),
            (iTrail, expanded && b == .info), (iBar, expanded && b == .info && infoShowsBar),
            (noteView, expanded && b == .note),
        ]
        // When one card replaces another only the incoming views fade in; the outgoing ones leave at once. Fading both at the
        // same time shows two half-transparent cards over each other, which reads as a flash.
        let swapping = lastVisibilityBody != nil && lastVisibilityBody != b && want.contains { $0.1 }
        lastVisibilityBody = b
        for (v, on) in want {
            let a: CGFloat = on ? (v === fRevealB && !fRevealB.isEnabled ? Self.dimmedAlpha : 1) : 0
            let key = ObjectIdentifier(v)
            if lastAlpha[key] == a { continue }
            lastAlpha[key] = a
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : (on ? 0.22 : (swapping ? 0 : (ending ? 0.3 : 0.16)))
                ctx.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                v.animator().alphaValue = a
            }
        }
    }
}

