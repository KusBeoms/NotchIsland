import AppKit
import QuickLookThumbnailing
import UniformTypeIdentifiers

// MARK: - Files on the island: what each one looks like.

/// What a file is, as far as its look goes. A thumbnail of a document is mostly a white page (at 24pt: a white square), so
/// documents are shown as a coloured tile that names their kind instead; photos and films show their picture.
enum FileKind: Equatable, CaseIterable {
    case image, video, audio, pdf, text, code, word, sheet, slides, archive, disk, font, app, folder, other

    static func of(_ url: URL, isDirectory: Bool) -> FileKind {
        let ext = url.pathExtension.lowercased()
        let type = ext.isEmpty ? nil : UTType(filenameExtension: ext)
        if ext == "app" { return .app }
        if isDirectory && !["pages", "numbers", "key", "rtfd"].contains(ext) && type?.conforms(to: .package) != true { return .folder }
        switch ext {
        case "pdf": return .pdf
        case "doc", "docx", "pages", "hwp", "hwpx", "odt": return .word
        case "xls", "xlsx", "numbers", "csv", "tsv", "ods": return .sheet
        case "ppt", "pptx", "key", "odp": return .slides
        case "dmg", "iso": return .disk
        case "bin", "dat": return .other
        case "zip", "gz", "tgz", "7z", "rar", "tar", "xz", "bz2": return .archive
        case "md", "txt", "rtf", "rtfd", "log": return .text
        case "json", "yml", "yaml", "xml", "toml", "plist", "sh", "swift", "py", "js", "ts", "tsx", "jsx", "c", "h", "cpp",
             "m", "java", "kt", "rs", "go", "rb", "php", "html", "css", "sql": return .code
        default: break
        }
        guard let type else { return .other }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        if type.conforms(to: .audio) { return .audio }
        if type.conforms(to: .pdf) { return .pdf }
        if type.conforms(to: .sourceCode) { return .code }
        if type.conforms(to: .text) { return .text }
        if type.conforms(to: .archive) { return .archive }
        if type.conforms(to: .font) { return .font }
        if type.conforms(to: .application) { return .app }
        return .other
    }

    /// Photos and films are recognised by their picture.
    var showsThumbnail: Bool { self == .image || self == .video }
    /// Apps and folders already have icons that read at a glance.
    var usesSystemIcon: Bool { self == .app || self == .folder }

    var symbol: String {
        switch self {
        case .image: return "photo.fill"
        case .video: return "film.fill"
        case .audio: return "music.note"
        case .pdf: return "doc.richtext.fill"
        case .text: return "text.alignleft"
        case .code: return "chevron.left.forwardslash.chevron.right"
        case .word: return "doc.text.fill"
        case .sheet: return "tablecells.fill"
        case .slides: return "play.rectangle.fill"
        case .archive: return "doc.zipper"
        case .disk: return "externaldrive.fill"
        case .font: return "textformat"
        case .app: return "app.fill"
        case .folder: return "folder.fill"
        case .other: return "doc.fill"
        }
    }

    /// Tile gradient, top then bottom.
    var colors: (NSColor, NSColor) {
        func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> NSColor { NSColor(srgbRed: r, green: g, blue: b, alpha: 1) }
        switch self {
        case .pdf: return (c(1.00, 0.43, 0.39), c(0.85, 0.20, 0.17))
        case .word: return (c(0.34, 0.65, 1.00), c(0.09, 0.41, 0.88))
        case .sheet: return (c(0.33, 0.83, 0.45), c(0.11, 0.58, 0.27))
        case .slides: return (c(1.00, 0.66, 0.28), c(0.92, 0.44, 0.08))
        case .text: return (c(0.58, 0.64, 0.73), c(0.35, 0.40, 0.50))
        case .code: return (c(0.66, 0.55, 1.00), c(0.42, 0.30, 0.83))
        case .archive: return (c(0.87, 0.68, 0.40), c(0.63, 0.45, 0.19))
        case .disk: return (c(0.62, 0.66, 0.72), c(0.38, 0.42, 0.48))
        case .audio: return (c(1.00, 0.45, 0.63), c(0.85, 0.19, 0.42))
        case .video: return (c(0.56, 0.53, 1.00), c(0.33, 0.28, 0.83))
        case .image: return (c(0.27, 0.80, 0.86), c(0.08, 0.54, 0.65))
        case .font: return (c(0.31, 0.76, 0.72), c(0.09, 0.50, 0.49))
        case .app, .folder, .other: return (c(0.62, 0.62, 0.66), c(0.40, 0.40, 0.44))
        }
    }

