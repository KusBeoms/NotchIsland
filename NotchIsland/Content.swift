import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps
import UniformTypeIdentifiers

// MARK: - Content (flipped: y grows downward from the top of the island)

/// A view that can pick up a file and drag it out. The file under the pointer is decided by `fileForDrag`; once the drop
/// has been accepted somewhere else, `onDragFinished` is told (the file then leaves the pocket, unless ⌘ was held).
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
        let icon = FileLookup.shared.isSlow(u.path) ? NSWorkspace.shared.icon(for: UTType(filenameExtension: u.pathExtension) ?? .data)
                                                    : NSWorkspace.shared.icon(forFile: u.path)      // (reading it could stall a slow drive)
        let img = (FilePreviews.shared.cached(for: u) ?? icon).copy() as! NSImage
        img.size = NSSize(width: 48, height: 48)
        let at = convert(event.locationInWindow, from: nil)
        item.setDraggingFrame(NSRect(x: at.x - 24, y: at.y - 24, width: 48, height: 48), contents: img)
        beginDraggingSession(with: [item], event: event, source: self)
    }
    // copy only, so the original is never moved away from where it is
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
    // ⌘ means "keep it" here: without this the system would turn it into an operation we do not offer and refuse the drop
    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        if let u = draggingURL { onDragFinished?(u, Self.leavesPocket(operation, modifiers: NSEvent.modifierFlags)) }
        draggingURL = nil
    }
    /// A file dropped somewhere has been taken out of the pocket, unless ⌘ was held to keep it.
    static func leavesPocket(_ operation: NSDragOperation, modifiers: NSEvent.ModifierFlags) -> Bool {
        !operation.isEmpty && !modifiers.contains(.command)
    }
}

/// `.info` is the one generic card of the activities that only report something: an icon, two lines, a value on the right and
/// optionally a thin progress bar (microphone / camera in use, the next calendar event, a download).
enum Body { case none, hud, banner, alert, media, timer, file, drop, info, note }
enum LevelKind { case volume, brightness }

/// Everything that can be a live activity, in the order they are listed when several run at once.
enum ActKind: Hashable { case media, otherMedia(String), timer, charging, lowBattery, airpods, privacy, calendar, transfer(Int), file(URL) }     // every file in the pocket, every running transfer and every further player (by app) is an activity
let allKinds: [ActKind] = [.media, .timer, .charging, .airpods, .lowBattery, .privacy, .calendar]

/// The two small views an activity can be drawn with: a 24pt icon, and a detail (time, %, equalizer, ring).
final class SlotItem {
    let icon: NSView
    let detail: NSView
    let detailSize: CGSize
    var pair: MediaPairView?        // a player's cover and bars side by side, for a side of the notch while two play
    init(icon: NSView, detail: NSView, detailSize: CGSize) { self.icon = icon; self.detail = detail; self.detailSize = detailSize }
    var pillWidth: CGFloat { 24 + 6 + detailSize.width }
}

/// One player's cover with its own bars beside it.
final class MediaPairView: NSView {
    static let size = CGSize(width: 50, height: 24)
    let art = ArtView(radius: 6)
    let eq = EqView()
    init() {
        super.init(frame: NSRect(origin: .zero, size: Self.size))
        addSubview(art); addSubview(eq)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        art.frame = NSRect(x: 0, y: (bounds.height - 24) / 2, width: 24, height: 24)
        eq.frame = NSRect(x: 30, y: (bounds.height - 16) / 2, width: 20, height: 16)
    }
}

