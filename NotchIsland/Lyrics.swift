import Foundation
import SQLite3

/// A capped follower keeps ordinary line changes animated even when no instrumental gap exists.
struct LyricsScrollFollower {
    private(set) var position: Double = 0
    let maximumSpeed: Double // rows per second (120pt/s at the normal 40pt row pitch)
    init(maximumSpeed: Double = 3) { self.maximumSpeed = maximumSpeed }
    mutating func reset(to value: Double) { position = value }
    mutating func advance(toward target: Double, deltaTime: Double) {
        let dt = min(1.0 / 15, max(0, deltaTime))
        guard dt > 0 else { return }
        let distance = target - position
        let eased = distance * (1 - exp(-12 * dt))
        let limit = maximumSpeed * dt
        position += min(limit, max(-limit, eased))
        if abs(target - position) < 0.0000001 { position = target }
    }
}

/// Pure geometry of the lyric list. Rows have a variable number of wrapped lines; their centres follow from the
/// cumulative heights, and a fractional position interpolates between neighbouring centres so the scroll stays smooth.
enum LyricsRowLayout {
    /// Most wrapped lines that fit the visible band (`viewportHeight` minus the `margin` kept free above and below).
    static func capacity(viewportHeight: Double, lineHeight: Double, margin: Double) -> Int {
        guard lineHeight > 0 else { return 1 }
        return max(1, Int(((viewportHeight - 2 * margin) / lineHeight).rounded(.down)))
    }
    static func blockHeight(lines: Int, lineHeight: Double) -> Double { Double(max(1, lines)) * lineHeight }
    /// Row centres, measured downwards from the first row's centre (0). Neighbouring blocks keep `gap` between them,
    /// so one-line rows are exactly `lineHeight + gap` apart.
    static func centers(lines: [Int], lineHeight: Double, gap: Double) -> [Double] {
        var result: [Double] = []
        var previousHeight = 0.0
        for count in lines {
            let height = blockHeight(lines: count, lineHeight: lineHeight)
            result.append(result.last.map { $0 + (previousHeight + height) / 2 + gap } ?? 0)
            previousHeight = height
        }
        return result
    }
    /// Centre at a fractional row position: linear between the two neighbours, extended past either end by the edge pitch.
    static func center(at position: Double, centers: [Double], pitch: Double) -> Double {
        guard let first = centers.first, let last = centers.last else { return 0 }
        if position <= 0 { return first + position * (centers.count > 1 ? centers[1] - first : pitch) }
        let top = Double(centers.count - 1)
        if position >= top { return last + (position - top) * (centers.count > 1 ? last - centers[centers.count - 2] : pitch) }
        let index = Int(position.rounded(.down))
        let fraction = position - Double(index)
        return centers[index] + (centers[index + 1] - centers[index]) * fraction
    }
}

/// Playback holds the lyric highlight still; presentation time lets existing motion come to rest.
struct LyricsMotionEnvelope {
    private(set) var gain = 1.0
    private var target = 1.0
    private var from = 1.0
    private var startedAt: Double?
    private var playing: Bool?
    var settled: Bool { gain == target }
    mutating func advance(playing: Bool, frameTime: Double, reset: Bool = false, reduceMotion: Bool = false) {
        let next = playing && !reduceMotion ? 1.0 : 0.0
        if self.playing == nil || reset || reduceMotion {
            gain = next; target = next; from = next; startedAt = frameTime
        } else if next != target {
            from = gain; target = next; startedAt = frameTime
        }
        self.playing = playing
        let duration = target == 0 ? 0.9 : 0.25
        let t = min(1, max(0, (frameTime - (startedAt ?? frameTime)) / duration))
        let eased = min(1, max(0, t * t * t * (t * (t * 6 - 15) + 10)))
        gain = t == 1 ? target : from + (target - from) * eased
    }
}

struct LyricsTrack: Hashable {
    var title: String
    var artist: String
    var album: String
    var duration: Int
    var catalogID: String
    /// The app playing it: decides where its lyrics come from (see PlayerLyricsProvider).
    var player: String = ""
    static let music = "com.apple.Music"
    static let spotify = "com.spotify.client"
    /// Players whose songs can have lyrics: Music from its own cache, Spotify from LRCLIB.
    static let lyricsPlayers: Set<String> = [music, spotify]
}