    /// The short tag under the symbol and beside the notch: the extension, or a word when that would not fit.
    func tag(for url: URL) -> String {
        switch self {
        case .folder: return "폴더"
        case .app: return "앱"
        default: break
        }
        let ext = url.pathExtension.uppercased()
        if !ext.isEmpty && ext.count <= 5 { return ext }
        switch self {
        case .image: return "이미지"
        case .video: return "영상"
        case .audio: return "음악"
        case .text: return "텍스트"
        case .code: return "코드"
        case .word: return "문서"
        case .sheet: return "시트"
        case .slides: return "발표"
        case .archive: return "압축"
        default: return "파일"
        }
    }
}

/// Shares Quick Look results (photos and films) between the compact slots, the open card and the drag image.
/// The key includes file metadata so edits and reconnected volumes invalidate old results.
final class FilePreviews {
    static let shared = FilePreviews()
    private let cache = NSCache<NSString, NSImage>()
    private var pending: [String: [(NSImage?) -> Void]] = [:]
    private var retryAfter: [String: Date] = [:]

    init() { cache.countLimit = 80 }

    func key(for url: URL) -> String { Self.key(url, FileLookup.shared.facts(url)) }
    static func key(_ url: URL, _ facts: FileFacts) -> String {
        "\(url.path)|\(facts.modified.timeIntervalSince1970)|\(facts.size ?? 0)"
    }

    func cached(for url: URL) -> NSImage? { cache.object(forKey: key(for: url) as NSString) }

    func load(_ url: URL, key: String, completion: @escaping (NSImage?) -> Void) {
        if let image = cache.object(forKey: key as NSString) { completion(image); return }
        if let retry = retryAfter[key], retry > Date() { completion(nil); return }
        if pending[key] != nil { pending[key]?.append(completion); return }
        pending[key] = [completion]
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 128, height: 128),
                                                   scale: 2, representationTypes: .thumbnail)
        request.iconMode = false                                 // the picture itself, no page decoration
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] thumbnail, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                let image = thumbnail?.nsImage
                if let image { self.cache.setObject(image, forKey: key as NSString) }
                else {
                    if self.retryAfter.count > 80 { self.retryAfter.removeAll() }
                    self.retryAfter[key] = Date().addingTimeInterval(30)
                }
                let callbacks = self.pending.removeValue(forKey: key) ?? []
                callbacks.forEach { $0(image) }
            }
        }
    }
}

/// A file as a rounded tile that reads at 24pt beside the notch and at 48pt on the card: its picture (photos, films), its
/// own icon (apps, folders), or a colour and symbol for its kind, with the extension where there is room.
final class FilePreviewView: NSView {
    private let picture = NSView()
    private let glyph = NSImageView()
    private let tagLabel = NSTextField(labelWithString: "")
    private let play = NSImageView()
    private var representedKey: String?
    private var representedURL: URL?
    private var checkedAt = Date.distantPast
    private var loaded = false
    private var missing = false
    private(set) var kind: FileKind = .other
    private var laidOutSize: CGFloat = 0

    override var isFlipped: Bool { true }
    override func makeBackingLayer() -> CALayer { CAGradientLayer() }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        picture.wantsLayer = true
        picture.layer?.cornerCurve = .continuous
        picture.layer?.minificationFilter = .trilinear
        glyph.imageScaling = .scaleNone
        glyph.contentTintColor = .white
        tagLabel.alignment = .center
        tagLabel.textColor = NSColor(white: 1, alpha: 0.95)
        tagLabel.lineBreakMode = .byClipping
        play.image = NSImage(systemSymbolName: "play.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 18, weight: .semibold))
        play.contentTintColor = NSColor(white: 1, alpha: 0.92)
        for v in [picture, glyph, tagLabel, play] { addSubview(v) }
        for v in [picture, play] { v.isHidden = true }
    }
    required init?(coder: NSCoder) { fatalError() }

