import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

// MARK: - Seeking: progress bar drag, sideways scroll on the music card, a tap on a lyric line.

extension App {
    // MARK: seeking (progress bar drag, or sideways scrolling on the music card)

    func cancelPendingSeek() {
        seekTimer?.invalidate(); seekTimer = nil
        seekFraction = nil; seekTrack = nil
        seekHoldUntil = .distantPast
    }

    func scrubBy(_ d: CGFloat, _ m: Media) {
        guard m.duration > 0, m.trackID == media?.trackID else { return }
        seekTrack = m.trackID
        let base = seekFraction ?? CGFloat(m.elapsedNow / m.duration)
        seekFraction = min(1, max(0, base + d))
        refreshUI()
        seekTimer?.invalidate()
        let t = Timer(timeInterval: 0.3, repeats: false) { [weak self] _ in self?.commitSeek() }
        RunLoop.main.add(t, forMode: .common); seekTimer = t
    }

    func scrubbed(_ f: CGFloat, final: Bool) {
        if !final && scrubbingTrack == nil { scrubbingTrack = media?.trackID }
        let target = scrubbingTrack ?? media?.trackID
        if final { scrubbingTrack = nil }
        guard let target, target == media?.trackID else { cancelPendingSeek(); return }
        seekTimer?.invalidate(); seekTimer = nil
        seekTrack = target
        seekFraction = f
        if final { commitSeek() } else { refreshUI() }
    }

    func commitSeek() {
        guard let f = seekFraction, let target = seekTrack, let m = media,
              target == m.trackID, m.duration > 0 else { cancelPendingSeek(); return }
        seek(to: Double(f) * m.duration)
    }

    /// Moves the playing track to `position` (playing or paused as it was) and shows it there at once.
    func seek(to position: TimeInterval) {
        guard var m = media else { return }
        cancelPendingSeek()
        sendSeek(position)
        m.elapsed = position; m.readAt = Date(); media = m
        seekHoldUntil = Date().addingTimeInterval(1.5)
        refreshUI()
    }

    /// A tap on a line of the lyrics: play from where it begins. (The very time of the line is sent, not a fraction of the
    /// track: rounding could land a hair before it, on the line above.)
    func seekToLyric(_ start: TimeInterval) {
        guard supportsLyrics, let m = media, m.duration > 0 else { return }
        seek(to: min(m.duration, max(0, start + lyricsDelay)))      // the line as shown, with the song's timing fix
        c.lyricsPane.seeked(to: lyricsPlaybackTime, playing: m.playing)
    }
}