/// A soft shadow behind an island: a bigger view that draws the island's own shape with a blurred shadow.
/// (The system window shadow draws a light hairline around the shape, which does not suit something that merges with the notch.)
/// Its shadow pixels let clicks through to whatever is below.
final class ShadowView: NSView {
    static let pad: CGFloat = 36                                  // room around the island for the blur
    var pathProvider: ((CGSize) -> CGPath)?
    private let shape = CAShapeLayer()
    /// How far off the screen the island stands. Resting (flat) it is part of the notch and casts nothing; opened it floats
    /// over the windows; under the pointer it lifts, with a deeper, softer shadow.
    enum Depth {
        case flat, floating, lifted
        var shadow: (opacity: Float, radius: CGFloat) {
            switch self {
            case .flat:     return (0, 12)
            case .floating: return (0.4, 12)
            case .lifted:   return (0.6, 17)
            }
        }
    }
    var depth = Depth.flat {
        didSet {
            guard depth != oldValue else { return }
            let to = depth.shadow, from = shape.presentation() ?? shape
            let (opacity, radius) = (from.shadowOpacity, from.shadowRadius)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            shape.shadowOpacity = to.opacity; shape.shadowRadius = to.radius
            CATransaction.commit()
            guard !Motion.reduce, window != nil else { return }
            for (key, start, end) in [("shadowOpacity", CGFloat(opacity), CGFloat(to.opacity)), ("shadowRadius", radius, to.radius)] {
                let a = CABasicAnimation(keyPath: key)
                a.fromValue = start; a.toValue = end
                a.duration = depth == .flat ? 0.3 : 0.18; a.timingFunction = Motion.appear     // fades as the island settles back
                shape.add(a, forKey: key)
            }
        }
    }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.addSublayer(shape)
        shape.fillColor = NSColor.black.cgColor
        shape.shadowColor = NSColor.black.cgColor
        shape.shadowOpacity = depth.shadow.opacity
        shape.shadowRadius = depth.shadow.radius
        shape.shadowOffset = CGSize(width: 0, height: -5)       // falls a little downwards
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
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

/// The window the island lives in, and the springs that move the island inside it. The window itself never moves while
/// the island does: window frames snap to whole points (which judders) and every resize would lay everything out again.
final class Piece {
    let panel: NSPanel
    var shadow: ShadowView?
    var x = SpringV(), w = SpringV(), h = SpringV(), ty = SpringV()    // left edge, width, height, distance from the top of the screen
    var m = SpringV()                                                  // extra room under the island (for the dial)
    var band = SpringV()                                               // height of the band beside the notch the wings sit in
    var fullW: CGFloat = 1
    var active = false      // wants to be on screen
    var visible = false     // is on screen (an inactive piece stays until it has shrunk away)
    init(panel: NSPanel) { self.panel = panel }
    var settled: Bool { x.settled && w.settled && h.settled && ty.settled && m.settled && band.settled }
    func snap() { x.snap(); w.snap(); h.snap(); ty.snap(); m.snap(); band.snap() }
    func step(_ dt: CGFloat, _ k: CGFloat, _ c: CGFloat) {
        x.step(dt, k, c); w.step(dt, k, c); h.step(dt, k, c); ty.step(dt, k, c); m.step(dt, k, c); band.step(dt, k, c)
    }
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
            // (a view that has moved to a wing meanwhile is not the row's to place any more)
            if it.icon.superview === self { it.icon.frame = NSRect(x: x, y: (bounds.height - 24) / 2, width: 24, height: 24) }
            if withDetail && it.detail.superview === self {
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

/// One card of the open island (music, the timer, a file ...). It keeps that card's resting size and stays centred, so its
/// content is laid out once and never reflows while the island's edges are moving around it.
final class CardView: Flip {
    var arrange: ((CGSize) -> Void)?
    private(set) var scale: CGFloat = 1
    override func layout() { super.layout(); arrange?(bounds.size) }
    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsLayout = true }
    }
    /// The scale in the card's own coordinates: about the middle of its top edge, where it hangs from.
    var scaleTransform: CGAffineTransform { CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: bounds.midX * (1 - scale), ty: 0) }
    /// The card grows out of (and shrinks back into) the notch together with the island.
    func setScale(_ s: CGFloat) {
        guard abs(s - scale) > 0.0005 || (s == 1 && scale != 1) else { return }
        scale = s
        layer?.sublayerTransform = CATransform3DMakeAffineTransform(scaleTransform)
    }
}

final class Content: Flip {
    /// The cards of the open island. The one-line charging banner has none: its parts ride on the island's edges.
    enum Card: CaseIterable { case media, timer, alert, airpods, hud, file, info, note, drop }
    private(set) var cards: [Card: CardView] = [:]
    private(set) var activeCard: Card?          // the open island's card (still that one while the island closes around it)