    // A tile is a picture of the file: presses go to what it sits on.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // ... and to VoiceOver it is one picture (labelled with the file's name), not its symbol and tag read apart.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .image }
    override func accessibilityChildren() -> [Any]? { [] }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        super.setFrameSize(newSize)
        if changed { needsLayout = true }
    }

    override func layout() {
        super.layout()
        let side = min(bounds.width, bounds.height)
        guard side > 0 else { return }
        picture.frame = bounds
        play.frame = bounds
        if let badge {                                          // on the top right corner, over the edge
            let w = max(13, ceil(badge.intrinsicContentSize.width) + 3)
            badge.frame = NSRect(x: bounds.width - w + 4, y: -4, width: w, height: 13)
        }
        if side != laidOutSize { laidOutSize = side; style() }
    }

    /// Look again at the next `setFile`, however recently the file was looked at.
    func recheck() { checkedAt = .distantPast }

    /// How many files this tile stands for (a badge when more than one).
    var count = 0 { didSet { if count != oldValue { updateBadge() } } }
    private var badge: NSTextField?
    private func updateBadge() {
        guard count > 1 else { badge?.removeFromSuperview(); badge = nil; return }
        if badge == nil {
            let l = NSTextField(labelWithString: "")
            l.font = .systemFont(ofSize: 9, weight: .bold); l.textColor = .black; l.alignment = .center
            l.wantsLayer = true; l.layer?.backgroundColor = NSColor.white.cgColor; l.layer?.cornerRadius = 6.5
            addSubview(l); badge = l
        }
        badge?.stringValue = "\(min(count, 99))"
        needsLayout = true
    }

    func setFile(_ url: URL) {
        guard representedURL != url || Date().timeIntervalSince(checkedAt) >= 3 else { return }
        checkedAt = Date()
        let facts = FileLookup.shared.facts(url)
        let key = FilePreviews.key(url, facts)
        let gone = !facts.exists
        if representedKey == key && loaded && gone == missing { return }
        if representedKey != key || gone != missing {
            representedKey = key; representedURL = url; loaded = false; missing = gone
            kind = FileKind.of(url, isDirectory: facts.isDirectory)
            // (the system's icon is read from the file itself: not from a drive that may stall)
            setPicture(kind.usesSystemIcon && !gone && !FileLookup.shared.isSlow(url.path) ? NSWorkspace.shared.icon(forFile: url.path) : nil)
            tagLabel.stringValue = kind.tag(for: url)
            toolTip = url.lastPathComponent
            setAccessibilityLabel(url.lastPathComponent + " 미리보기")
            style()
        }
        guard kind.showsThumbnail, !gone else { loaded = true; return }
        FilePreviews.shared.load(url, key: key) { [weak self] image in
            guard let self, self.representedKey == key, let image else { return }
            self.loaded = true
            if !Motion.reduce, self.window != nil {
                let fade = CATransition(); fade.type = .fade; fade.duration = 0.2
                self.layer?.add(fade, forKey: "filePreview")
            }
            self.setPicture(image)
            self.style()
        }
    }

    private func setPicture(_ image: NSImage?) {
        var proposed = NSRect(x: 0, y: 0, width: 128, height: 128)     // sharp on Retina (an icon's default is 32pt)
        picture.layer?.contents = image?.cgImage(forProposedRect: &proposed, context: nil, hints: nil)
        picture.isHidden = image == nil
    }

    /// Colours, symbol and tag for the kind at the tile's current size.
    private func style() {
        let side = min(bounds.width, bounds.height)
        guard let tile = layer as? CAGradientLayer else { return }
        let large = side >= 40
        let hasPicture = !picture.isHidden
        let thumbnail = hasPicture && kind.showsThumbnail, icon = hasPicture && kind.usesSystemIcon
        let radius = side * 0.24
        let (top, bottom) = kind.colors
        CATransaction.begin(); CATransaction.setDisableActions(true)
        tile.cornerRadius = radius; tile.cornerCurve = .continuous
        tile.startPoint = CGPoint(x: 0.5, y: 0); tile.endPoint = CGPoint(x: 0.5, y: 1)
        let dim: CGFloat = missing ? 0.45 : 1           // (the view's own alpha belongs to the island's fades)
        tile.colors = icon ? [NSColor.clear.cgColor, NSColor.clear.cgColor] : [top.withAlphaComponent(dim).cgColor, bottom.withAlphaComponent(dim).cgColor]
        tile.borderWidth = icon || thumbnail ? 0 : 0.5
        tile.borderColor = NSColor(white: 1, alpha: 0.22).cgColor
        glyph.alphaValue = dim; tagLabel.alphaValue = dim
        picture.layer?.contentsGravity = icon ? .resizeAspect : .resizeAspectFill
        picture.layer?.cornerRadius = icon ? 0 : radius
        picture.layer?.masksToBounds = !icon
        picture.layer?.borderWidth = thumbnail ? 0.5 : 0               // a photo with black edges still reads as a tile
        picture.layer?.borderColor = NSColor(white: 1, alpha: 0.22).cgColor
        CATransaction.commit()
        glyph.isHidden = hasPicture
        glyph.image = NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: large ? side * 0.34 : side * 0.5, weight: .semibold))
        tagLabel.isHidden = hasPicture || !large
        tagLabel.font = .systemFont(ofSize: side * 0.19, weight: .heavy)
        glyph.frame = large ? NSRect(x: 0, y: side * 0.1, width: bounds.width, height: side * 0.5) : bounds
        tagLabel.frame = NSRect(x: 1, y: side * 0.62, width: bounds.width - 2, height: side * 0.27)
        play.isHidden = !(thumbnail && kind == .video && large)
    }
}
