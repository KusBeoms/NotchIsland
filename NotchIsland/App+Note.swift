import AppKit

// MARK: - Holding the notch to paste: the text becomes a file in the pocket, and its card can show it large.

extension App {
    /// What is holding the empty notch down.
    enum IdleHold: Equatable { case pointer, sensor(since: Date) }

    /// A sensor "hold" that lasts this long is a dark room, not a finger: give Command-V back.
    static let sensorHoldLimit: TimeInterval = 10

    func releaseSensorHold() {
        if case .sensor? = idleHold { idleHold = nil }
    }

    static var defaultPasteDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("NotchIsland/Pasted", isDirectory: true)
    }

    /// Command-V while the notch (or the island) is held: the text is saved as a file and goes into the pocket, like a dropped one.
    func pasteNote(_ string: String? = NSPasteboard.general.string(forType: .string)) {
        guard idleHold != nil || islandHeld, let s = string, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        cancelPress()                          // the release that follows opens nothing
        haptic(.levelChange)
        if let u = savePasted(s) { fileAdd([u]); selected = .file(u) }
        else { note = viewerText(s) }          // it could not be saved: show it rather than lose it
        refreshUI(); applyShape()
    }

    /// A new text file in the app's own folder, named by the time.
    func savePasted(_ s: String) -> URL? {
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX"); stamp.dateFormat = "M-d HH.mm.ss"
        let base = "붙여넣은 글 " + stamp.string(from: Date())
        var url = pasteDirectory.appendingPathComponent(base + ".txt"), n = 2
        while FileManager.default.fileExists(atPath: url.path) { url = pasteDirectory.appendingPathComponent("\(base) \(n).txt"); n += 1 }
        do {
            try FileManager.default.createDirectory(at: pasteDirectory, withIntermediateDirectories: true)
            try s.write(to: url, atomically: true, encoding: .utf8)
        } catch { return nil }
        return url
    }

    /// One of the files made from pasted text. (By its path alone: this is asked about files on any drive.)
    func isPasted(_ u: URL) -> Bool { u.deletingLastPathComponent().path == pasteDirectory.path }

    /// A pasted file that has left the pocket is kept this long (it may be open somewhere), then goes to the Trash.
    static let pastedKeep: TimeInterval = 7 * 24 * 3600

    /// Pasted files leaving the pocket: their week starts now.
    func stampPasted(_ urls: [URL]) {
        for u in urls where isPasted(u) { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: u.path) }
    }

    /// Pasted text can be anything copied, passwords too: what is no longer in the pocket does not stay on disk for ever.
    func sweepPasted(now: Date = Date()) {
        guard pocketLoaded, demoShelf == nil,                    // never without knowing what is in the pocket (nor for a demo one)
              let all = try? FileManager.default.contentsOfDirectory(at: pasteDirectory, includingPropertiesForKeys: [.contentModificationDateKey],
                                                                     options: .skipsHiddenFiles) else { return }
        // by name alone, whatever the pocket's path to it looks like: keeping one file too many is the safe mistake
        let kept = Set((files + clearedFiles).map { $0.lastPathComponent })
        for u in all where u.pathExtension == "txt" && !kept.contains(u.lastPathComponent) {
            guard let changed = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  now.timeIntervalSince(changed) >= Self.pastedKeep else { continue }
            discardFile(u)
        }
    }

    /// The first line of a pasted file, for its card (only the beginning is read: it may be large).
    func pastedPreview(_ u: URL) -> String {
        let handle = try? FileHandle(forReadingFrom: u)
        defer { try? handle?.close() }
        let head = String(decoding: (try? handle?.read(upToCount: 4096)) ?? Data(), as: UTF8.self)
        let line = head.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
        return TextClip.tail(line ?? "", limit: 40)
    }

    /// What the large view shows of a text: longer ones are cut (it is for reading and copying by hand).
    func viewerText(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .newlines)
        return t.count > NoteView.limit ? String(t.prefix(NoteView.limit)) + "…" : t
    }

    /// "보기" on a pasted file's card: the text, large, until it is clicked.
    @objc func viewFileTapped() {
        guard case .file(let u)? = cardKind, isPasted(u) else { return }
        guard let text = try? String(contentsOf: u, encoding: .utf8) else {       // gone since the card was filled: show that instead
            fileInfo.removeValue(forKey: u); c.fileShown = nil; refreshUI()
            return
        }
        note = viewerText(text)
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