    let activityRow = ActivityRowView(frame: .zero)
    var notchH: CGFloat = 32 { didSet { if notchH != oldValue { cards.values.forEach { $0.needsLayout = true }; needsLayout = true } } }
    var bandH: CGFloat = 32 { didSet { if bandH != oldValue { needsLayout = true } } }   // height of the band the wings live in (taller while compact)
    var body: Body = .none
    var ending = false               // everything is going away: fade slowly
    var leftView: NSView?            // slot views drawn beside the notch (managed by App)
    var rightView: NSView?
    let moreL = makeLabel(11, .semibold, NSColor(white: 1, alpha: 0.65), align: .center)     // "+N": running but not shown
    var moreShown = false { didSet { if moreShown != oldValue { needsLayout = true } } }
    var departingLeft: [NSView] = [], departingRight: [NSView] = []    // fading out: they still ride on their edge meanwhile
    var rightSize = CGSize(width: 24, height: 24)
    var leftSize = CGSize(width: 24, height: 24)
    /// Inner widths of the island at rest (without the hover swell) and as targeted: what sits beside the notch stays put
    /// while the island swells, and follows its edges the rest of the time. nil: simply the current width.
    var restingWidth: CGFloat? { didSet { if restingWidth != oldValue { needsLayout = true } } }
    var targetWidth: CGFloat? { didSet { if targetWidth != oldValue { needsLayout = true } } }
    var rowWidth: CGFloat? { didSet { if rowWidth != oldValue { needsLayout = true } } }
    var bannerSymbol = ""
    var fileShown: URL?
    static let dimmedAlpha: CGFloat = 0.35                  // a disabled button that is otherwise shown (file gone: open / reveal are off)
    /// Enables / disables the file's actions and keeps their dimming in step with the fade logic below, which would
    /// otherwise overwrite a dim set directly (the next visibility pass fades the alpha back to 1).
    func setFileActionsEnabled(_ enabled: Bool) {
        // the main action is lit up (a pasted file's is "view", any other's "open"), unless it is disabled
        styleTextButton(fViewB, primary: enabled)
        styleTextButton(fOpenB, primary: enabled && !fileIsPasted)
        for b in [fViewB, fOpenB, fRevealB] {
            b.isEnabled = enabled
            let key = ObjectIdentifier(b)
            if let shown = lastAlpha[key], shown > 0 { let a = enabled ? 1 : Self.dimmedAlpha; lastAlpha[key] = a; b.fade(to: a, duration: 0) }
        }
    }
    private var lastVisibilityBody: Body?                 // the body the last `applyVisibility` showed
    private var lastVisibilityLyrics = false
    private var lastAlpha: [ObjectIdentifier: CGFloat] = [:]
    private var liveCards: Set<ObjectIdentifier>?         // the cards with something on them (see `showCards`)

    private var cardKey = "", trackKey = ""
    private var change: (card: Bool, direction: CGFloat)?       // set by `transition(to:)`, played by the next visibility pass

    /// The activity (or, on the music card, the song) that is shown changed: the next visibility pass moves the new content
    /// in. `direction`: +1 in from the right, -1 from the left (switching along the dial), 0 from below.
    func transition(to key: String, track: String = "", direction: CGFloat = 0) {
        let had = !cardKey.isEmpty
        let newCard = key != cardKey, newTrack = !newCard && track != trackKey
        cardKey = key; trackKey = track
        if had && (newCard || newTrack) { change = (newCard, newCard ? direction : 0) }
    }

