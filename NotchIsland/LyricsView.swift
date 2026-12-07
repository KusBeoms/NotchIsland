import AppKit
import CoreText

/// Each composed character is drawn as one rigid glyph group. Colour gradients never split its geometry.
final class LyricRowView: NSView {
    private struct Placement {
        var font: CTFont
        var glyph: CGGlyph
        var position: CGPoint
        var stringIndex: Int
    }
    private struct CharacterInk {
        var rect: CGRect
        var mask: CGImage
        var timing: LyricsWord?
        var forward: Bool
    }
    private var lyric = LyricsLine(start: 0, end: nil, text: "")
    private var timings: [LyricsWord] = []
    private var characters: [CharacterInk] = []
    private(set) var pageOffsets: [(start: Double, offset: CGFloat)] = []
    private var cachedWidth: CGFloat = -1
    private var cachedScale: CGFloat = 0
    private(set) var maximumLines = 2
    private var cachedHeight: CGFloat = -1
    private var measuredWidth: CGFloat = -1
    private var measuredLines = 1
    /// Height of one wrapped line at the lyric font (ascent + descent + leading).
    static let lineHeight: CGFloat = {
        let font = NSFont.systemFont(ofSize: 16, weight: .semibold) as CTFont
        return CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)
    }()
    /// Pixels per point of this view, including the island's scaling (see UIScale.swift).
    private var pixelScale: CGFloat { window == nil ? 2 : convertToBacking(NSSize(width: 1, height: 1)).width }

    private var needsShape: Bool {
        cachedWidth != bounds.width || cachedHeight != bounds.height || cachedScale != pixelScale
    }
    private var time: TimeInterval = 0
    private var emphasis: Double = 1
    private var motionGain = 1.0
    private var pageScroll = LyricsScrollFollower(maximumSpeed: 240)
    private var lastMotionFrame: Double?
    private var completedPausedPage: (start: Double, offset: CGFloat)?
    var displayedPageOffset: Double { pageScroll.position }
    private(set) var pageSettled = true
    private let characterRiseDuration: Double = 0.32
    private static let waveReach = 4          // how many preceding characters still pull a character along
    private static let waveDelay = 0.05       // seconds of lag per character: the lift spreads like a wave
    private static let waveDecay = 0.55
    private var gradient: CGGradient?
    private var gradientEmphasis = -1.0
    private(set) var wordProgress: [Double] = []
    private(set) var characterLifts: [Double] = []
    private(set) var characterScales: [Double] = []
    var lineIndex = 0
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true; layer?.masksToBounds = true }
    required init?(coder: NSCoder) { fatalError() }
    func configure(_ line: LyricsLine, maximumLines: Int) {
        guard lyric != line || self.maximumLines != maximumLines else { return }
        lyric = line; timings = line.characterTimings; self.maximumLines = maximumLines; cachedWidth = -1; measuredWidth = -1
        wordProgress = []; characterLifts = []; characterScales = []; pageOffsets = []; needsDisplay = true
        lastMotionFrame = nil; completedPausedPage = nil; pageSettled = true
    }
    /// The visible band changed: re-wrap on the next frame but keep the highlight and motion state.
    func setMaximumLines(_ lines: Int) {
        guard maximumLines != lines else { return }
        maximumLines = lines; cachedWidth = -1; measuredWidth = -1; needsDisplay = true
    }
    func advance(to time: TimeInterval, emphasis: Double, motionGain: Double = 1, playing: Bool = true,
                 frameTime: Double? = nil, resetMotion: Bool = false) {
        if needsShape { shapeText() }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let previousPage = pageScroll.position
        var targetPage = pageOffset(at: time, reduceMotion: reduceMotion)
        if resetMotion { completedPausedPage = nil }
        // If a page turn has begun, finish that turn after pause without starting later pages.
        if !playing, let next = pageOffsets.dropFirst().first(where: { $0.start > time }),
           time > next.start - min(0.2, max(0.01, next.start - lyric.start)) {
            completedPausedPage = next
        }
        if let completed = completedPausedPage {
            // Resume from the finished page; do not turn backwards before playback catches up.
            if time < completed.start { targetPage = max(targetPage, completed.offset) }
            else { completedPausedPage = nil }
        }
        if let frameTime, let lastMotionFrame, !resetMotion, !reduceMotion {
            pageScroll.advance(toward: Double(targetPage), deltaTime: frameTime - lastMotionFrame)
        } else { pageScroll.reset(to: Double(targetPage)) }
        lastMotionFrame = frameTime
        pageSettled = pageScroll.position == Double(targetPage)
        let progress = lyric.words.map { $0.progress(at: time) }
        let lifts = draggedLifts(for: timings, emphasis: emphasis, at: time, reduceMotion: reduceMotion).map { $0 * motionGain }
        let scales = timings.map { 1 + ($0.scale(at: time, emphasis: emphasis, reduceMotion: reduceMotion, minimumRiseDuration: characterRiseDuration) - 1) * motionGain }
        let changed = progress != wordProgress || lifts != characterLifts || scales != characterScales || self.emphasis != emphasis
            || self.motionGain != motionGain || previousPage != pageScroll.position
        self.time = time; self.emphasis = emphasis; self.motionGain = motionGain
        wordProgress = progress; characterLifts = lifts; characterScales = scales
        if changed { needsDisplay = true }
    }
    /// Every character rises on its own timing; the characters behind it are pulled along with a decaying share,
    /// so the line moves like a cloud instead of as separate hops.
    /// Each following character receives the earlier characters' lift a little later and weaker (a stateless wave),
    /// blended so the total never exceeds the peak and stays continuous in time.
    private func draggedLifts(for words: [LyricsWord?], emphasis: Double, at time: TimeInterval, reduceMotion: Bool) -> [Double] {
        let peak = LyricsWord.liftPeak
        func own(_ index: Int, _ time: TimeInterval) -> Double {
            words[index]?.lift(at: time, emphasis: emphasis, reduceMotion: reduceMotion, minimumRiseDuration: characterRiseDuration) ?? 0
        }
        return words.indices.map { index in
            var pulled = 0.0
            for distance in 1...Self.waveReach where index - distance >= 0 {
                pulled += pow(Self.waveDecay, Double(distance)) * own(index - distance, time - Self.waveDelay * Double(distance))
            }
            let own = own(index, time)
            return own + (1 - min(1, own / peak)) * peak * tanh(pulled / peak)
        }
    }
    override func layout() { super.layout(); if needsShape { needsDisplay = true } }
    /// Every wrapped line of `text` for a row of `width`; shaping and line counting share this so they always agree.
    private static func wrap(_ text: String, width: CGFloat) -> (lines: [CTLine], origins: [CGPoint])? {
        guard width > 6, !text.isEmpty else { return nil }
        let attributed = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: 16, weight: .semibold), .ligature: 0,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true
        ])
        return LyricsWrap.lines(attributed, width: width - 6, lineHeight: lineHeight)
    }
    /// The text of each wrapped line, as `lineCount` counts them.
    static func wrappedLines(of text: String, width: CGFloat) -> [String] {
        (wrap(text, width: width)?.lines ?? []).map {
            let range = CTLineGetStringRange($0)
            return (text as NSString).substring(with: NSRange(location: range.location, length: range.length))
        }
    }
    /// Every wrapped line of `text` for a row of `width`, counted the way the row will shape it.
    static func lineCount(of text: String, width: CGFloat) -> Int { wrap(text, width: width)?.lines.count ?? 1 }
    /// Wrapped lines shown at once for a row of `width`: all of them up to `maximumLines`; beyond that the row pages.
    func visibleLineCount(forWidth width: CGFloat) -> Int {
        if measuredWidth != width {
            measuredWidth = width
            measuredLines = Self.lineCount(of: lyric.text, width: width)
        }
        return max(1, min(maximumLines, measuredLines))
    }
    private func shapeText() {
        cachedWidth = bounds.width; cachedHeight = bounds.height; cachedScale = pixelScale
        characters = []; pageOffsets = []; completedPausedPage = nil; lastMotionFrame = nil
        guard let (lines, origins) = Self.wrap(lyric.text, width: bounds.width) else { return }
        let count = min(maximumLines, lines.count)
        var ascent: CGFloat = 0, descent: CGFloat = 0
        _ = CTLineGetTypographicBounds(lines[0], &ascent, nil, nil)
        _ = CTLineGetTypographicBounds(lines[count - 1], nil, &descent, nil)
        let shift = (bounds.height - (origins[0].y + ascent - origins[count - 1].y + descent)) / 2 - (origins[count - 1].y - descent)
        let string = lyric.text as NSString
        for page in stride(from: 0, to: lines.count, by: max(1, maximumLines)) {
            let range = CTLineGetStringRange(lines[page])
            let timing = timings.first { NSLocationInRange($0.range.location, NSRange(location: range.location, length: range.length)) }
            let fraction = Double(range.location) / Double(max(1, (lyric.text as NSString).length))
            let start = timing?.start ?? (lyric.start + fraction * max(0.01, (lyric.end ?? lyric.start + 5) - lyric.start))
            pageOffsets.append((start, origins[0].y - origins[page].y))
        }
        for lineIndex in lines.indices {
            // The second voice of a duet reads from the right edge (a space left at the end of a wrapped line does not count).
            let x = lyric.trailing ? CGFloat(CTLineGetPenOffsetForFlush(lines[lineIndex], 1, Double(bounds.width - 6))) : origins[lineIndex].x
            let origin = CGPoint(x: x + 3, y: origins[lineIndex].y + shift)
            let lineRange = CTLineGetStringRange(lines[lineIndex])
            var placements: [Placement] = []
            for run in CTLineGetGlyphRuns(lines[lineIndex]) as! [CTRun] {
                let attributes = CTRunGetAttributes(run) as NSDictionary
                guard let font = attributes[kCTFontAttributeName] else { continue }
                let ctFont = font as! CTFont
                let count = CTRunGetGlyphCount(run)
                guard count > 0 else { continue }
                var glyphs = [CGGlyph](repeating: 0, count: count)
                var positions = [CGPoint](repeating: .zero, count: count)
                var indices = [CFIndex](repeating: 0, count: count)
                CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
                CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
                CTRunGetStringIndices(run, CFRange(location: 0, length: 0), &indices)
                for i in 0..<count where indices[i] >= 0 && indices[i] < string.length {
                    placements.append(Placement(font: ctFont, glyph: glyphs[i],
                                                position: CGPoint(x: positions[i].x + origin.x, y: positions[i].y + origin.y), stringIndex: indices[i]))
                }
            }
            let starts = Set(placements.map(\.stringIndex)).sorted()
            var groups: [NSRange] = []
            for (offset, start) in starts.enumerated() {
                let composed = string.rangeOfComposedCharacterSequence(at: start)
                let next = offset + 1 < starts.count ? starts[offset + 1] : lineRange.location + lineRange.length
                let end = min(string.length, max(NSMaxRange(composed), next))
                let range = NSRange(location: composed.location, length: end - composed.location)
                // Combining marks, emoji sequences and mandatory ligature clusters remain one rigid unit.
                if let previous = groups.last, NSMaxRange(previous) > range.location {
                    groups[groups.count - 1] = NSUnionRange(previous, range)
                } else { groups.append(range) }
            }
            for range in groups {
                let glyphs = placements.filter { NSLocationInRange($0.stringIndex, range) }
                var ink = CGRect.null
                for placement in glyphs {
                    var glyph = placement.glyph
                    let rect = CTFontGetBoundingRectsForGlyphs(placement.font, .default, &glyph, nil, 1)
                        .offsetBy(dx: placement.position.x, dy: placement.position.y)
                    if !rect.isEmpty { ink = ink.union(rect) }
                }
                guard !ink.isNull, ink.width > 0, ink.height > 0 else { continue }
                let pad = 1 / cachedScale
                let minX = floor((ink.minX - pad) * cachedScale) / cachedScale
                let minY = floor((ink.minY - pad) * cachedScale) / cachedScale
                let maxX = ceil((ink.maxX + pad) * cachedScale) / cachedScale
                let maxY = ceil((ink.maxY + pad) * cachedScale) / cachedScale
                let rect = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
                guard let bitmap = CGContext(data: nil, width: max(1, Int(ceil(rect.width * cachedScale))),
                                             height: max(1, Int(ceil(rect.height * cachedScale))), bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { continue }
                bitmap.scaleBy(x: cachedScale, y: cachedScale)
                bitmap.translateBy(x: -rect.minX, y: -rect.minY)
                bitmap.setFillColor(NSColor.white.cgColor)
                for placement in glyphs {
                    var glyph = placement.glyph, position = placement.position
                    CTFontDrawGlyphs(placement.font, &glyph, &position, 1, bitmap)
                }
                guard let mask = bitmap.makeImage() else { continue }
                let matched = timings.filter { NSIntersectionRange($0.range, range).length > 0 }
                let timing = matched.first.map { first in
                    LyricsWord(start: matched.map(\.start).min() ?? first.start,
                               end: matched.map(\.end).max() ?? first.end, range: range,
                               spanHint: matched.compactMap(\.spanHint).max())
                }
                let left = CTLineGetOffsetForStringIndex(lines[lineIndex], range.location, nil)
                let right = CTLineGetOffsetForStringIndex(lines[lineIndex], NSMaxRange(range), nil)
                characters.append(CharacterInk(rect: rect, mask: mask, timing: timing, forward: right >= left))
            }
        }
    }
    /// Only a lyric taller than `maximumLines` (the visible band) pages; shorter ones show every line at once.
    func pageOffset(at time: Double, reduceMotion: Bool) -> CGFloat {
        var previous: CGFloat = 0
        for page in pageOffsets.dropFirst() {
            if time >= page.start { previous = page.offset; continue }
            let transition = min(0.2, max(0.01, page.start - lyric.start))
            let progress = LyricsWord.smoothstep((time - page.start + transition) / transition)
            return reduceMotion ? previous : previous + (page.offset - previous) * CGFloat(progress)
        }
        return previous
    }
    private func characterScale(_ timing: LyricsWord?, reduceMotion: Bool) -> CGFloat {
        let scale = timing?.scale(at: time, emphasis: emphasis, reduceMotion: reduceMotion, minimumRiseDuration: characterRiseDuration) ?? 1
        return CGFloat(1 + (scale - 1) * motionGain)
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if needsShape { shapeText() }
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let baseAlpha = lyric.words.isEmpty ? 0.65 + 0.35 * emphasis : 0.7 - 0.35 * emphasis
        if gradient == nil || gradientEmphasis != emphasis {
            let colors = [NSColor(white: 1, alpha: 0.65 + 0.35 * emphasis).cgColor, NSColor(white: 1, alpha: baseAlpha).cgColor] as CFArray
            gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])
            gradientEmphasis = emphasis
        }
        let fillColor = NSColor(white: 1, alpha: baseAlpha).cgColor
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let pageMargin: CGFloat = pageOffsets.count > 1 ? 4 : 0
        context.clip(to: CGRect(x: 0, y: pageMargin, width: bounds.width, height: max(0, bounds.height - 2 * pageMargin)))
        context.translateBy(x: 0, y: lastMotionFrame == nil ? pageOffset(at: time, reduceMotion: reduceMotion) : CGFloat(pageScroll.position))
        let lifts = draggedLifts(for: characters.map(\.timing), emphasis: emphasis, at: time, reduceMotion: reduceMotion)
        for (index, character) in characters.enumerated() {
            let progress = character.timing?.progress(at: time) ?? 0
            let lift = lifts[index] * motionGain
            context.saveGState()
            context.interpolationQuality = .high
            // One translation applies to the entire character, including both dim and bright portions.
            context.translateBy(x: 0, y: lift)
            let swell = characterScale(character.timing, reduceMotion: reduceMotion)
            if swell != 1 {
                context.translateBy(x: character.rect.midX, y: character.rect.minY)   // grow from the bottom centre: no vertical wobble
                context.scaleBy(x: swell, y: swell)
                context.translateBy(x: -character.rect.midX, y: -character.rect.minY)
            }
            context.clip(to: character.rect, mask: character.mask)
            if progress > 0 {
                let feather = min(8, max(3, character.rect.width * 0.3))
                let direction: CGFloat = character.forward ? 1 : -1
                let leading = character.forward ? character.rect.minX : character.rect.maxX
                let front = leading + direction * (CGFloat(progress) * (character.rect.width + 2 * feather) - feather)
                if let gradient {
                    context.drawLinearGradient(gradient,
                        start: CGPoint(x: front - direction * feather, y: character.rect.midY),
                        end: CGPoint(x: front + direction * feather, y: character.rect.midY),
                        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                } else {
                    context.setFillColor(fillColor); context.fill(character.rect)
                }
            } else {
                context.setFillColor(fillColor); context.fill(character.rect)
            }
            context.restoreGState()
        }
    }
}

