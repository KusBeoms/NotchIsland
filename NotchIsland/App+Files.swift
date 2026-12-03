import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

// MARK: - The file pocket: add, remove, follow, drag in and out.

extension App {
    // MARK: files (the pocket)

    func fileAdd(_ urls: [URL]) {
        for u in urls where !files.contains(where: { $0.path == u.path }) { files.append(u) }
        syncActivities(); fileSave(); refreshUI()
        checkFiles()                              // bookmarks, so that they can be followed later
    }
    func fileRemove(_ u: URL) {
        stampPasted([u])
        let at = files.firstIndex(of: u)
        files.removeAll { $0 == u }; slotItems.removeValue(forKey: .file(u))
        forgetBookmark(u)
        // the pocket (and an open card) moves on to the file that took this one's place
        let next = at.flatMap { files.isEmpty ? nil : files[min($0, files.count - 1)] }
        if pocketFile == u { pocketFile = next }
        if selected == .file(u) { selected = next.map { .file($0) } }
        syncActivities(); fileSave(); refreshUI()
    }
    /// A tap on one of the pocket's small tiles.
    func pickFile(_ u: URL) {
        guard files.contains(u) else { return }
        selected = .file(u); pinned = true
        haptic(.alignment)
        refreshUI(); applyShape()
    }
    @objc func filesClear() {
        clearedFiles = files
        stampPasted(files)
        for u in files { slotItems.removeValue(forKey: .file(u)); forgetBookmark(u) }
        files.removeAll(); syncActivities(); fileSave(); refreshUI()
    }
    @objc func restoreClearedFiles() {
        fileAdd(clearedFiles); clearedFiles = []
    }
    func fileSave() {
        guard demoShelf == nil else { return }
        UserDefaults.standard.set(files.map { $0.path }, forKey: "pocketFiles")
        let marks = files.compactMap { u in fileBookmarks[u].map { (u.path, $0) } }
        UserDefaults.standard.set(Dictionary(marks, uniquingKeysWith: { first, _ in first }), forKey: "pocketBookmarks")
    }
    func fileLoad() {
        let paths = demoShelf ?? UserDefaults.standard.stringArray(forKey: "pocketFiles") ?? []
        // (making a URL otherwise asks the drive whether it is a folder: not one that may stall)
        files = paths.map { FileLookup.shared.isSlow($0) ? URL(fileURLWithPath: $0, isDirectory: false) : URL(fileURLWithPath: $0) }
        let marks = demoShelf == nil ? UserDefaults.standard.dictionary(forKey: "pocketBookmarks") as? [String: Data] ?? [:] : [:]
        fileBookmarks = Dictionary(files.compactMap { u in marks[u.path].map { (u, $0) } }, uniquingKeysWith: { first, _ in first })
        pocketLoaded = true
    }

    // MARK: following files that are renamed or moved

    private func forgetBookmark(_ u: URL) {
        fileBookmarks.removeValue(forKey: u); bookmarkedID.removeValue(forKey: u); missingSince.removeValue(forKey: u)
    }

    /// Run every few seconds: keeps a bookmark of each file that is there, and looks for the ones that are not.
    func checkFiles(now: Date = Date()) {
        for u in files {
            let facts = FileLookup.shared.facts(u)
            if facts.exists {
                missingSince.removeValue(forKey: u)
                guard let id = facts.fileID, bookmarkedID[u] != id else { continue }
                bookmarkedID[u] = id
                FileLookup.shared.bookmark(u) { [weak self] data in
                    guard let self, self.files.contains(u) else { return }
                    self.fileBookmarks[u] = data; self.fileSave()
                }
            } else if let data = fileBookmarks[u] {
                // gone for a moment is not gone: an app saving it takes it away and puts it back
                let since = missingSince[u] ?? now
                missingSince[u] = since
                guard now.timeIntervalSince(since) >= 3 else { continue }
                FileLookup.shared.locate(data, wasAt: u) { [weak self] found in
                    if let found { self?.fileMoved(u, to: found) }
                }
            }
        }
    }