    var lyricsVisible = false {
        didSet {
            guard lyricsVisible != oldValue else { return }
            slideSideColumn = true; cards[.media]?.needsLayout = true; needsLayout = true
        }
    }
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
    let aBattery = makeLabel(10.5, .semibold, .white, mono: true, align: .center)       // the percentage, inside the ring
    // volume / brightness HUD: icon on the left, level bar, the value in numbers
    let hIcon = NSImageView()
    let hBar = LevelBar()
    let hValue = makeLabel(13, .semibold, .white, mono: true, align: .right)
    var hIconName = ""
    // alert body: an icon for what it is about, and up to two lines
    let alertIcon = NSImageView()
    let alertL: NSTextField = {
        let l = makeLabel(Content.alertSize, .semibold, .white)
        l.lineBreakMode = .byWordWrapping; l.maximumNumberOfLines = 2; l.cell?.truncatesLastVisibleLine = true
        l.lineBreakStrategy = [.hangulWordPriority, .standard]            // Korean words stay whole
        return l
    }()
    var alertSymbol = ""
    // file body: a large tile, the name and where it lives; open it, show it in Finder, or let it go. A file made from
    // pasted text shows its first line, and "view" (show it large here) takes the place of "show in Finder"
    var fileIsPasted = false { didSet { if fileIsPasted != oldValue { cards[.file]?.needsLayout = true } } }
    let fViewB = makeTextButton("보기", primary: true)
    let fIcon = FilePreviewView()
    let fName: NSTextField = { let l = makeLabel(15, .semibold, .white); l.lineBreakMode = .byTruncatingMiddle; return l }()     // keeps the extension visible
    let fSub: NSTextField = {
        let l = makeLabel(12, .regular, NSColor(white: 1, alpha: Tone.secondary))
        l.lineBreakMode = .byWordWrapping; l.maximumNumberOfLines = 2; l.cell?.truncatesLastVisibleLine = true
        l.lineBreakStrategy = [.hangulWordPriority, .standard]
        return l
    }()
    let fOpenB = makeTextButton("열기", primary: true)
    let fRevealB = makeTextButton("Finder에서 보기")
    let fRemoveB = makeTextButton("빼기")
    let pocketStrip = PocketStrip()                    // the other files of the pocket, when there is more than one
    var pocketMany = false { didSet { if pocketMany != oldValue { cards[.file]?.needsLayout = true } } }
    // info body (see `Body.info`)
    let iIcon = NSImageView()
    let iTitle = makeLabel(15, .semibold, .white)
    let iSub = makeLabel(12, .regular, NSColor(white: 1, alpha: Tone.secondary))
    let iTrail = makeLabel(18, .semibold, .white, mono: true, align: .right)
    let iBar = ThinBar()
    var infoShowsBar = false
    var iIconName = ""
    var infoShape = "" { didSet { if infoShape != oldValue { cards[.info]?.needsLayout = true } } }   // bar / second line or not
    // note body: pasted text (see PasteNote.swift)
    let noteView = NoteView(frame: .zero)
    // drop body: shown while a file is being dragged towards the notch
    static let dropTint = NSColor(red: 0.45, green: 0.72, blue: 1.0, alpha: 1)
    let dropZone = DropZoneView(color: Content.dropTint)
    let dropIcon = NSImageView()
    let dropHint = makeLabel(14, .medium, NSColor(white: 1, alpha: 0.85))
    /// The widest time the music card can show ("-61:07"): the progress bar keeps the same length through a whole track.
    var timeWidth: CGFloat = 36 { didSet { if timeWidth != oldValue { cards[.media]?.needsLayout = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        for b in [pauseB, cancelB] { b.wantsLayer = true; b.layer?.cornerRadius = 22 }
        pauseB.layer?.backgroundColor = accent.withAlphaComponent(0.28).cgColor
        cancelB.layer?.backgroundColor = NSColor(white: 1, alpha: 0.2).cgColor
        hIcon.contentTintColor = .white
        dropIcon.image = NSImage(systemSymbolName: "tray.and.arrow.down.fill", accessibilityDescription: nil)?.withSymbolConfiguration(.init(pointSize: 20, weight: .semibold))
        dropIcon.contentTintColor = Content.dropTint
        dropHint.stringValue = "여기에 놓으세요"
        activityRow.withDetail = true
        activityRow.isHidden = true
        addSubview(activityRow)
        for kind in Card.allCases {
            let card = CardView(frame: .zero)
            card.wantsLayer = true
            cards[kind] = card; addSubview(card)
        }
        let contents: [Card: [NSView]] = [
            .media: [art, titleL, artistL, bodyEq, progress, elapsedL, remainL, prevB, playB, nextB, lyricsPane, lyricsB],
            .timer: [pauseB, cancelB, tLabel, tTime],
            .alert: [alertIcon, alertL],
            .airpods: [bAir, bRing, aTitle, aState, aBattery],
            .hud: [hIcon, hBar, hValue],
            .file: [fIcon, fName, fSub, fViewB, fOpenB, fRevealB, fRemoveB, pocketStrip],
            .info: [iIcon, iTitle, iSub, iTrail, iBar],
            .note: [noteView],
            .drop: [dropZone, dropIcon, dropHint],
        ]
        for (kind, views) in contents { for v in views { cards[kind]!.addSubview(v) } }
        for v in [bTitle, bPct, bGlyph, moreL] { addSubview(v) }
        for v in all { v.alphaValue = 0 }
        moreL.alphaValue = 0
        cards[.media]!.arrange = { [unowned self] in arrangeMedia($0) }
        cards[.timer]!.arrange = { [unowned self] in arrangeTimer($0) }
        cards[.alert]!.arrange = { [unowned self] in arrangeAlert($0) }
        cards[.airpods]!.arrange = { [unowned self] in arrangeAirPods($0) }
        cards[.hud]!.arrange = { [unowned self] in arrangeHUD($0) }
        cards[.file]!.arrange = { [unowned self] in arrangeFile($0) }
        cards[.info]!.arrange = { [unowned self] in arrangeInfo($0) }
        cards[.note]!.arrange = { [unowned self] in arrangeNote($0) }
        cards[.drop]!.arrange = { [unowned self] in arrangeDrop($0) }
    }
    required init?(coder: NSCoder) { fatalError() }

    var all: [NSView] {
        [art, titleL, artistL, bodyEq, progress, elapsedL, remainL,
         prevB, playB, nextB, pauseB, cancelB, tLabel, tTime, alertL, bTitle, bPct, bGlyph, bAir, bRing, aTitle, aState, aBattery, hIcon, hBar]
            + [fIcon, fName, fSub, fViewB, fOpenB, fRevealB, fRemoveB, pocketStrip, lyricsPane, lyricsB, dropZone, dropIcon, dropHint]
            + [iIcon, iTitle, iSub, iTrail, iBar, noteView, alertIcon, hValue]
    }

    /// Cover + title + artist: tapping it opens the app that is playing. (In the media card's coordinates.)
    var sourceRect: NSRect { lyricsVisible ? art.frame : art.frame.union(titleL.frame).union(artistL.frame) }

    // MARK: cards

    func card(for b: Body) -> Card? {
        switch b {
        case .media: return .media
        case .timer: return .timer
        case .alert: return .alert
        case .banner: return bannerIsAir ? .airpods : nil
        case .hud: return .hud
        case .file: return .file
        case .info: return .info
        case .note: return .note
        case .drop: return .drop
        case .none: return nil
        }
    }

    /// The open island rests at `size` showing the current body: give that card its size.
    func prepareCard(size: CGSize) {
        guard let kind = card(for: body), let view = cards[kind] else { return }
        activeCard = kind
        if view.frame.size != size { view.setFrameSize(size); needsLayout = true }
    }

    // MARK: layout

    /// The part of the content the things beside the notch are laid out in.
    var span: (x: CGFloat, w: CGFloat) {
        var w = bounds.width
        if let resting = restingWidth, let target = targetWidth { w = w <= target ? min(w, resting) : w - (target - resting) }
        return ((bounds.width - w) / 2, w)
    }

    override func layout() {
        super.layout()
        for card in cards.values {
            let origin = NSPoint(x: (bounds.width - card.frame.width) / 2, y: 0)
            if card.frame.origin != origin { card.setFrameOrigin(origin) }
        }
        layoutEdges()
    }

    /// Everything that rides on the island's edges: moves with every frame of the island, but never changes size.
    private func layoutEdges() {
        let (x0, w) = span
        // wings: the icon tile gets the same margin on the left, top and bottom
        let tile: CGFloat = 24
        let m = max((bandH - tile) / 2, 0)
        let t = min(1, max(0, (bandH - notchH) / 8))      // 1 in the compact pill (even margins), 0 beside an open card; between while moving
        let leftInset = 14 + (m - 14) * t
        func left(_ v: NSView, _ size: CGSize) {
            v.frame = NSRect(x: x0 + leftInset, y: (bandH - size.height) / 2, width: size.width, height: size.height)
        }
        let tail: CGFloat = moreShown ? App.moreWidth : 0           // the "+N" sits outside the right view
        func right(_ v: NSView, _ size: CGSize) {
            let inset = 14 + ((size.width > tile ? m + 6 : m) - 14) * t
            v.frame = NSRect(x: x0 + w - inset - size.width - tail, y: (bandH - size.height) / 2, width: size.width, height: size.height)
        }
        moreL.frame = NSRect(x: x0 + w - (14 + (m - 14) * t) - App.moreWidth + 2, y: (bandH - 14) / 2, width: App.moreWidth, height: 14)
        if let leftView { left(leftView, leftSize) }
        if let rightView { right(rightView, rightSize) }
        for v in departingLeft where v.superview === self { left(v, v.frame.size) }
        for v in departingRight where v.superview === self { right(v, v.frame.size) }
        let rw = max(0, rowWidth ?? (w - 16))
        activityRow.frame = NSRect(x: (bounds.width - rw) / 2, y: bandH + 1, width: rw, height: 34)
        // the one-line banner (charging, low battery): left / right inset 14 inside the body
        bTitle.frame = NSRect(x: x0 + 14, y: (notchH - 20) / 2, width: 100, height: 20)
        bGlyph.frame = NSRect(x: x0 + w - 14 - 34, y: (notchH - 15) / 2, width: 34, height: 15)
        bPct.frame = NSRect(x: x0 + w - 14 - 34 - 8 - 56, y: (notchH - 20) / 2, width: 56, height: 20)
    }

    private var pad: CGFloat { 16 }
    private var top: CGFloat { notchH + 2 }

    private func arrangeMedia(_ size: CGSize) {
        let w = size.width
        // Lyrics replace the media card's content in place, at the card's own size.
        // The cover and the level bars stay in a column on the left; the lyrics take the rest.
        // (The pane keeps that place while hidden too: lyrics fading out must not spread under the returning cover.)
        let sideW: CGFloat = pad + 48 + 4
        let paneH = max(0, size.height - top - 8)
        lyricsPane.frame = NSRect(x: sideW, y: top, width: max(0, w - sideW), height: paneH)
        let oldArt = art.frame, oldEq = bodyEq.frame
        let sideTop = top + max(0, (paneH - 78) / 2)          // cover (48) + gap (10) + bars (20), centred beside the lyrics
        let cover: CGFloat = 56                               // beside the lyrics it is smaller, so their column stays as wide
        art.frame = lyricsVisible ? NSRect(x: pad, y: sideTop, width: 48, height: 48) : NSRect(x: pad, y: top, width: cover, height: cover)
        let tx = pad + cover + 12, tw = max(0, w - tx - pad - 26)
        titleL.frame = NSRect(x: tx, y: top + 8, width: tw, height: 20)
        artistL.frame = NSRect(x: tx, y: top + 30, width: tw, height: 18)
        bodyEq.frame = lyricsVisible ? NSRect(x: pad + 14, y: sideTop + 58, width: 20, height: 20)
                                     : NSRect(x: w - pad - 20, y: top + 8, width: 20, height: 20)
        // elapsed — line — remaining, on one row
        let t = timeWidth
        elapsedL.frame = NSRect(x: pad, y: top + 61, width: t, height: 14)
        remainL.frame = NSRect(x: w - pad - t, y: top + 61, width: t, height: 14)
        progress.frame = NSRect(x: pad + t + 6, y: top + 58, width: max(0, w - 2 * (pad + t + 6)), height: 20)      // a taller hit area around the thin line
        let cy = top + 77
        // Keep the original three transport controls centred; lyrics is a small trailing accessory.
        playB.frame = NSRect(x: w / 2 - 25, y: cy, width: 50, height: 40)
        prevB.frame = NSRect(x: w / 2 - 25 - 70, y: cy, width: 50, height: 40)
        nextB.frame = NSRect(x: w / 2 - 25 + 70, y: cy, width: 50, height: 40)
        // While the lyrics are shown the toggle moves to the card's top corner, where the other controls are hidden.
        lyricsB.frame = lyricsVisible ? NSRect(x: w - pad - 24, y: top - 2, width: 24, height: 28)
                                      : NSRect(x: w - pad - 24, y: cy + 6, width: 24, height: 28)
        if lyricsVisible { lyricsPane.cornerButton = lyricsB.frame.offsetBy(dx: -lyricsPane.frame.minX, dy: -lyricsPane.frame.minY) }
        if slideSideColumn {
            slideSideColumn = false
            if let card = cards[.media], window != nil, oldArt.width > 0 {
                art.travel(from: card.convert(oldArt, to: nil))       // the cover travels to its new spot
                // the bars' two spots are across the card from each other: they reappear there instead of flying over the text
                if bodyEq.frame != oldEq { bodyEq.fade(to: bodyEq.alphaValue, duration: 0.22, delay: 0.1, timing: Motion.appear, from: 0) }
            }
        }
    }

    private func arrangeTimer(_ size: CGSize) {
        let w = size.width
        pauseB.frame = NSRect(x: pad, y: top + 3, width: 44, height: 44)
        cancelB.frame = NSRect(x: pad + 52, y: top + 3, width: 44, height: 44)
        // the caption and the time are centred on the same line as the buttons
        tLabel.frame = NSRect(x: w - pad - 150, y: top, width: 150, height: 16)
        tTime.frame = NSRect(x: w - pad - 158, y: top + 14, width: 158, height: 38)
    }

    private func arrangeAirPods(_ size: CGSize) {
        let w = size.width, ring: CGFloat = 44, mid = top + 28
        bAir.frame = NSRect(x: pad, y: mid - 16, width: 32, height: 32)
        bRing.frame = NSRect(x: w - pad - ring, y: mid - ring / 2, width: ring, height: ring)
        aBattery.frame = NSRect(x: bRing.frame.minX, y: mid - 7, width: ring, height: 14)
        let right = bRing.isHidden ? w - pad : bRing.frame.minX - 10
        aTitle.frame = NSRect(x: pad + 44, y: mid - 19, width: max(0, right - pad - 44), height: 18)
        aState.frame = NSRect(x: pad + 44, y: mid + 3, width: max(0, right - pad - 44), height: 16)
    }

    private func arrangeHUD(_ size: CGSize) {
        hIcon.frame = NSRect(x: pad, y: top + 6, width: 24, height: 24)          // below the notch, icon on the left
        let vw: CGFloat = 46, bx = pad + 24 + 12                                  // room for "100%"
        hBar.frame = NSRect(x: bx, y: top + 7, width: max(0, size.width - bx - pad - vw - 4), height: 22)
        hValue.frame = NSRect(x: size.width - pad - vw + 2, y: top + 10, width: vw, height: 17)
    }

    // MARK: alert text

    static let alertSize: CGFloat = 14
    /// The alert's text column beside its icon (fits the narrowest card the alert gets).
    static let alertTextWidth: CGFloat = expandedCardWidth - 2 * 18 - 2 * 16 - 28
    /// How wide the text is on one line, the label's own padding included.
    static func alertLineWidth(_ s: String) -> CGFloat {
        ceil((s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: alertSize, weight: .semibold)]).width) + 4
    }
    static func alertNeedsTwoLines(_ s: String) -> Bool { alertLineWidth(s) > alertTextWidth }

