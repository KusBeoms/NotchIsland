import AppKit

// MARK: - Holding the empty notch, and the pasted note.

extension App {
    /// What is holding the empty notch down.
    enum IdleHold: Equatable { case pointer, sensor(since: Date) }

    /// A sensor "hold" that lasts this long is a dark room, not a finger: give Command-V back.
    static let sensorHoldLimit: TimeInterval = 10

    func releaseSensorHold() {
        if case .sensor? = idleHold { idleHold = nil }
    }

    /// Command-V while the empty notch is held.
    func pasteNote(_ string: String? = NSPasteboard.general.string(forType: .string)) {
        guard idleHold != nil, let s = string?.trimmingCharacters(in: .newlines),
              !s.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        note = String(s.prefix(NoteView.limit))
        idleHold = nil; popUntil = .distantPast
        haptic(.levelChange)
        refreshUI(); applyShape()
    }

    func dismissNote() {
        guard note != nil else { return }
        note = nil
        haptic(.alignment)
        refreshUI(); applyShape()
    }

    /// The island that holds the note: as wide as its longest line (within limits), as tall as the wrapped text.
    func noteSize(_ text: String) -> (w: CGFloat, h: CGFloat) {
        // measuring a long note is slow and the answer is asked for every tick: remember it
        if let cached = noteSizeCache, cached.text == text, cached.screen == screen.frame.size, cached.notch == notchH { return (cached.w, cached.h) }
        let side = 2 * (NoteView.pad + earRadius(notchH + 100))
        let widest = max(expandedCardWidth, min(NoteView.maxWidth, screen.frame.width - 80))
        let w = max(expandedCardWidth, min(widest, NoteView.naturalWidth(text) + side))
        let textH = NoteView.height(text, width: w - side)
        let h = min(notchH + 2 + textH + 14, screen.frame.height * 0.6)
        noteSizeCache = (text, screen.frame.size, notchH, w, h)
        return (w, h)
    }
}