struct LyricsWord: Equatable {
    var start: TimeInterval
    var end: TimeInterval
    var range: NSRange
    /// Neighbour-smoothed span length used for motion amplitude, so adjacent characters never differ abruptly.
    var spanHint: TimeInterval? = nil
    private var motionSpan: TimeInterval { max(0.01, spanHint ?? (end - start)) }
    func progress(at time: TimeInterval) -> Double {
        min(1, max(0, (time - start) / max(0.01, end - start)))
    }
    static let liftPeak = 1.25
    static let maximumRise = 0.9
    static let fallRatio = 3.0
    /// Total time after `start` at which the lift has fully settled back to zero.
    static let maximumLiftSpan = maximumRise * (1 + fallRatio)
    /// Sung text floats up like a cloud and then sinks back slowly. The rise follows the length of the sung span
    /// (longer syllables rise longer), and the fall is several times slower than the rise.
    func lift(at time: TimeInterval, emphasis: Double, reduceMotion: Bool, minimumRiseDuration: Double = 0) -> Double {
        // Very quick syllables barely move; the full height is reached from about 0.3s of singing.
        let quickness = 0.35 + 0.65 * Self.smoothstep((motionSpan - 0.08) / 0.22)
        return Self.liftPeak * quickness * shape(at: time, emphasis: emphasis, reduceMotion: reduceMotion, minimumRiseDuration: minimumRiseDuration)
    }
    static let swellDelay = 0.08
    static let swellPeak = 0.09
    /// Slowly sung characters swell a little (just after they float up) and shrink back at the same unhurried pace.
    func scale(at time: TimeInterval, emphasis: Double, reduceMotion: Bool, minimumRiseDuration: Double = 0) -> Double {
        let slowness = Self.smoothstep((motionSpan - 0.3) / 0.5)
        return 1 + Self.swellPeak * slowness * shape(at: time - Self.swellDelay, emphasis: emphasis, reduceMotion: reduceMotion, minimumRiseDuration: minimumRiseDuration)
    }
    static func smoothstep(_ x: Double) -> Double { let t = min(1, max(0, x)); return t * t * (3 - 2 * t) }
    /// 0...1: rises over a span-dependent time, then falls three times slower. Both halves have zero velocity and
    /// acceleration at the peak, and the emphasis (scroll focus) is eased so line changes never jerk the motion.
    private func shape(at time: TimeInterval, emphasis: Double, reduceMotion: Bool, minimumRiseDuration: Double) -> Double {
        guard !reduceMotion, time > start else { return 0 }
        let rise = min(Self.maximumRise, max(minimumRiseDuration, motionSpan * 1.6))
        let fall = rise * Self.fallRatio
        let elapsed = time - start
        let value: Double
        if elapsed < rise {
            let t = elapsed / rise
            // Seventh-order smoothstep: velocity, acceleration and jerk vanish at both ends.
            value = t * t * t * t * (35 + t * (-84 + t * (70 - 20 * t)))
        } else {
            let u = min(1, (elapsed - rise) / fall)
            value = 1 - u * u * u * (u * (u * 6 - 15) + 10)   // smootherstep down
        }
        return value * Self.smoothstep(emphasis)
    }
}

struct LyricsLine: Equatable {
    var start: TimeInterval
    var end: TimeInterval?
    var text: String
    var words: [LyricsWord] = []
    /// Sung from the second side of a duet: shown right-aligned.
    var trailing = false
    /// Apple timing spans can contain several characters; interpolate whole composed characters within each span.
    var characterTimings: [LyricsWord] {
        var ranges: [NSRange] = []
        for index in text.indices where !text[index].isWhitespace {
            ranges.append(NSRange(index..<text.index(after: index), in: text))
        }
        let timed = words.flatMap { word -> [LyricsWord] in
            let characters = ranges.filter { NSIntersectionRange($0, word.range).length > 0 }
            guard !characters.isEmpty else { return [] }
            let duration = max(0.01, word.end - word.start) / Double(characters.count)
            return characters.enumerated().map { offset, range in
                LyricsWord(start: word.start + Double(offset) * duration,
                           end: word.start + Double(offset + 1) * duration, range: range)
            }
        }
        // Average each character's span with its neighbours (1-2-1) so motion amplitude changes gradually along the line.
        let spans = timed.map { max(0.01, $0.end - $0.start) }
        return timed.enumerated().map { index, item in
            let before = spans[max(0, index - 1)], after = spans[min(spans.count - 1, index + 1)]
            var smoothed = item
            smoothed.spanHint = 0.25 * before + 0.5 * spans[index] + 0.25 * after
            return smoothed
        }
    }
}

struct LyricsWindow: Equatable {
    var previous = ""
    var current = ""
    var next = ""
}

struct LyricsDocument: Equatable {
    var lines: [LyricsLine]
    var plainText: String
    var songwriters: [String] = []
    var hasUntimedLines = false
    var trailingPlainLines: Set<Int> = []    // which lines of `plainText` are sung from the second side