    private func arrangeAlert(_ size: CGSize) {
        let cy = (notchH + (size.height - notchH) / 2 - 2).rounded()      // middle of the part below the notch, off the round bottom
        let two = Content.alertNeedsTwoLines(alertL.stringValue)
        let tw = two ? Content.alertTextWidth : Content.alertLineWidth(alertL.stringValue)
        let x = ((size.width - 28 - tw) / 2).rounded()                    // the icon and the words are centred together
        alertIcon.frame = NSRect(x: x, y: cy - 10, width: 20, height: 20)
        alertL.frame = NSRect(x: x + 28, y: cy - (two ? 18 : 9), width: tw, height: two ? 36 : 19)
    }

    private func arrangeFile(_ size: CGSize) {
        let w = size.width, tile: CGFloat = 60
        fIcon.frame = NSRect(x: pad, y: top, width: tile, height: tile)
        let fx = pad + tile + 12, fw = max(0, w - fx - pad)
        let two = fSub.attributedStringValue.size().width + 4 > fw        // a long note ("can't reach the file") takes two lines
        fName.frame = NSRect(x: fx, y: top + (two ? 4 : 11), width: fw, height: 20)
        fSub.frame = NSRect(x: fx, y: top + (two ? 25 : 33), width: fw, height: two ? 32 : 16)
        // along the bottom: the main action (open; view for pasted text), the second (show in Finder; open), let go
        let by = top + tile + 10, gap: CGFloat = 8
        let (first, second) = fileIsPasted ? (fViewB, fOpenB) : (fOpenB, fRevealB)
        first.frame = NSRect(x: pad, y: by, width: 72, height: 30)
        fRemoveB.frame = NSRect(x: w - pad - 60, y: by, width: 60, height: 30)
        let rx = first.frame.maxX + gap
        second.frame = NSRect(x: rx, y: by, width: max(0, fRemoveB.frame.minX - gap - rx), height: 30)
        if !fileIsPasted { fViewB.frame = first.frame }          // (not shown; keeps its place for when it fades in)
        pocketStrip.frame = NSRect(x: pad, y: by + 30 + 8, width: max(0, w - 2 * pad), height: PocketStrip.height)
    }

