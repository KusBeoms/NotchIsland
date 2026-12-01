import CoreText
import Foundation

/// Breaks a long lyric at spaces into lines of similar length, instead of filling the first line and dropping the rest below.
enum LyricsWrap {
    /// The wrapped lines of `attributed` in a column of `width`, stacked `lineHeight` apart (first line at the top, y = 0).
    /// Their string indices are those of the whole text. Writing that runs from right to left starts at the right edge.
    static func lines(_ attributed: NSAttributedString, width: CGFloat, lineHeight: CGFloat) -> (lines: [CTLine], origins: [CGPoint])? {
        guard attributed.length > 0, width > 0 else { return nil }
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        let lines = ranges(attributed, typesetter: typesetter, width: width).map { CTTypesetterCreateLine(typesetter, $0) }
        let rightToLeft = startsRightToLeft(attributed.string)
        let origins = lines.enumerated().map { index, line in
            CGPoint(x: rightToLeft ? CGFloat(CTLineGetPenOffsetForFlush(line, 1, Double(width))) : 0, y: -CGFloat(index) * lineHeight)
        }
        return (lines, origins)
    }

    /// The direction of the first letter: Hebrew, Arabic and their relatives run from right to left.
    private static func startsRightToLeft(_ text: String) -> Bool {
        guard let letter = text.unicodeScalars.first(where: { $0.properties.isAlphabetic }) else { return false }
        switch letter.value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFF, 0x10800...0x10FFF, 0x1E800...0x1EFFF: return true
        default: return false
        }
    }

    private static func ranges(_ attributed: NSAttributedString, typesetter: CTTypesetter, width: CGFloat) -> [CFRange] {
        let text = attributed.string as NSString, length = attributed.length
        // Words, each with the spaces that follow it, measured once.
        var words: [(start: Int, end: Int, ink: CGFloat, advance: CGFloat)] = []
        var start = 0
        for end in 1...length where end == length || (text.character(at: end - 1) == 32 && text.character(at: end) != 32) {
            let line = CTTypesetterCreateLine(typesetter, CFRange(location: start, length: end - start))
            let advance = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            words.append((start, end, advance - CGFloat(CTLineGetTrailingWhitespaceWidth(line)), advance))
            start = end
        }
        // A word wider than the column (or writing without spaces) has to be split inside: leave that to CoreText.
        guard words.allSatisfy({ $0.ink <= width }) else {
            var result: [CFRange] = [], at = 0
            while at < length {
                let count = min(length - at, max(1, CTTypesetterSuggestLineBreak(typesetter, at, Double(width))))
                result.append(CFRange(location: at, length: count))
                at += count
            }
            return result
        }
        func fill(_ limit: CGFloat) -> [CFRange] {
            var result: [CFRange] = [], from = 0, to = 0, used: CGFloat = 0
            for word in words {
                if to > from, used + word.ink > limit {
                    result.append(CFRange(location: from, length: to - from))
                    from = to; used = 0
                }
                used += word.advance; to = word.end
            }
            result.append(CFRange(location: from, length: to - from))
            return result
        }
        // The narrowest column that needs no more lines than the full one: that evens the lines out.
        let count = fill(width).count
        guard count > 1 else { return fill(width) }
        var low = words.map(\.ink).max() ?? 0, high = width
        if fill(low).count <= count { return fill(low) }
        while high - low > 0.5 {
            let middle = (low + high) / 2
            if fill(middle).count > count { low = middle } else { high = middle }
        }
        return fill(high)
    }
}