    /// Only fully timed lyrics move with the song; anything else is a list to be read by scrolling.
    var followsPlayback: Bool { !lines.isEmpty && !hasUntimedLines }
    /// Every line in document order, without timing.
    var readingLines: [LyricsLine] {
        plainText.components(separatedBy: "\n").enumerated().map {
            LyricsLine(start: 0, end: nil, text: $0.element, trailing: trailingPlainLines.contains($0.offset))
        }
    }
    var isTwoSided: Bool { !trailingPlainLines.isEmpty || lines.contains(where: \.trailing) }

    func index(at time: TimeInterval) -> Int {
        var low = 0, high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if lines[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        return max(0, low - 1)
    }
    func position(at time: TimeInterval) -> Double { LyricsTimeline(document: self).position(at: time) }
    func window(at time: TimeInterval) -> LyricsWindow {
        guard !lines.isEmpty else { return LyricsWindow(current: plainText) }
        let i = index(at: time)
        return LyricsWindow(previous: i > 0 ? lines[i - 1].text : "", current: lines[i].text,
                            next: i + 1 < lines.count ? lines[i + 1].text : "")
    }
}

enum LyricsSlotKind: Equatable {
    case line(Int)
    case waiting
    case credits
}
struct LyricsSlot: Equatable {
    var kind: LyricsSlotKind
    var start: Double
    var end: Double?
}

/// A long rest is a stationary countdown row between the finished and upcoming sentence.
/// Lines may overlap (duets): the list moves slightly ahead of the song, while highlighting keeps to the playback clock.
struct LyricsTimeline {
    /// The list moves on this long before the next line begins.
    static let scrollLead = 0.1
    let slots: [LyricsSlot]
    private let ends: [Double]        // when each slot is really over
    private let quietFrom: [Double]   // the latest end of any line up to this slot: a long note can outlast newer lines
    private let cluster: [Int]        // the first slot of the run of lines heard together that this slot belongs to
    init(document: LyricsDocument, duration: Double? = nil) {
        var result: [LyricsSlot] = [], ends: [Double] = [], quietFrom: [Double] = [], cluster: [Int] = []
        var quiet = 0.0
        var members: [(start: Double, end: Double)] = []      // the cluster being built
        func add(_ slot: LyricsSlot, end: Double, cluster first: Int? = nil) {
            cluster.append(first ?? result.count)
            result.append(slot); ends.append(end); quietFrom.append(quiet)
        }
        if let first = document.lines.first, first.start >= 5 {
            add(LyricsSlot(kind: .waiting, start: 0, end: first.start), end: first.start)
        }
        for (index, line) in document.lines.enumerated() {
            let end = line.end ?? document.lines.dropFirst(index + 1).first { $0.start > line.start }?.start
                ?? duration.flatMap { $0 > line.start ? $0 : nil } ?? (line.start + 5)
            let sung = (start: line.start, end: end)
            let joins = members.contains { Self.together($0, sung) }
            if !joins { members = [] }
            members.append(sung)
            quiet = max(quiet, end)
            add(LyricsSlot(kind: .line(index), start: line.start, end: line.end), end: end,
                cluster: joins ? cluster.last : nil)
            if index + 1 < document.lines.count, document.lines[index + 1].start - quiet >= 5 {
                add(LyricsSlot(kind: .waiting, start: quiet, end: document.lines[index + 1].start),
                    end: document.lines[index + 1].start)
            }
        }
        if !document.lines.isEmpty {
            let creditStart = duration.flatMap { $0 >= quiet ? min($0, quiet + 0.8) : nil } ?? (quiet + 0.8)
            add(LyricsSlot(kind: .credits, start: creditStart, end: nil), end: .greatestFiniteMagnitude)
        }
        slots = result; self.ends = ends; self.quietFrom = quietFrom; self.cluster = cluster
    }
    /// Heard together: overlapping for a real stretch, not just by the tail of a held syllable.
    static func together(_ a: (start: Double, end: Double), _ b: (start: Double, end: Double)) -> Bool {
        let overlap = min(a.end, b.end) - max(a.start, b.start)
        return overlap > 0 && (overlap >= 1 || overlap >= 0.5 * min(a.end - a.start, b.end - b.start))
    }
    func joinsPrevious(_ slot: Int) -> Bool { slots.indices.contains(slot) && cluster[slot] < slot }
    func index(at time: Double) -> Int {
        var low = 0, high = slots.count
        while low < high {
            let mid = (low + high) / 2
            if slots[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        return max(0, low - 1)
    }
    /// The slots framed together: the one the list is moving to, and any line heard with it that is still going.
    func focus(at time: Double) -> ClosedRange<Int> {
        guard !slots.isEmpty else { return 0...0 }
        let newest = index(at: time + Self.scrollLead)
        return ((cluster[newest]..<newest).first { ends[$0] > time } ?? newest)...newest
    }
    /// Where the list should be, in slot units.
    func position(at time: Double) -> Double {
        guard !slots.isEmpty else { return 0 }
        let focus = focus(at: time)
        if focus.count > 1 { return Double(focus.lowerBound + focus.upperBound) / 2 }
        let i = focus.upperBound
        guard i + 1 < slots.count, case .line = slots[i].kind, case .line = slots[i + 1].kind else { return Double(i) }
        let quiet = quietFrom[i], arrival = slots[i + 1].start - Self.scrollLead
        guard arrival - quiet > 0.3, time > quiet else { return Double(i) }
        return Double(i) + LyricsWord.smoothstep((time - quiet) / (arrival - quiet))
    }
    /// 0...1: how strongly the row of `slot` is lit. A line stays lit while it is sung, even after newer lines have begun;
    /// otherwise the light goes with the list's position, except that a finished line yields to whatever is sung now.
    func emphasis(of slot: Int, at time: Double, position: Double) -> Double {
        let near = max(0, 1 - abs(Double(slot) - position))
        guard slots.indices.contains(slot), case .line = slots[slot].kind else { return near }
        let start = slots[slot].start, end = ends[slot]
        let held = time < start ? 0 : min(LyricsWord.smoothstep((time - start) / 0.2),
                                          1 - LyricsWord.smoothstep((time - end) / 0.3))
        let yields = time >= end && slots.indices.contains { other in
            guard other != slot, case .line = slots[other].kind else { return false }
            return slots[other].start <= time && time < ends[other]
        }
        return yields ? held : max(near, held)
    }
    static func dotBrightness(at time: Double, start: Double, end: Double) -> [Double] {
        let phase = min(1, max(0, (time - start) / max(0.01, end - start))) * 3
        return (0..<3).map { index in
            let t = min(1, max(0, phase - Double(index)))
            return 0.18 + 0.72 * t * t * (3 - 2 * t)
        }
    }
}

/// What the lyrics pane has to show: the lyrics, or why there are none.
enum LyricsState: Equatable {
    case idle
    case loading                 // looking for them, or Music is still bringing them in
    case notFetched              // nothing in Music's cache for this song: Music has to be asked for them
    case noLyrics                // the source (Apple Music's catalog, or LRCLIB for Spotify) says the song has none
    case cacheGone               // Music's cache was deleted under it: nothing can be read until Music is restarted
    case failed                  // the cache, or the lyrics in it, cannot be read
    case document(LyricsDocument)
}

/// TTML is parsed locally; XML entities never trigger network or filesystem reads.
enum AppleLyricsParser {
    static func time(_ raw: String?) -> TimeInterval? {
        guard let raw else { return nil }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let value: Double?
        if text.hasSuffix("ms") { value = Double(text.dropLast(2)).map { $0 / 1000 } }
        else if text.hasSuffix("s") { value = Double(text.dropLast()) }
        else {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard (1...3).contains(parts.count) else { return nil }
            var seconds = 0.0
            for part in parts {
                guard let number = Double(part), number.isFinite, number >= 0 else { return nil }
                seconds = seconds * 60 + number
            }
            value = seconds
        }
        guard let value, value.isFinite, value >= 0 else { return nil }
        return value
    }

    static func parse(_ text: String) -> LyricsDocument? {
        guard let data = text.data(using: .utf8), data.count <= 8 * 1024 * 1024 else { return nil }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        guard parser.parse(), delegate.sawTTML else { return nil }
        let right = rightSide(declared: delegate.agents, singing: delegate.plainAgents)
        // Voices that begin together stay separate lines, in document order.
        var lines = delegate.lines.enumerated().sorted { ($0.element.start, $0.offset) < ($1.element.start, $1.offset) }
            .map { offset, line in
                var line = line
                line.trailing = delegate.lineAgents[offset].map(right.contains) ?? false
                return line
            }
        for i in lines.indices where lines[i].end == nil {
            lines[i].end = lines.dropFirst(i + 1).first { $0.start > lines[i].start }?.start
        }
        let plain = delegate.plain.joined(separator: "\n")
        guard !plain.isEmpty else { return nil }
        let trailingPlain = delegate.plainAgents.enumerated().filter { $0.element.map(right.contains) ?? false }.map(\.offset)
        return LyricsDocument(lines: lines, plainText: plain, songwriters: delegate.songwriters,
                              hasUntimedLines: delegate.hasUntimedLines, trailingPlainLines: Set(trailingPlain))
    }

    /// The voices shown on the right: every second person, counted over those who sing, in the order the song declares
    /// them (undeclared ones after, as they come in). Groups and other voices stay on the left.
    private static func rightSide(declared: [(id: String, type: String?)], singing: [String?]) -> Set<String> {
        var order: [String] = []
        for agent in singing.compactMap({ $0 }) where !order.contains(agent) { order.append(agent) }
        let known = Set(declared.map(\.id))
        let people = declared.filter { $0.type != "group" && $0.type != "other" && order.contains($0.id) }.map(\.id)
            + order.filter { !known.contains($0) }
        return Set(people.enumerated().filter { $0.offset % 2 == 1 }.map(\.element))
    }

    private final class Delegate: NSObject, XMLParserDelegate {
        struct TimedSpan {
            var depth: Int
            var offset: Int
            var start: Double
            var end: Double?
        }
        struct Word {
            var start: Double
            var end: Double?
            var range: NSRange
        }
        var sawTTML = false
        var lines: [LyricsLine] = []
        var plain: [String] = []
        var agents: [(id: String, type: String?)] = []     // the voices the song declares
        var lineAgents: [String?] = []                     // who sings each of `lines`
        var plainAgents: [String?] = []                    // ... and each of `plain`
        private var agent: String?
        var songwriters: [String] = []
        var hasUntimedLines = false
        private var writerDepth: Int?
        private var writerText = ""
        private var inBody = false, inLine = false, pendingSpace = false
        private var depth = 0
        private var text = ""
        private var start: Double?, end: Double?
        private var spans: [TimedSpan] = []
        private var words: [Word] = []
        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes: [String: String]) {
            depth += 1
            let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
            if name == "tt" { sawTTML = true }
            if name == "body" { inBody = true }
            if name == "songwriter", !inBody { writerDepth = depth; writerText = "" }
            if name == "agent", !inBody, let id = attributes["xml:id"] ?? attributes["id"] { agents.append((id, attributes["type"])) }
            guard inBody else { return }
            if name == "p" {
                inLine = true; text = ""; pendingSpace = false; spans = []; words = []
                agent = attributes["ttm:agent"] ?? attributes["agent"]
                start = AppleLyricsParser.time(attributes["begin"])
                end = AppleLyricsParser.time(attributes["end"])
                if end == nil, let start, let duration = AppleLyricsParser.time(attributes["dur"]) { end = start + duration }
            } else if inLine && name == "span", let t = AppleLyricsParser.time(attributes["begin"]) {
                let spanEnd = AppleLyricsParser.time(attributes["end"])
                    ?? AppleLyricsParser.time(attributes["dur"]).map { t + $0 }
                spans.append(TimedSpan(depth: depth, offset: (text as NSString).length, start: t, end: spanEnd))
                start = min(start ?? t, t)
                if let spanEnd { end = max(end ?? spanEnd, spanEnd) }
            } else if inLine && name == "br" { append(" ") }
        }
        private func append(_ value: String) {
            for character in value {
                if character.isWhitespace { if !text.isEmpty { pendingSpace = true } }
                else {
                    if pendingSpace { text += " "; pendingSpace = false }
                    text.append(character)
                }
            }
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if inLine { append(string) }
            if writerDepth != nil { writerText += string }
        }
        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            if inLine, let string = String(data: CDATABlock, encoding: .utf8) { append(string) }
        }
        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
            defer { depth -= 1 }
            let name = elementName.split(separator: ":").last.map(String.init) ?? elementName
            if name == "songwriter", writerDepth == depth {
                let name = writerText.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                if !name.isEmpty && !songwriters.contains(name) { songwriters.append(name) }
                writerDepth = nil
            }
            if name == "span", let span = spans.last, span.depth == depth {
                spans.removeLast()
                let raw = (text as NSString).substring(from: span.offset) as NSString
                let trimmed = (raw as String).trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    let local = raw.range(of: trimmed)
                    let range = NSRange(location: span.offset + local.location, length: local.length)
                    // Child timings take precedence; retain the parent's uncovered prefix/suffix.
                    let covered = words.map(\.range).filter { NSIntersectionRange($0, range).length > 0 }
                        .sorted { $0.location < $1.location }
                    var cursor = range.location
                    var gaps: [NSRange] = []
                    for child in covered {
                        if child.location > cursor { gaps.append(NSRange(location: cursor, length: child.location - cursor)) }
                        cursor = max(cursor, NSMaxRange(child))
                    }
                    if cursor < NSMaxRange(range) { gaps.append(NSRange(location: cursor, length: NSMaxRange(range) - cursor)) }
                    for untrimmed in gaps {
                        let rawGap = (text as NSString).substring(with: untrimmed) as NSString
                        let trimmedGap = (rawGap as String).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmedGap.isEmpty else { continue }
                        let localGap = rawGap.range(of: trimmedGap)
                        let gap = NSRange(location: untrimmed.location + localGap.location, length: localGap.length)
                        let fraction = Double(gap.location - range.location) / Double(range.length)
                        let finish = Double(NSMaxRange(gap) - range.location) / Double(range.length)
                        let duration = span.end.map { max(0.01, $0 - span.start) }
                        words.append(Word(start: span.start + (duration ?? 0) * fraction,
                                          end: duration.map { span.start + $0 * finish }, range: gap))
                    }
                }
            }
            if name == "p", inLine {
                if !text.isEmpty {
                    plain.append(text); plainAgents.append(agent)
                    if let start {
                        words.sort { $0.start == $1.start ? $0.range.location < $1.range.location : $0.start < $1.start }
                        let timedWords = words.enumerated().map { index, word in
                            let next = index + 1 < words.count ? words[index + 1].start : nil
                            let wordEnd = word.end ?? next ?? end ?? (word.start + 0.2)
                            return LyricsWord(start: word.start, end: max(word.start + 0.01, wordEnd), range: word.range)
                        }
                        lines.append(LyricsLine(start: start, end: end.flatMap { $0 > start ? $0 : nil }, text: text, words: timedWords))
                        lineAgents.append(agent)
                    } else { hasUntimedLines = true }
                }
                inLine = false
            }
            if name == "body" { inBody = false }
        }
    }

}