    private func arrangeInfo(_ size: CGSize) {
        let w = size.width
        // the value sits on the title's line, so the second line can use the whole width
        let trailW: CGFloat = 72, ix = pad + 32 + 12
        // without a bar the block sits in the middle of the card; without a second line the title is centred on the icon
        let y = infoShowsBar ? top : top + max(0, ((size.height - top - 8 - 37) / 2).rounded())
        let single = iSub.stringValue.isEmpty
        iIcon.frame = NSRect(x: pad, y: y + 3, width: 32, height: 32)
        iTitle.frame = NSRect(x: ix, y: y + (single ? 9 : 1), width: max(0, w - ix - pad - trailW - 4), height: 20)
        iSub.frame = NSRect(x: ix, y: y + 22, width: max(0, w - ix - pad), height: 16)
        iTrail.frame = NSRect(x: w - pad - trailW, y: y + (single ? 8 : 0), width: trailW, height: 22)
        iBar.frame = NSRect(x: pad, y: top + 46, width: max(0, w - 2 * pad), height: 6)
    }

    private func arrangeNote(_ size: CGSize) {
        noteView.frame = NSRect(x: NoteView.pad, y: top, width: max(0, size.width - 2 * NoteView.pad), height: max(0, size.height - top - 12))
    }

    private func arrangeDrop(_ size: CGSize) {
        dropZone.frame = NSRect(x: 12, y: top, width: max(0, size.width - 24), height: max(0, size.height - top - 10))
        let mid = dropZone.frame.midY, tw = ceil(dropHint.fittingSize.width)
        let x = ((size.width - 28 - 8 - tw) / 2).rounded()
        dropIcon.frame = NSRect(x: x, y: mid - 14, width: 28, height: 28)
        dropHint.frame = NSRect(x: x + 36, y: mid - 10, width: tw, height: 20)
    }

