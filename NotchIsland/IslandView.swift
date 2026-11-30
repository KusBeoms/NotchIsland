import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// MARK: - Island (black body; presses outside buttons go to the app)

final class IslandView: FileDragView {
    var onPress: (() -> Void)?
    var onRelease: ((Bool) -> Void)?       // true when the finger came up inside the island
    let content = Content(frame: .zero)
    let dial = DialView()                  // drawn outside the black body, round its lower edge
    private let body = NSView()            // the black island itself (masked to the notch shape); `content` lives in it
    private let shapeMask = CAShapeLayer()
    /// Under the island while the dial shows: its strip takes scrolls and drags between the ticks too. The window lets
    /// clicks on fully transparent pixels pass through; this is far too faint to see, but it is not clear.
    private let dialStrip = NSView()
    var earLeft = true { didSet { if earLeft != oldValue { needsLayout = true } } }
    var earRight = true { didSet { if earRight != oldValue { needsLayout = true } } }   // false: the right edge is flush with the notch
    /// Room under the island (the window is taller than the island by this much) for the dial's ticks.
    var bottomInset: CGFloat = 0 { didSet { if bottomInset != oldValue { needsLayout = true } } }
    var bodyRect: NSRect { NSRect(x: 0, y: bottomInset, width: bounds.width, height: max(bounds.height - bottomInset, 0)) }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        body.wantsLayer = true
        body.layer?.backgroundColor = NSColor.black.cgColor
        body.layer?.mask = shapeMask
        content.frame = bounds
        content.autoresizingMask = []                     // laid out by hand: it sits between the ears
        body.addSubview(content)
        dialStrip.wantsLayer = true
        dialStrip.layer?.backgroundColor = NSColor(white: 0, alpha: 0.001).cgColor
        dialStrip.isHidden = true
        addSubview(dialStrip)
        dial.alphaValue = 0
        dial.isHidden = true                              // shown when there is more than one activity to turn through
        addSubview(dial)                                  // behind the island: the ends of the dial tuck in behind the black body
        addSubview(body)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsLayout = true }
    }

    override func layout() {
        super.layout()
        body.frame = bodyRect
        let w = body.bounds.width, h = body.bounds.height
        let tc = earRadius(h)
        let l = earLeft ? tc : 0, r = earRight ? tc : 0
        let inner = NSRect(x: l, y: 0, width: max(0, w - l - r), height: h)
        if content.frame != inner { content.frame = inner; content.needsLayout = true }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        shapeMask.frame = body.bounds
        shapeMask.path = notchPath(w, h, earL: earLeft, earR: earRight)
        CATransaction.commit()
        dial.frame = bounds
        dialStrip.isHidden = bottomInset < 0.5
        dialStrip.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bottomInset + 6)
        var dialBody = bodyRect
        if content.body == .media, content.mediaCardWidth != nil, dialBody.width > expandedCardWidth {
            dialBody.origin.x += (dialBody.width - expandedCardWidth) / 2      // stays put while the island swells
            dialBody.size.width = expandedCardWidth
        }
        dial.geometry = DialView.Geometry(body: dialBody)
    }

    var onOpenSource: (() -> Void)?
    private var sourceTapActive = false
    /// The last press landed on the lyrics themselves (a plain tap there does nothing; holding it toggles them back).
    private(set) var pressOnLyrics = false
    var onDragEnter: (() -> Void)?
    var onDragExit: (() -> Void)?
    var onDrop: (([URL]) -> Void)?
    var onScroll: ((NSEvent) -> Void)?
    override func scrollWheel(with event: NSEvent) { onScroll?(event) }

    // Files dragged onto the island (from Finder...) go into the shelf.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dlog("draggingEntered src=\(String(describing: sender.draggingSource)) frame=\(window?.frame ?? .zero)")
        if sender.draggingSource is FileDragView { return [] }        // our own file dragged back onto the island: ignore
        onDragEnter?(); return .copy
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { sender.draggingSource is FileDragView ? [] : .copy }
    override func draggingExited(_ sender: NSDraggingInfo?) { onDragExit?() }
    override func draggingEnded(_ sender: NSDraggingInfo) { onDragExit?() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dlog("performDragOperation")
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        onDragExit?()
        guard !urls.isEmpty else { return false }
        onDrop?(urls)
        return true
    }

    /// Only controls that are actually visible can take a click. (Hidden-by-alpha controls stacked on top of a
    /// visible one used to swallow its clicks.) Everything else is a press on the island itself.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let sv = superview else { return nil }
        let here = convert(point, from: sv)
        let strip = NSRect(x: 0, y: 0, width: bounds.width, height: bottomInset + 6)      // the dial, just under the island
        guard bodyRect.contains(here) || (bottomInset > 0 && strip.contains(here)) else { return nil }
        guard bodyRect.contains(here) else { return dial.hitTest(here) ?? self }
        if content.lyricsVisible, let media = content.cards[.media] {
            let p = media.convert(here, from: self)
            if content.lyricsB.frame.contains(p) { return content.lyricsB }
            if content.lyricsPane.frame.contains(p) { return content.lyricsPane.hitTest(p) }
        }
        let inContent = content.convert(here, from: self)
        let row = content.activityRow
        if !row.isHidden, row.alphaValue > 0.3, row.frame.contains(inContent) { return row.hitTest(inContent) }
        for card in content.cards.values {
            let p = card.convert(here, from: self)
            for v in card.subviews.reversed() where (v is NSButton || v is LevelBar || v is ProgressBar || v is PocketStrip) && !v.isHidden && v.alphaValue > 0.3 {
                if v.frame.contains(p) { return v }
            }
        }
        return self
    }

    /// A point of a mouse event in the media card's coordinates.
    private func inMediaCard(_ e: NSEvent) -> NSPoint { (content.cards[.media] ?? content).convert(e.locationInWindow, from: nil) }

    private func overSource(_ e: NSEvent) -> Bool {
        guard content.body == .media, content.art.alphaValue > 0.3 else { return false }
        return content.sourceRect.contains(inMediaCard(e))
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        guard bodyRect.contains(convert(event.locationInWindow, from: nil)) else { return }       // the dial is for scrolling only
        downPoint = event.locationInWindow
        sourceTapActive = overSource(event)
        pressOnLyrics = content.lyricsVisible && content.lyricsPane.frame.contains(inMediaCard(event))
        if !sourceTapActive { onPress?() }
    }
    override func mouseUp(with event: NSEvent) {
        if sourceTapActive {
            sourceTapActive = false
            if overSource(event) { onOpenSource?() }
            return
        }
        onRelease?(bodyRect.contains(convert(event.locationInWindow, from: nil)))
    }
}