protocol LyricsProviding {
    func lookup(_ track: LyricsTrack) -> LyricsState
    /// `isCancelled` is polled between cache files so an obsolete lookup stops reading as soon as the track changes.
    func lookup(_ track: LyricsTrack, isCancelled: () -> Bool) -> LyricsState
    /// Changes when the source may hold something new. Asked from the main thread, so it must be cheap.
    func stamp() -> Date?
}
extension LyricsProviding {
    func lookup(_ track: LyricsTrack, isCancelled: () -> Bool) -> LyricsState { lookup(track) }
    func stamp() -> Date? { nil }
}

/// Music.app owns the cache. Only read its catalog responses; never use credentials or issue lyrics requests.
final class AppleMusicLyricsProvider: LyricsProviding {
    let root: URL
    private let maximumBytes = 8 * 1024 * 1024
    init(root: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/com.apple.Music")) {
        self.root = root
    }
    func lookup(_ track: LyricsTrack) -> LyricsState { lookup(track, isCancelled: { false }) }
    func stamp() -> Date? {
        ["Cache.db", "Cache.db-wal", "fsCachedData"].compactMap {
            (try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent($0).path))?[.modificationDate] as? Date
        }.max()
    }
    func lookup(_ track: LyricsTrack, isCancelled: () -> Bool) -> LyricsState {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return .cacheGone }
        guard fm.isReadableFile(atPath: root.path) else { return .failed }
        var best: (score: Int, document: LyricsDocument)?
        var catalog: (score: Int, hasLyrics: Bool)?          // what the best matching entries say about the song itself
        var invalidLyrics = false
        var seen = Set<String>()
        /// Nothing further down the cache can change the answer.
        func answered() -> Bool { best?.score == 300 || (catalog?.score == 300 && catalog?.hasLyrics == false) }
        func consider(_ data: Data) {
            guard data.count <= maximumBytes,
                  let first = data.first(where: { ![UInt8(32), 9, 10, 13].contains($0) }), first == 123,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            // Music asks for the playing song with filter[equivalents]=<its id>; the answer names the entry (it can have
            // another id) that stands for it in this store.
            let filters = (object["meta"] as? [String: Any])?["filters"] as? [String: Any]
            let standIns = (filters?["equivalents"] as? [String: Any])?[track.catalogID] as? [[String: Any]]
            let equivalents = Set((standIns ?? []).compactMap { $0["id"] as? String })
            let songs = (object["data"] as? [[String: Any]] ?? []) + (object["included"] as? [[String: Any]] ?? [])
            for song in songs {
                guard let score = Self.match(song, track: track, equivalents: equivalents) else { continue }
                if let has = (song["attributes"] as? [String: Any])?["hasLyrics"] as? Bool, score >= (catalog?.score ?? -1) {
                    catalog = (score, has || (catalog?.score == score && catalog?.hasLyrics == true))
                }
                guard score > (best?.score ?? -1),
                      let relationships = song["relationships"] as? [String: Any],
                      let lyrics = relationships["syllable-lyrics"] as? [String: Any],
                      let entries = lyrics["data"] as? [[String: Any]] else { continue }
                for entry in entries {
                    guard let attributes = entry["attributes"] as? [String: Any],
                          let ttml = Self.ttml(attributes["ttmlLocalizations"]) else { continue }
                    guard let document = AppleLyricsParser.parse(ttml) else { invalidLyrics = true; continue }
                    best = (score, document)
                    break
                }
            }
        }
        func readFile(_ name: String) {
            // Cache filenames must not escape fsCachedData.
            guard name == (name as NSString).lastPathComponent, !name.isEmpty, seen.insert(name).inserted else { return }
            let url = root.appendingPathComponent("fsCachedData").appendingPathComponent(name)
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= maximumBytes,
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return }
            consider(data)
        }
        let dbURL = root.appendingPathComponent("Cache.db")
        var db: OpaquePointer?
        if sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, let db {
            sqlite3_busy_timeout(db, 100)
            let lyricsRequest = "r.request_key LIKE '%syllable-lyrics%'"
            func read(_ condition: String, order: String = "r.time_stamp DESC", limit: Int) {
                let sql = "SELECT d.isDataOnFS,d.receiver_data FROM cfurl_cache_response r JOIN cfurl_cache_receiver_data d ON r.entry_ID=d.entry_ID WHERE \(condition) ORDER BY \(order) LIMIT \(limit)"
                var statement: OpaquePointer?
                if sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement {
                    while !answered(), sqlite3_step(statement) == SQLITE_ROW {
                        if isCancelled() { break }
                        if sqlite3_column_int(statement, 0) != 0 {
                            if let name = sqlite3_column_text(statement, 1) { readFile(String(cString: name)) }
                        } else {
                            let count = Int(sqlite3_column_bytes(statement, 1))
                            if count > 0, count <= maximumBytes, let bytes = sqlite3_column_blob(statement, 1) { consider(Data(bytes: bytes, count: count)) }
                        }
                    }
                }
                sqlite3_finalize(statement)
            }
            // First what was asked about this very song, however long ago (its lyrics requests before the rest, which can
            // still tell that it has none): the general pass only reaches the latest requests.
            // (Digits only, so the id is safe inside the statement.)
            if !track.catalogID.isEmpty, track.catalogID.allSatisfy({ $0.isASCII && $0.isNumber }) {
                read("r.request_key LIKE '%\(track.catalogID)%'", order: "\(lyricsRequest) DESC, r.time_stamp DESC", limit: 12)
            }
            read(lyricsRequest, limit: 160)
        }
        if let db { sqlite3_close(db) }
        if !answered(), !isCancelled() {
            let directory = root.appendingPathComponent("fsCachedData")
            let keys: Set<URLResourceKey> = [.contentModificationDateKey, .isRegularFileKey]
            let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? []
            let recent = files.compactMap { url -> (URL, Date)? in
                guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
                return (url, values.contentModificationDate ?? .distantPast)
            }.sorted { $0.1 > $1.1 }.prefix(160)
            for (url, _) in recent {
                if isCancelled() || answered() { break }
                readFile(url.lastPathComponent)
            }
        }
        if let best { return .document(best.document) }
        if invalidLyrics { return .failed }
        if catalog?.hasLyrics == false { return .noLyrics }
        // A running Music always has its database. Without it, it was deleted under Music, which goes on writing into the
        // deleted file until it is restarted.
        return fm.fileExists(atPath: dbURL.path) ? .notFetched : .cacheGone
    }
    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }
    static func match(_ song: [String: Any], track: LyricsTrack, equivalents: Set<String> = []) -> Int? {
        if !track.catalogID.isEmpty {
            let id = String(describing: song["id"] ?? "")
            return id == track.catalogID || equivalents.contains(id) ? 300 : nil
        }
        // Title, artist and duration identify a recording; the album string is localised or suffixed too often to be required.
        guard !track.title.isEmpty, !track.artist.isEmpty, track.duration > 0,
              let attributes = song["attributes"] as? [String: Any],
              let title = attributes["name"] as? String, let artist = attributes["artistName"] as? String,
              normalized(title) == normalized(track.title), normalized(artist) == normalized(track.artist),
              let duration = attributes["durationInMillis"] as? NSNumber,
              abs(duration.doubleValue / 1000 - Double(track.duration)) <= 2 else { return nil }
        if !track.album.isEmpty, let album = attributes["albumName"] as? String, normalized(album) == normalized(track.album) { return 200 }
        return 150
    }
    private static func ttml(_ value: Any?, depth: Int = 0) -> String? {
        guard depth < 4 else { return nil }
        if let text = value as? String, text.contains("<") { return text }
        if let dictionary = value as? [String: Any] {
            let preferred = ["original", "ttml"] + Locale.preferredLanguages
            for key in preferred { if let result = ttml(dictionary[key], depth: depth + 1) { return result } }
            for key in dictionary.keys.sorted() { if let result = ttml(dictionary[key], depth: depth + 1) { return result } }
        }
        return nil
    }
}