    // MARK: visibility

    /// Cross-fades every element to what the current shape / body / wings need. What leaves goes first and quickly, what
    /// arrives follows a beat later, so two cards are never read on top of each other.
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
            (alertIcon, expanded && b == .alert), (alertL, expanded && b == .alert),
            (bTitle, expanded && b == .banner && !bannerIsAir), (bPct, expanded && b == .banner && !bannerIsAir),
            (bGlyph, expanded && b == .banner && !bannerIsAir),
            (bAir, expanded && b == .banner && bannerIsAir), (bRing, expanded && b == .banner && bannerIsAir),
            (aTitle, expanded && b == .banner && bannerIsAir),
            (aState, expanded && b == .banner && bannerIsAir),
            (aBattery, expanded && b == .banner && bannerIsAir),
            (hIcon, expanded && b == .hud), (hBar, expanded && b == .hud), (hValue, expanded && b == .hud),
            (fIcon, expanded && b == .file), (fName, expanded && b == .file), (fSub, expanded && b == .file),
            (fViewB, expanded && b == .file && fileIsPasted), (fOpenB, expanded && b == .file),
            (fRevealB, expanded && b == .file && !fileIsPasted), (fRemoveB, expanded && b == .file),
            (pocketStrip, expanded && b == .file && pocketMany),
            (dropZone, expanded && b == .drop), (dropIcon, expanded && b == .drop), (dropHint, expanded && b == .drop),
            (iIcon, expanded && b == .info), (iTitle, expanded && b == .info), (iSub, expanded && b == .info),
            (iTrail, expanded && b == .info), (iBar, expanded && b == .info && infoShowsBar),
            (noteView, expanded && b == .note),
        ]
        // another card, or the lyrics taking over the music card: one thing replaces another
        let swapping = lastVisibilityBody != nil && (lastVisibilityBody != b || lastVisibilityLyrics != lyricsVisible) && want.contains { $0.1 }
        lastVisibilityBody = b; lastVisibilityLyrics = lyricsVisible
        let reduce = Motion.reduce
        var arriving = Set<ObjectIdentifier>(), leaving: [NSView] = []
        for (v, on) in want {
            let dimmed = (v === fViewB || v === fOpenB || v === fRevealB) && (v as? NSControl)?.isEnabled == false
            let a: CGFloat = on ? (dimmed ? Self.dimmedAlpha : 1) : 0
            let key = ObjectIdentifier(v)
            let previous = lastAlpha[key]
            if previous == a { continue }
            lastAlpha[key] = a
            if on {
                if (previous ?? 0) == 0 { arriving.insert(key) }
                v.fade(to: a, duration: reduce ? 0.18 : 0.26, delay: swapping ? 0.07 : 0.03, timing: Motion.appear)
            } else {
                if (previous ?? 0) > 0 { leaving.append(v) }
                v.fade(to: a, duration: reduce ? 0.12 : (swapping ? 0.09 : (ending ? 0.3 : 0.12)), timing: Motion.leave)
            }
        }
        if arriving.contains(ObjectIdentifier(bGlyph)) { bGlyph.replay() }       // the charge pours in
        if arriving.contains(ObjectIdentifier(bRing)) { bRing.replay() }
        showCards(with: want.filter { $0.1 }.map { $0.0 })
        dropZone.setFlowing(expanded && b == .drop)             // marches only while a drop is on offer
        playChange(want: want, arriving: arriving, leaving: leaving, swapping: swapping)
    }

    /// A card with nothing to show is hidden once it has faded out: its controls (still there, only transparent) must not
    /// answer the pointer with a highlight or a tooltip where the island used to be.
    private func showCards(with shown: [NSView]) {
        let live = Set(shown.compactMap { $0.superview as? CardView }.map { ObjectIdentifier($0) })
        for card in cards.values where live.contains(ObjectIdentifier(card)) { card.isHidden = false }
        guard live != liveCards else { return }
        liveCards = live
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            for card in self.cards.values where !(self.liveCards?.contains(ObjectIdentifier(card)) ?? true) { card.isHidden = true }
        }
    }

    /// Moves the new content of a changed card (or song) into place, and the old one out of the way.
    private func playChange(want: [(NSView, Bool)], arriving: Set<ObjectIdentifier>, leaving: [NSView], swapping: Bool) {
        guard let change else { return }
        self.change = nil
        let moving: [NSView] = change.card ? [art, titleL, artistL, fIcon, fName, fSub, tTime, tLabel, iIcon, iTitle, iSub, iTrail, alertIcon, alertL] : [titleL, artistL]
        let on = Set(want.filter { $0.1 }.map { ObjectIdentifier($0.0) })
        let dx = change.direction * 28
        for v in moving where on.contains(ObjectIdentifier(v)) {
            let new = arriving.contains(ObjectIdentifier(v))
            if !new, !Motion.reduce, let layer = v.layer {          // same view, new content: it re-appears
                let appear = CABasicAnimation(keyPath: "opacity")
                appear.fromValue = 0.2; appear.toValue = v.alphaValue; appear.duration = 0.24
                layer.add(appear, forKey: "swap")
            }
            v.slide(dx: dx, dy: dx == 0 ? 5 : 0, delay: new && swapping ? 0.07 : 0)
        }
        if dx != 0 { for v in leaving { v.slide(dx: -dx, leaving: true, duration: 0.16) } }
    }
}