final class LyricsWaitView: NSView {
    private var brightness = [Double](repeating: 0.18, count: 3)
    func advance(to time: Double, start: Double, end: Double) {
        let next = LyricsTimeline.dotBrightness(at: time, start: start, end: end)
        if next != brightness { brightness = next; needsDisplay = true }
    }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        for index in 0..<3 {
            NSColor(white: 1, alpha: brightness[index]).setFill()
            NSBezierPath(ovalIn: NSRect(x: CGFloat(index) * 14, y: bounds.midY - 4, width: 8, height: 8)).fill()
        }
    }
}

final class LyricsCreditsView: Flip {
    let label = makeLabel(14, .regular, NSColor(white: 1, alpha: Tone.secondary))
    init(names: [String]) {
        super.init(frame: .zero)
        let text = names.isEmpty ? "작사 정보 없음" : "작사: " + names.joined(separator: ", ")
        let value = NSMutableAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 14),
                                                                        .foregroundColor: NSColor(white: 1, alpha: Tone.secondary)])
        if !names.isEmpty { value.addAttribute(.font, value: NSFont.systemFont(ofSize: 14, weight: .semibold), range: NSRange(location: 0, length: 3)) }
        label.attributedStringValue = value
        label.maximumNumberOfLines = 2; label.lineBreakMode = .byWordWrapping; label.cell?.wraps = true
        label.toolTip = text
        addSubview(label); wantsLayer = true
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        let measured = label.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: bounds.width, height: 1000)).height ?? 20
        let height = min(bounds.height, max(20, measured))
        label.frame = NSRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
    }
}