/// Owned by the main thread; lookups run on the serial worker (only the cheap `stamp()` is asked from the main thread).
final class LyricsController {
    private let provider: LyricsProviding
    private let queue = DispatchQueue(label: "ni.lyrics", qos: .utility)
    private let lock = NSLock()
    private var workerRequest = UUID()           // read by the worker to drop obsolete lookups
    private(set) var track: LyricsTrack?
    /// Bumped whenever `state` is replaced, so views can compare a number instead of a whole document.
    private(set) var version = 0
    private(set) var state: LyricsState = .idle { didSet { version += 1 } }
    private(set) var requestID = UUID() {
        didSet { lock.lock(); workerRequest = requestID; lock.unlock() }
    }
    private(set) var loading = false
    private var nextScan = Date.distantPast
    private var lastScanStart = Date.distantPast
    private var misses = 0
    private var forceRefresh = false
    private var preparingUntil = Date.distantPast          // until then, "nothing yet" is not worth reporting
    private var scannedStamp: Date?                        // the cache as it was when the last lookup began
    private var nextStampCheck = Date.distantPast
    /// A missing or unreadable cache is retried with a growing delay instead of every few seconds. Music writing to its
    /// cache cuts the wait short.
    static let backoff: [TimeInterval] = [10, 30, 60]
    /// Music brings a new song's lyrics in a moment after it starts; after asking Music for them it can take longer (its
    /// window may have to be opened first).
    static let settleTime: TimeInterval = 4, fetchTime: TimeInterval = 15
    static let rescanGap: TimeInterval = 2                 // Music writes often: never look more often than this for it
    private var cache: [LyricsTrack: LyricsDocument] = [:]
    var onChange: (() -> Void)?
    init(provider: LyricsProviding = AppleMusicLyricsProvider()) { self.provider = provider }
    func select(_ track: LyricsTrack?) {
        guard self.track != track else { return }
        suspend()
        self.track = track
        misses = 0; nextScan = .distantPast; forceRefresh = false; preparingUntil = .distantPast
        state = track.flatMap { cache[$0] }.map { .document($0) } ?? .idle
    }
    /// Stops the current lookup. The back-off survives, so closing and reopening the pane cannot defeat it.
    func suspend() {
        requestID = UUID(); loading = false
        if state == .loading { state = .idle }
    }
    /// The user asked for lyrics: look again at once. `force`: also when there already is an answer (it starts over).
    func requestNow(force: Bool = false) {
        if force {
            suspend(); forceRefresh = true; preparingUntil = .distantPast
            if case .document = state {} else { state = .idle }
        }
        misses = 0; nextScan = .distantPast
    }
    /// Music has been asked to fetch the lyrics: say they are on their way and watch closely until they land.
    func expect(now: Date = Date()) {
        if case .document = state { return }
        suspend()
        state = .loading; preparingUntil = now.addingTimeInterval(Self.fetchTime)
        misses = 0; nextScan = .distantPast
    }
    /// Asking Music did not work out: stop waiting.
    func stopExpecting() { preparingUntil = .distantPast; nextScan = .distantPast }
    func refreshIfNeeded(now: Date = Date()) {
        guard let track, !loading else { return }
        if case .document = state, !forceRefresh { return }
        if now < nextScan {
            // Not due, but Music may just have written them: look as soon as its cache has changed.
            guard now >= nextStampCheck, now.timeIntervalSince(lastScanStart) >= Self.rescanGap else { return }
            nextStampCheck = now.addingTimeInterval(1)
            guard provider.stamp() != scannedStamp else { return }
        }
        forceRefresh = false
        loading = true; lastScanStart = now; scannedStamp = provider.stamp()
        if state == .idle { state = .loading; preparingUntil = max(preparingUntil, now.addingTimeInterval(Self.settleTime)) }
        let id = UUID(); requestID = id
        queue.async { [weak self, provider, lock] in
            func current() -> Bool { guard let self else { return false }; lock.lock(); defer { lock.unlock() }; return self.workerRequest == id }
            guard current() else { return }       // skipped while it waited behind an older lookup
            let result = provider.lookup(track, isCancelled: { !current() })
            DispatchQueue.main.async { self?.accept(result, for: track, request: id) }
        }
    }
    func accept(_ result: LyricsState, for track: LyricsTrack, request: UUID) {
        guard self.track == track, requestID == request else { return }
        loading = false
        // Still preparing: nothing there yet is expected for a moment (a just restarted Music has not even made its
        // cache), so keep saying so and look again shortly.
        if result == .notFetched || result == .cacheGone, state == .loading, lastScanStart < preparingUntil {
            nextScan = lastScanStart.addingTimeInterval(1)
            return
        }
        if state != result { state = result }                // the same answer again: nothing to redraw
        if case .document(let document) = result {
            misses = 0
            if cache.count >= 40 { cache.removeAll(keepingCapacity: true) }
            cache[track] = document
        } else {
            nextScan = lastScanStart.addingTimeInterval(Self.backoff[min(misses, Self.backoff.count - 1)])
            misses += 1
        }
        onChange?()
    }
}
