import AppKit

// MARK: - The files in the pocket, as a row of small tiles under the file card: pick one, or drag one out.

final class PocketStrip: FileDragView {
    static let tile: CGFloat = 26, gap: CGFloat = 6, height: CGFloat = 30
    var onPick: ((URL) -> Void)?
    private(set) var shown: [URL] = []                  // the files with a tile, in order
    private var files: [URL] = []
    private var current: URL?
    private var tiles: [FilePreviewView] = []
    private let ring = CALayer()                        // round the current one
    private let moreL = makeLabel(11, .semibold, NSColor(white: 1, alpha: 0.6), align: .center)
    private var beyond: URL?                            // what a tap on "+N" picks
    private var pressed: URL?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        ring.borderColor = NSColor.white.cgColor; ring.borderWidth = 1.5
        ring.cornerRadius = 9; ring.cornerCurve = .continuous
        layer?.addSublayer(ring)
        addSubview(moreL)
        fileForDrag = { [weak self] e in self.flatMap { $0.file(at: $0.convert(e.locationInWindow, from: nil)) } }
    }
    required init?(coder: NSCoder) { fatalError() }

    func set(_ files: [URL], current: URL?) {
        if files != self.files || current != self.current { self.files = files; self.current = current; needsLayout = true }
        for (tile, u) in zip(tiles, shown) { tile.setFile(u) }       // (a file may have changed or gone)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsLayout = true }
    }

    override func layout() {
        super.layout()
        let step = Self.tile + Self.gap
        let room = max(1, Int((bounds.width + Self.gap) / step))
        // all of them when they fit; otherwise the ones around the current file, and "+N" for the rest
        var window = files[...]
        beyond = nil
        if files.count > room {
            let slots = room - 1
            let index = current.flatMap { files.firstIndex(of: $0) } ?? 0
            let start = min(max(0, index - slots / 2), files.count - slots)
            window = files[start..<(start + slots)]
            beyond = start + slots < files.count ? files[start + slots] : files[0]
        }
        shown = Array(window)
        while tiles.count < shown.count { let t = FilePreviewView(); tiles.append(t); addSubview(t) }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        for (i, t) in tiles.enumerated() {
            t.isHidden = i >= shown.count
            guard i < shown.count else { continue }
            t.frame = NSRect(x: CGFloat(i) * step, y: 2, width: Self.tile, height: Self.tile)
            t.setFile(shown[i])
        }
        let at = current.flatMap { shown.firstIndex(of: $0) }
        ring.isHidden = at == nil
        if let at { ring.frame = CGRect(x: CGFloat(at) * step - 2, y: 0, width: Self.tile + 4, height: Self.tile + 4) }
        CATransaction.commit()
        moreL.isHidden = beyond == nil
        moreL.stringValue = "+\(files.count - shown.count)"
        moreL.frame = NSRect(x: CGFloat(shown.count) * step, y: 8, width: Self.tile + 4, height: 15)
    }

    /// The file whose tile (or "+N") is at a point of this view.
    func file(at p: NSPoint) -> URL? {
        let step = Self.tile + Self.gap
        guard p.x >= 0, p.y >= 0, p.y <= bounds.height else { return nil }
        let i = Int(p.x / step)
        if i < shown.count { return p.x - CGFloat(i) * step <= Self.tile + 2 ? shown[i] : nil }
        return i == shown.count ? beyond : nil
    }

    // a press on the row is the row's own (it must not count as a tap on the card, which would close it)
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let sv = superview else { return nil }
        return bounds.contains(convert(point, from: sv)) ? self : nil
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        downPoint = event.locationInWindow
        pressed = file(at: convert(event.locationInWindow, from: nil))
    }
    override func mouseUp(with event: NSEvent) {
        downPoint = nil
        if let pressed, file(at: convert(event.locationInWindow, from: nil)) == pressed { onPick?(pressed) }
        pressed = nil
    }
}