extension LyricsRowLayout {
    /// Row centres with a gap of their own after every row (`gaps[i]` lies between rows i and i + 1).
    static func centers(lines: [Int], lineHeight: Double, gaps: [Double]) -> [Double] {
        var result: [Double] = []
        for (index, count) in lines.enumerated() {
            guard index > 0 else { result.append(0); continue }
            let pitch = (blockHeight(lines: lines[index - 1], lineHeight: lineHeight) + blockHeight(lines: count, lineHeight: lineHeight)) / 2
            result.append(result[index - 1] + pitch + gaps[index - 1])
        }
        return result
    }
    /// The inverse of `center(at:)` between the first and last rows: the fractional row position of a point.
    static func position(of center: Double, centers: [Double]) -> Double {
        guard let next = centers.firstIndex(where: { $0 >= center }) else { return Double(max(0, centers.count - 1)) }
        guard next > 0 else { return 0 }
        return Double(next - 1) + (center - centers[next - 1]) / (centers[next] - centers[next - 1])
    }
}

/// Black over the pane's top right corner, soft on its left and lower sides: on the black island, lines passing there fade
/// out before they run into the button that sits over that corner.
final class LyricsCornerShadeView: Flip {
    static let side: CGFloat = 12, below: CGFloat = 6        // how far the black softens to the left and downwards
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let f = Self.side, b = Self.below, solid = NSRect(x: f, y: 0, width: bounds.width - f, height: bounds.height - b)
        guard solid.width > 0, solid.height > 0, let context = NSGraphicsContext.current?.cgContext,
              let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                        colors: [NSColor.black.cgColor, NSColor.black.withAlphaComponent(0).cgColor] as CFArray,
                                        locations: [0, 1]) else { return }
        context.setFillColor(NSColor.black.cgColor)
        context.fill(solid)
        func soften(_ area: NSRect, _ draw: () -> Void) { context.saveGState(); context.clip(to: area); draw(); context.restoreGState() }
        soften(NSRect(x: 0, y: 0, width: f, height: solid.height)) {                        // to the left
            context.drawLinearGradient(gradient, start: CGPoint(x: f, y: 0), end: .zero, options: [])
        }
        soften(NSRect(x: f, y: solid.maxY, width: solid.width, height: b)) {               // below
            context.drawLinearGradient(gradient, start: CGPoint(x: f, y: solid.maxY), end: CGPoint(x: f, y: bounds.height), options: [])
        }
        soften(NSRect(x: 0, y: solid.maxY, width: f, height: b)) {                          // and round the corner between
            context.translateBy(x: f, y: solid.maxY)
            context.scaleBy(x: f / b, y: 1)
            context.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: b, options: [])
        }
    }
}

