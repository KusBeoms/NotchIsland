import Foundation

// MARK: - Lyrics timing, set by hand per song
//
// LRCLIB's timings are typed in by people, so a song's lyrics can run a beat ahead of or behind it the whole way
// through. Nothing in the song tells by how much: the listener moves them by half a second at a time from the lyrics'
// right-click menu, and the choice is kept for that song.

struct LyricsOffsets {
    static let step: TimeInterval = 0.5
    static let limit: TimeInterval = 10
    static let key = "lyricsTimingOffsets"
    static let maximumSongs = 500
    let defaults: UserDefaults

    static func id(_ track: LyricsTrack) -> String { [track.player, track.title, track.artist].joined(separator: "\u{1}") }

    /// How much later (+) or earlier (−) than the song the lyrics are shown.
    func delay(for track: LyricsTrack?) -> TimeInterval {
        guard let track else { return 0 }
        return (defaults.dictionary(forKey: Self.key)?[Self.id(track)] as? NSNumber)?.doubleValue ?? 0
    }

    /// Kept in half-second steps within ±10 s; back at zero the song is forgotten.
    func set(_ value: TimeInterval, for track: LyricsTrack) {
        var all = defaults.dictionary(forKey: Self.key) ?? [:]
        let id = Self.id(track)
        let clamped = min(Self.limit, max(-Self.limit, value.isFinite ? value : 0))
        let stepped = (clamped / Self.step).rounded() * Self.step
        if stepped == 0 { all.removeValue(forKey: id) } else { all[id] = stepped }
        if all.count > Self.maximumSongs { all = [id: stepped] }     // very rare: start over rather than grow without end
        defaults.set(all, forKey: Self.key)
    }

    /// "0.5초 늦게", "1.0초 빠르게", or "원래대로".
    static func label(_ delay: TimeInterval) -> String {
        guard delay != 0 else { return "원래대로" }
        let amount = String(format: "%.1f초", abs(delay))
        return delay > 0 ? amount + " 늦게" : amount + " 빠르게"
    }
}