    /// The same file under its new name or in its new folder.
    func fileMoved(_ old: URL, to new: URL) {
        guard let i = files.firstIndex(of: old), new.path != old.path else { return }
        if files.contains(where: { $0.path == new.path }) { fileRemove(old); return }
        files[i] = new
        if let k = actOrder.firstIndex(of: .file(old)) { actOrder[k] = .file(new) }
        if selected == .file(old) { selected = .file(new) }
        if pocketFile == old { pocketFile = new }
        slotItems.removeValue(forKey: .file(old))              // its small views are made again, with the new name
        fileBookmarks[new] = fileBookmarks[old]
        forgetBookmark(old)
        fileInfo.removeValue(forKey: old); c.fileShown = nil
        fileSave(); refreshUI(); applyShape()
        checkFiles()
    }

    /// A look at a file on a slow drive has come back.
    func fileLookedUp(_ u: URL) {
        guard files.contains(u) else { return }
        fileInfo.removeValue(forKey: u); c.fileShown = nil
        (slotItems[.file(u)]?.icon as? FilePreviewView)?.recheck()
        c.fIcon.recheck()
        checkFiles()
        refreshUI(); applyShape()
    }

    // MARK: the open card

    /// Opens the shown file with its app, then gets out of the way (like opening the music app from the cover).
    @objc func openFileTapped() {
        guard case .file(let u)? = cardKind else { return }
        guard FileLookup.shared.facts(u).exists else {       // gone since the card was filled: show that instead
            fileInfo.removeValue(forKey: u); c.fileShown = nil; refreshUI()
            return
        }
        openFile(u)
        dismissIsland()
        refreshUI(); applyShape()
    }
    @objc func revealFileTapped() { if case .file(let u)? = cardKind { NSWorkspace.shared.activateFileViewerSelecting([u]) } }
    @objc func removeFileTapped() {
        guard case .file(let u)? = cardKind else { return }
        fileRemove(u)
        if files.isEmpty { pinned = false }    // (otherwise the card stays, on the next file)
        if isPasted(u) { discardFile(u) }      // our own copy of pasted text goes to the Trash (it can be taken back from there)
        refreshUI(); applyShape()
    }

    func fileSubtitle(_ u: URL) -> String {
        let facts = FileLookup.shared.facts(u)
        guard facts.exists else { return "연결을 확인하세요 · 파일에 접근할 수 없음" }
        if let c = fileInfo[u] { return c }
        if isPasted(u) { let preview = pastedPreview(u); fileInfo[u] = preview; return preview }     // what it says, not where it is
        let size = facts.size.map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        let info = [u.deletingLastPathComponent().lastPathComponent, size].compactMap { $0 }.joined(separator: " · ")
        fileInfo[u] = info
        return info
    }

    /// The file a drag starting at the pointer would carry: the open file card's icon / name, or a file icon in the compact island.
    func fileForDrag(_ e: NSEvent) -> URL? {
        if shape == .expanded {
            guard body == .file, case .file(let u)? = cardKind else { return nil }
            guard let card = c.cards[.file] else { return nil }
            return c.fIcon.frame.union(c.fName.frame).contains(card.convert(e.locationInWindow, from: nil)) ? u : nil
        }
        if case .file(let u)? = kindAtMouse() { return u }
        return nil
    }
    /// Ends everything a press (pointer or sensor) had under way, so a release afterwards acts on nothing.
    func cancelPress() {
        longPressTimer?.invalidate(); longPressTimer = nil
        pressing = false; pressedWhileExpanded = false; lyricsHoldFired = false
        popUntil = .distantPast
        idleHold = nil
        islandHeld = false
        sensorRecognizer.cancel()
    }

    /// Called every frame: is a file drag (from Finder...) in progress, and is it near the notch?
    func trackFileDrag(_ m: NSPoint) {
        if islandSuppressed { dragActive = false; dragEntered = false; dragNear = false; return }     // no drop target while hidden
        let down = NSEvent.pressedMouseButtons & 1 != 0
        if down && !wasBtn { downChange = NSPasteboard(name: .drag).changeCount; dragActive = false }
        if down, !dragActive {                          // the drag pasteboard is only looked at while the button is held
            let pb = NSPasteboard(name: .drag)
            if pb.changeCount != downChange, pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) { dragActive = true }
        }
        if !down { dragActive = false; dragEntered = false }
        wasBtn = down
        let zone = dropping ? frame(for: .expanded).insetBy(dx: -30, dy: -30)
                            : NSRect(x: screen.frame.midX - 110, y: screen.frame.maxY - 70, width: 220, height: 70)
        let near = dragActive && zone.contains(toDesign(m))
        if near != dragNear { dragNear = near }
    }
}