/// Text stays at a fixed width; only the viewport moves. No NSView frame animations can be cancelled by layout.
/// The list follows the song and keeps lines that are sung together in view together. It can also be scrolled by hand:
/// it then stays where it was put until it is left alone for a moment, and glides back. Lyrics that are not fully timed
/// are a still list, read by scrolling.
final class LyricsPanelView: Flip {
    /// What the pane says when there are no lyrics to show: why, and what (if anything) can be done about it.
    struct Notice: Equatable {
        var symbol: String?          // nil: something is under way, a spinner takes its place
        var title: String
        var detail: String
        var canRequest = false       // "가사 불러오기": have Music fetch them
    }
    static func notice(for state: LyricsState) -> Notice? {
        switch state {
        case .idle, .loading: return Notice(symbol: nil, title: "가사 준비 중…", detail: "잠시만 기다려 주세요")
        case .notFetched: return Notice(symbol: "quote.bubble", title: "음악 앱에서 가사를 열어 주세요",
                                        detail: "아직 받은 가사가 없습니다", canRequest: true)
        case .noLyrics: return Notice(symbol: "music.note", title: "가사가 없는 곡입니다", detail: "등록된 가사가 없습니다")
        case .cacheGone: return Notice(symbol: "arrow.triangle.2.circlepath", title: "음악 앱을 다시 실행해 주세요",
                                       detail: "가사 저장 파일이 삭제되었습니다")
        case .failed: return Notice(symbol: "exclamationmark.triangle", title: "가사를 읽을 수 없습니다", detail: "잠시 후 다시 확인합니다")
        case .document: return nil
        }
    }
    /// A list scrolled by hand glides back to the song this long after its last scroll event.
    static let resumeDelay = 3.0
    static let glideDuration = 0.45
    /// A press let go sooner than this is a tap; held longer, it puts the lyrics away.
    static let holdDelay: TimeInterval = 0.45
    static let tightGap: CGFloat = 6             // between lines sung together
    /// While lyrics are shown they dissolve over this much at the top and at the bottom.
    static let fadeHeight: CGFloat = 20
    /// An untimed list starts this far down: clear of the fade and of the button over the corner.
    static let readingTop: CGFloat = 30
    private static let readingGap: CGFloat = 8   // between the lines of an untimed list
    /// Where the lyrics toggle sits over the pane (in its coordinates): lines passing there are shaded off.
    var cornerButton: NSRect? { didSet { if oldValue != cornerButton { needsLayout = true } } }
    private let cornerShade = LyricsCornerShadeView()
    private let title = makeLabel(14, .medium, .white)
    private let detail = makeLabel(12, .medium, NSColor(white: 1, alpha: Tone.secondary))
    private let noticeIcon = NSImageView()
    private let spinner = NSProgressIndicator()
    let requestButton = makeTextButton("가사 불러오기")
    var onRequest: (() -> Void)?
    private(set) var notice: Notice?
    let reloadButton = NSButton(title: "", target: nil, action: nil)
    var onReload: (() -> Void)?
    /// A timed line was tapped: play from where it begins.
    var onSeek: ((TimeInterval) -> Void)?
    /// The right-click menu (the lyrics' timing): built by the app, which knows the song.
    var contextMenu: (() -> NSMenu?)?
    private let divider = CALayer()
    private let edgeFade = CAGradientLayer()
    private var state: LyricsState?
    private var document: LyricsDocument?
    private var timeline: LyricsTimeline?          // nil with a document: an untimed list
    private var readingLines: [LyricsLine] = []    // ... and its lines
    /// Heights and places of all rows of the list, measured for one pane size. `centers` are distances down from the
    /// first row's centre; the same coordinate says which point of the list is in the middle (the "focus").
    private struct Geometry {
        var size: NSSize
        var heights: [Double]
        var centers: [Double]
    }
    private var geometry: Geometry?
    private var duration: Double?
    private var rows: [Int: NSView] = [:]
    private var lastTime: TimeInterval?
    private var lastFrameTime: TimeInterval?
    private var stateVersion: Int?
    /// True once nothing is left to move: a paused song needs no more frames.
    private(set) var settled = false
    private var accessibilityIndex: Int?
    private var scroll = LyricsScrollFollower()
    private var motion = LyricsMotionEnvelope()
    private var lastPlaying: Bool?
    var position: Double { scroll.position }
    private(set) var rowSpacing: CGFloat = 40
    // scrolling by hand
    private var browse: (focus: Double, touched: Double)?    // where the list was put, and when it was last moved
    private var glide: (from: Double, startedAt: Double)?    // on the way back, and how far from the song it set off
    private var detour = 0.0                                 // how far from the song's place the list still is
    private var brightening = 0.0                            // 0...1: unlit lines are easier to read while browsing
    var browsing: Bool { browse != nil }
    private var swiping = false, coasting = false            // this trackpad swipe (and its momentum) is the list's
    private var liftedAt = -Double.infinity
    private var press: (point: NSPoint, time: TimeInterval, start: TimeInterval?)?     // may turn out to be a tap

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true; layer?.masksToBounds = true
        divider.backgroundColor = NSColor(white: 1, alpha: 0.12).cgColor
        layer?.addSublayer(divider)
        edgeFade.colors = [NSColor.clear.cgColor, NSColor.black.cgColor, NSColor.black.cgColor, NSColor.clear.cgColor]
        for label in [title, detail] {
            label.maximumNumberOfLines = 2; label.lineBreakMode = .byWordWrapping; label.cell?.wraps = true
            addSubview(label)
        }
        reloadButton.isBordered = false; reloadButton.font = .systemFont(ofSize: 11, weight: .medium)
        reloadButton.contentTintColor = NSColor(white: 1, alpha: 0.65)
        reloadButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "가사 다시 불러오기")
        reloadButton.toolTip = "가사 다시 불러오기"
        reloadButton.setAccessibilityLabel("가사 다시 불러오기")
        reloadButton.target = self; reloadButton.action = #selector(reloadLyrics)
        cornerShade.isHidden = true
        addSubview(cornerShade)                 // rows go in below it
        addSubview(reloadButton)
        noticeIcon.contentTintColor = NSColor(white: 1, alpha: Tone.secondary); noticeIcon.isHidden = true
        spinner.style = .spinning; spinner.controlSize = .small; spinner.isDisplayedWhenStopped = false
        spinner.appearance = NSAppearance(named: .darkAqua)
        requestButton.layer?.cornerRadius = 13
        requestButton.toolTip = "음악 앱의 가사 화면을 열어 가사를 받아 옵니다"
        requestButton.target = self; requestButton.action = #selector(requestLyrics); requestButton.isHidden = true
        for view in [noticeIcon, spinner, requestButton] { addSubview(view) }
        setAccessibilityElement(true); setAccessibilityRole(.group)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        edgeFade.frame = bounds
        let edge = Double(min(0.5, Self.fadeHeight / max(1, bounds.height)))
        edgeFade.locations = [0, NSNumber(value: edge), NSNumber(value: 1 - edge), 1]
        divider.frame = CGRect(x: 0, y: 4, width: 1, height: max(0, bounds.height - 8))
        CATransaction.commit()
        let spacing = min(40, max(28, (bounds.height - 32) / 2))
        let stale = geometry.map { $0.size != bounds.size || spacing != rowSpacing } ?? false    // measured for another size
        rowSpacing = spacing
        // The notice: icon (or spinner) beside the words, the button under them, centred below the strip kept for the
        // reload button at the top.
        let textX: CGFloat = 40, textWidth = max(0, bounds.width - textX - 6)
        let block: CGFloat = 20 + 2 + 16 + (requestButton.isHidden ? 0 : 8 + 26)
        let y = 22 + max(0, ((bounds.height - 22 - block) / 2).rounded())
        noticeIcon.frame = NSRect(x: 16, y: y + 1, width: 18, height: 18)
        spinner.frame = NSRect(x: 17, y: y + 2, width: 16, height: 16)
        title.frame = NSRect(x: textX, y: y, width: textWidth, height: 20)
        detail.frame = NSRect(x: textX, y: y + 22, width: textWidth, height: 16)
        requestButton.frame = NSRect(x: textX, y: y + 46, width: 108, height: 26)
        reloadButton.frame = NSRect(x: 18, y: 0, width: 22, height: 22)
        placeCornerShade()
        if stale {                                            // the list is where it belongs at once
            geometry = nil
            if timeline != nil, let lastTime { scroll.reset(to: target(at: lastTime)) }
        }
        render()
    }
    private func placeCornerShade() {
        cornerShade.isHidden = document == nil || cornerButton == nil
        guard let cornerButton else { return }
        // solid from the button's left side down to just under its glyph (in the middle of the button), gone at its bottom
        let left = cornerButton.minX - LyricsCornerShadeView.side
        cornerShade.frame = NSRect(x: left, y: 0, width: max(0, bounds.width - left), height: max(0, cornerButton.maxY))
        cornerShade.needsDisplay = true
    }
    @objc private func reloadLyrics() { onReload?() }
    @objc private func requestLyrics() { onRequest?() }
    private func apply(_ notice: Notice?, spinning: Bool) {
        self.notice = notice
        title.stringValue = notice?.title ?? ""; detail.stringValue = notice?.detail ?? ""
        noticeIcon.image = notice?.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 14, weight: .semibold)) }
        noticeIcon.isHidden = noticeIcon.image == nil
        if spinning { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        requestButton.isHidden = !(notice?.canRequest ?? false)
    }
    /// `version` (LyricsController.version) replaces the deep comparison of a whole document. `advance: false` leaves the
    /// per-frame motion to the display loop and only applies a changed state.
    func update(_ state: LyricsState, version: Int? = nil, time: TimeInterval, duration: Double? = nil, playing: Bool = true,
                frameTime: Double = hardwareSeconds(), advance: Bool = true) {
        let newState = version.map { $0 != stateVersion } ?? (self.state != state)
        let changed = newState || self.duration != duration
        if changed {
            self.state = state; self.duration = duration; stateVersion = version
            settled = false; lastPlaying = nil; motion = LyricsMotionEnvelope()
            rows.values.forEach { $0.removeFromSuperview() }; rows.removeAll()
            document = nil; timeline = nil; readingLines = []; geometry = nil
            lastTime = nil; lastFrameTime = nil; accessibilityIndex = nil
            if newState { browse = nil; glide = nil; detour = 0; brightening = 0 }   // another song is not where this one was scrolled
            title.isHidden = false; detail.isHidden = false
            apply(Self.notice(for: state), spinning: state == .loading)
            if case .document(let document) = state {
                self.document = document
                if document.followsPlayback { timeline = LyricsTimeline(document: document, duration: duration) }
                else { readingLines = document.readingLines }
                title.isHidden = true; detail.isHidden = true
            }
            // Loaded lyrics take the whole pane, fading at both ends; the reload button and the notices are for the rest.
            reloadButton.isHidden = document != nil
            layer?.mask = document == nil ? nil : edgeFade
            placeCornerShade()
            needsLayout = true
            if let document { if timeline == nil { setAccessibilityLabel(document.plainText) } }
            else { setAccessibilityLabel(title.stringValue + ". " + detail.stringValue) }
        }
        if changed || advance { self.advance(to: time, frameTime: frameTime, playing: playing) }
    }
    /// The display loop only needs to call `advance` while the song moves or the list is still under way.
    func needsAdvance(at time: TimeInterval, playing: Bool = true) -> Bool { timeline != nil && (!settled || lastTime != time || lastPlaying != playing) }
    func advance(to time: TimeInterval, frameTime: Double = hardwareSeconds(), playing: Bool = true) {
        guard let document, rowCount > 0 else { return }
        guard let timeline else {                    // an untimed list does not move with the song
            lastTime = time; lastFrameTime = frameTime; lastPlaying = false; settled = true
            render()
            return
        }
        let playbackDelta = time - (lastTime ?? time)
        let frameDelta = lastFrameTime.map { frameTime - $0 } ?? 0
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let resetMotion = lastFrameTime == nil || playbackDelta < -0.1 || playbackDelta > 1
        let target = target(at: time)
        if resetMotion || reduceMotion { scroll.reset(to: target) }
        else { scroll.advance(toward: target, deltaTime: frameDelta) }
        motion.advance(playing: playing, frameTime: frameTime, reset: resetMotion, reduceMotion: reduceMotion)
        advanceBrowsing(frameTime: frameTime, deltaTime: frameDelta, reduceMotion: reduceMotion)
        lastTime = time; lastFrameTime = frameTime; lastPlaying = playing
        render(resetMotion: resetMotion)
        settled = position == target && motion.settled && browse == nil && glide == nil && brightening == 0
            && rows.values.compactMap { $0 as? LyricRowView }.allSatisfy(\.pageSettled)
        let activeSlot = timeline.index(at: time)
        if accessibilityIndex != activeSlot {
            accessibilityIndex = activeSlot
            switch timeline.slots[activeSlot].kind {
            case .line(let index): setAccessibilityLabel(document.lines[index].text)
            case .waiting: setAccessibilityLabel("다음 가사를 기다리는 중")
            case .credits: setAccessibilityLabel(document.songwriters.isEmpty ? "작사 정보 없음" : "작사: " + document.songwriters.joined(separator: ", "))
            }
        }
    }
    /// A list scrolled by hand stays put until it has been left alone for a while, then glides back to the song.
    private func advanceBrowsing(frameTime: Double, deltaTime: Double, reduceMotion: Bool) {
        if let browse, frameTime - browse.touched >= Self.resumeDelay {
            glide = (browse.focus - songFocus(measure()), frameTime)
            self.browse = nil
        }
        if let glide {
            let t = reduceMotion ? 1 : (frameTime - glide.startedAt) / Self.glideDuration
            detour = glide.from * (1 - LyricsWord.smoothstep(t))
            if t >= 1 { self.glide = nil; detour = 0 }
        }
        let goal: Double = browse == nil ? 0 : 1
        let step = reduceMotion ? 1 : min(1.0 / 15, max(0, deltaTime)) / 0.2
        brightening = brightening < goal ? min(goal, brightening + step) : max(goal, brightening - step)
    }
    /// Moves the list by hand, `delta` points further down the song (negative: back up). It stops at both ends.
    func scroll(by delta: Double, at time: Double = hardwareSeconds()) {
        guard document != nil, rowCount > 0, delta != 0 || browse != nil else { return }
        let geometry = measure(), range = focusRange(geometry)
        let from = browse?.focus ?? shownFocus(geometry)
        browse = (min(range.upperBound, max(range.lowerBound, from + delta)), time)
        glide = nil; detour = 0
        settled = timeline == nil
        render()
    }
    /// The song has been moved to `time` by a tap on a line: the highlight goes there at once, and the list glides there
    /// from wherever it is, also from where it had been scrolled to.
    func seeked(to time: TimeInterval, playing: Bool, frameTime: Double = hardwareSeconds()) {
        guard timeline != nil, rowCount > 0 else { return }
        let geometry = measure(), shown = shownFocus(geometry)
        scroll.reset(to: target(at: time))
        browse = nil
        glide = (shown - songFocus(geometry), frameTime)
        lastFrameTime = nil                      // a jump: highlight, lift and long-line pages start afresh there
        advance(to: time, frameTime: frameTime, playing: playing)
    }
    /// The lyrics are opened again: they start from the song (an untimed list from its top), not where they were scrolled.
    func resetBrowsing() {
        browse = nil; glide = nil; detour = 0; brightening = 0
        swiping = false; coasting = false
        settled = false
        render()
    }
    /// Wrapped lines of one lyric that fit the pane. Longer lyrics fall back to paging by this many lines.
    var lineCapacity: Int {
        LyricsRowLayout.capacity(viewportHeight: Double(bounds.height), lineHeight: Double(LyricRowView.lineHeight), margin: 4)
    }
    private var maximumLines: Int { timeline == nil ? 1_000 : lineCapacity }      // a list to be read never pages
    private var rowCount: Int { timeline?.slots.count ?? readingLines.count }
    private func line(at index: Int) -> LyricsLine? {
        guard let timeline else { return readingLines.indices.contains(index) ? readingLines[index] : nil }
        guard case .line(let line) = timeline.slots[index].kind else { return nil }
        return document?.lines[line]
    }
    private var columnWidth: CGFloat { max(0, bounds.width - 36) }
    private func measure() -> Geometry {
        if let geometry, geometry.size == bounds.size { return geometry }
        let lineHeight = Double(LyricRowView.lineHeight), capacity = maximumLines
        let counts = (0..<rowCount).map { index -> Int in
            guard let line = line(at: index) else { return 1 }
            return min(capacity, LyricRowView.lineCount(of: line.text, width: columnWidth))
        }
        let gaps = counts.indices.dropFirst().map { index -> Double in
            guard let timeline else { return Double(Self.readingGap) }
            return timeline.joinsPrevious(index) ? Double(Self.tightGap) : Double(rowSpacing) - lineHeight
        }
        let result = Geometry(size: bounds.size, heights: counts.map { LyricsRowLayout.blockHeight(lines: $0, lineHeight: lineHeight) },
                              centers: LyricsRowLayout.centers(lines: counts, lineHeight: lineHeight, gaps: gaps))
        geometry = result
        return result
    }
    /// Where the list should be at `time`, in slot units. Lines framed together are centred by their real heights; when
    /// the pane cannot hold them all, the newest of them is.
    private func target(at time: TimeInterval) -> Double {
        guard let timeline else { return 0 }
        let focus = timeline.focus(at: time)
        guard focus.count > 1 else { return timeline.position(at: time) }
        let geometry = measure()
        let top = geometry.centers[focus.lowerBound] - geometry.heights[focus.lowerBound] / 2
        let bottom = geometry.centers[focus.upperBound] + geometry.heights[focus.upperBound] / 2
        guard bottom - top <= Double(bounds.height) else { return Double(focus.upperBound) }
        return LyricsRowLayout.position(of: (top + bottom) / 2, centers: geometry.centers)
    }
    /// The focus that goes with the song.
    private func songFocus(_ geometry: Geometry) -> Double {
        LyricsRowLayout.center(at: position, centers: geometry.centers, pitch: Double(rowSpacing))
    }
    /// The focus on show.
    private func shownFocus(_ geometry: Geometry) -> Double {
        if let browse { return browse.focus }
        if timeline == nil { return focusRange(geometry).lowerBound }      // a list to be read starts at its top
        return songFocus(geometry) + detour
    }
    /// How far the list can be scrolled.
    private func focusRange(_ geometry: Geometry) -> ClosedRange<Double> {
        guard let first = geometry.centers.first, let last = geometry.centers.last else { return 0...0 }
        guard timeline == nil else { return first...last }      // with the song, any row can be brought to the middle
        // a list to be read: from its first line clear of the top to its last clear of the bottom fade
        let middle = Double(bounds.height) / 2
        let top = geometry.heights[0] * -0.5 + middle - Double(Self.readingTop)
        let bottom = last + geometry.heights[geometry.heights.count - 1] / 2 - middle + Double(Self.fadeHeight)
        return top...max(top, bottom)
    }
    private func makeRow(_ index: Int) -> NSView {
        let row: NSView
        if let line = line(at: index) {
            let lyric = LyricRowView(frame: .zero); lyric.lineIndex = index
            // Every sentence is shaped once at the same font and width, including its off-centre states.
            lyric.configure(line, maximumLines: maximumLines); row = lyric
        } else if timeline?.slots[index].kind == .waiting { row = LyricsWaitView(frame: .zero) }
        else { row = LyricsCreditsView(names: document?.songwriters ?? []) }
        row.wantsLayer = true
        addSubview(row, positioned: .below, relativeTo: cornerShade)
        return row
    }
    /// Puts the rows near the visible area where they belong and lights them.
    private func render(resetMotion: Bool = false) {
        guard document != nil, rowCount > 0 else { return }
        let geometry = measure()
        let focus = shownFocus(geometry), middle = bounds.height / 2
        func center(_ index: Int) -> CGFloat { middle + CGFloat(geometry.centers[index] - focus) }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        var needed = Set((0..<rowCount).filter { index in
            let reach = CGFloat(geometry.heights[index]) / 2 + 12 + rowSpacing      // one row's pitch beyond the edges
            return center(index) > -reach && center(index) < bounds.height + reach
        })
        if timeline != nil, browse == nil {        // the song's neighbours stay ready however tall the current row is
            let anchor = min(rowCount - 1, max(0, Int(position.rounded())))
            needed.formUnion(max(0, anchor - 1)...min(rowCount - 1, anchor + 1))
        }
        for index in rows.keys.filter({ !needed.contains($0) }) { rows.removeValue(forKey: index)?.removeFromSuperview() }
        for index in needed where rows[index] == nil { rows[index] = makeRow(index) }
        let time = lastTime ?? 0, unlit = 0.45 + 0.3 * brightening
        for (index, row) in rows {
            let height: CGFloat = row is LyricRowView ? CGFloat(geometry.heights[index]) + 24 : 44
            let middleY = center(index) + (row is LyricsCreditsView ? 10 : 0)
            let frame = NSRect(x: 18, y: middleY - height / 2, width: columnWidth, height: height)
            if row.frame != frame { row.frame = frame }
            // With the song the model says how strongly a row is lit; a list to be read is evenly lit.
            let emphasis = timeline?.emphasis(of: index, at: time, position: position) ?? 1
            let alpha = CGFloat(unlit + (1 - unlit) * emphasis)
            if let lyric = row as? LyricRowView {
                lyric.setMaximumLines(maximumLines)
                lyric.advance(to: time, emphasis: emphasis, motionGain: motion.gain, playing: lastPlaying ?? false,
                              frameTime: lastFrameTime, resetMotion: resetMotion)
            } else if let wait = row as? LyricsWaitView, let slot = timeline?.slots[index], let end = slot.end {
                wait.advance(to: time, start: slot.start, end: end)
            }
            if row.alphaValue != alpha { row.alphaValue = alpha }
        }
        CATransaction.commit()
    }
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let superview, !isHidden, alphaValue > 0.3 else { return nil }
        let local = convert(point, from: superview)
        guard bounds.contains(local) else { return nil }
        for control in [reloadButton, requestButton] where !control.isHidden && control.frame.contains(local) { return control }
        return self
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }
    /// The start of the timed line whose words are at `point`: none for the gaps, the dots, the credits, an untimed list,
    /// or the faintest half of either fade.
    private func lineStart(at point: NSPoint) -> TimeInterval? {
        guard let timeline, let document, point.y >= Self.fadeHeight / 2, point.y <= bounds.height - Self.fadeHeight / 2 else { return nil }
        for (index, row) in rows where row is LyricRowView && row.frame.insetBy(dx: 0, dy: 9).contains(point) {
            if case .line(let line) = timeline.slots[index].kind { return document.lines[line].start }
        }
        return nil
    }
    private func dragged(_ event: NSEvent, from point: NSPoint) -> Bool {
        hypot(event.locationInWindow.x - point.x, event.locationInWindow.y - point.y) > FileDragView.dragThreshold
    }
    // Presses travel on to the island, so holding the lyrics can toggle them back. A plain tap on a line plays from it.
    override func mouseDown(with event: NSEvent) {
        // the line is the one under the pointer as the press begins: the list may move on before it ends
        press = (event.locationInWindow, event.timestamp, lineStart(at: convert(event.locationInWindow, from: nil)))
        nextResponder?.mouseDown(with: event)
    }
    override func mouseDragged(with event: NSEvent) {
        if let press, dragged(event, from: press.point) { self.press = nil }
        nextResponder?.mouseDragged(with: event)
    }
    override func mouseUp(with event: NSEvent) {
        let press = self.press
        self.press = nil
        nextResponder?.mouseUp(with: event)
        guard let press, let start = press.start, event.timestamp - press.time < Self.holdDelay,
              !dragged(event, from: press.point) else { return }
        onSeek?(start)
    }
    /// A trackpad swipe belongs to the view it began on. One that began elsewhere (a turn of the dial that brought the
    /// lyrics back under the pointer) is not the list's.
    private func takes(_ event: NSEvent) -> Bool {
        let phase = event.phase, momentum = event.momentumPhase
        if !momentum.isEmpty {
            if momentum.contains(.began) { coasting = event.timestamp - liftedAt < 0.25 }
            let mine = coasting
            if momentum.contains(.ended) || momentum.contains(.cancelled) { coasting = false }
            return mine
        }
        if phase.isEmpty { return true }                                    // a mouse wheel
        if phase.contains(.began) || phase.contains(.mayBegin) { swiping = true; coasting = false }
        let mine = swiping
        if phase.contains(.ended) || phase.contains(.cancelled) {
            swiping = false
            liftedAt = mine ? event.timestamp : -.infinity
        }
        return mine
    }
    override func scrollWheel(with event: NSEvent) {
        guard takes(event) else { nextResponder?.scrollWheel(with: event); return }       // as if the list were not there
        guard abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) else { return }    // sideways does nothing here
        // a trackpad says points, a wheel says notches (a line each)
        scroll(by: -Double(event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : LyricRowView.lineHeight)))
    }
}
