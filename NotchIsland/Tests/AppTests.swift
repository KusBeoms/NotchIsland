// App globals from main.swift are prepended by run.sh; no application lifecycle is started.
let testApplication = NSApplication.shared
// Settings written by the tests go to a throwaway suite, never to the real preferences.
Settings.store = UserDefaults(suiteName: "ni-app-tests-\(getpid())")!

func makeTestApp() -> App {
    let app = App()
    app.panel = NSPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
    app.view = IslandView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    app.panel.contentView = app.view
    app.mainP = Piece(panel: app.panel)
    app.makeSlotItems()
    app.simLux = 1000
    app.scaleProbe = { _ in 1 }                                          // whatever resolution this Mac is set to
    app.inputIdleSeconds = { 1000 }
    app.lockProbe = { false }; app.mirrorInfo = { nil }                  // no real session / display queries              // the real session's input must not decide what a test sees
    app.notchPointerProbe = { false }                                    // nor the real pointer
    app.pointer = { NSPoint(x: -10_000, y: -10_000) }
    // pasted text and discarded files stay in a throwaway folder, never in the real app folder or the Trash
    app.pasteDirectory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ni-paste-\(getpid())-\(UUID().uuidString)")
    app.discardFile = { try? FileManager.default.removeItem(at: $0) }
    app.sendSeek = { _ in }                                              // never a seek command to the user's player
    // Keep step() from querying real hardware or launching background helpers.
    let later = CFAbsoluteTimeGetCurrent() + 3600
    app.tAppearance = later; app.tFiles = later; app.tVolume = later
    app.tBattery = later; app.tMusic = later; app.tAirPods = later
    return app
}
func track(_ title: String = "Track", artist: String = "Artist", bundle: String = "test.player") -> Media {
    Media(title: title, artist: artist, playing: true, duration: 120, elapsed: 0,
          readAt: Date(), storeID: "", bundleID: bundle)
}
func isAnimating(_ eq: EqView) -> Bool {
    Mirror(reflecting: eq).children.first { $0.label == "animating" }?.value as? Bool ?? false
}
func bannerTitle(_ app: App) -> String? {
    if case .battery(let title, _, _)? = app.banner { return title }
    return nil
}

// Removing an active media item must release both the expanded and compact audio users.
let audioApp = makeTestApp()
audioApp.media = track()
audioApp.shape = .expanded
audioApp.syncActivities()
audioApp.populate(audioApp.c, bn: nil, kind: .media)
let compactEq = audioApp.slotItems[.media]!.detail as! EqView
audioApp.usedViews = [compactEq]
audioApp.refreshSlots()
assert(isAnimating(audioApp.c.bodyEq) && isAnimating(compactEq))
// Nobody can see the island (screen asleep, locked): the equalizer lets go of the audio tap, and takes it back after.
func equalizers() { audioApp.populate(audioApp.c, bn: nil, kind: .media); audioApp.refreshSlots() }
audioApp.displayAsleep = true; equalizers()
assert(!isAnimating(audioApp.c.bodyEq) && !isAnimating(compactEq))
audioApp.displayAsleep = false; equalizers()
assert(isAnimating(audioApp.c.bodyEq) && isAnimating(compactEq))
audioApp.screenLocked = true; equalizers()
assert(!isAnimating(audioApp.c.bodyEq) && !isAnimating(compactEq))
audioApp.screenLocked = false; equalizers()
assert(isAnimating(audioApp.c.bodyEq) && isAnimating(compactEq))
audioApp.media = nil
audioApp.populate(audioApp.c, bn: nil, kind: nil)
audioApp.refreshSlots()
assert(!isAnimating(audioApp.c.bodyEq) && !isAnimating(compactEq))

// A track change cancels the delayed scroll seek, but ordinary position updates do not.
let seekApp = makeTestApp()
seekApp.media = track()
seekApp.shape = .expanded
seekApp.scrubBy(0.2, seekApp.media!)
var sameTrack = seekApp.media!
sameTrack.elapsed = 10
seekApp.media = sameTrack
assert(seekApp.seekFraction != nil && seekApp.seekTimer?.isValid == true)
let nextTrack = track(artist: "Different artist") // Same title must not defeat the identity check.
seekApp.artCache[seekApp.artworkKey(nextTrack)] = (NSImage(size: NSSize(width: 1, height: 1)), accent)
seekApp.seekHoldUntil = Date().addingTimeInterval(10)
seekApp.applyPolled(.media(nextTrack))
assert(seekApp.media?.trackID == nextTrack.trackID)
assert(seekApp.seekFraction == nil && seekApp.seekTrack == nil && seekApp.seekTimer == nil)
assert(seekApp.seekHoldUntil == .distantPast)
seekApp.commitSeek() // A cancelled seek must send no command or mutate the next track.
assert(seekApp.media?.elapsed == 0)

// Mouse moves and mouse-up from the old gesture cannot start a seek on the new track.
seekApp.media = track()
seekApp.scrubbed(0.4, final: false)
seekApp.media = nextTrack
seekApp.scrubbed(0.6, final: false)
seekApp.scrubbed(0.8, final: true)
assert(seekApp.seekFraction == nil && seekApp.scrubbingTrack == nil && seekApp.media?.elapsed == 0)
seekApp.scrubbed(0.3, final: false) // A fresh gesture on the new track still works.
assert(seekApp.seekFraction == 0.3 && seekApp.seekTrack == nextTrack.trackID)
seekApp.media = nil
seekApp.scrubbed(0.5, final: true)
assert(seekApp.seekFraction == nil && seekApp.seekTrack == nil)
seekApp.populate(seekApp.c, bn: nil, kind: nil)
seekApp.refreshSlots()

// A transient warning interrupts a completed timer, then returns to that timer on expiry.
let timerApp = makeTestApp()
timerApp.timer.startCountdown(minutes: 1)
timerApp.timer.target = 0
timerApp.timer.toggle()
timerApp.selected = .timer
timerApp.pinned = true
timerApp.syncActivities()
timerApp.showBanner(.battery(title: "배터리 부족", level: 10, color: bannerRed), autoHide: 3, feedback: false)
assert(timerApp.body == .banner)
timerApp.bannerHideAt = Date().addingTimeInterval(-1)
timerApp.step()
assert(timerApp.banner == nil && timerApp.body == .timer && timerApp.timer.finished && timerApp.pinned)

// Connection flags can arrive late; correct the title without extending the notification.
let batteryApp = makeTestApp()
batteryApp.applyBattery(Battery(level: 60, plugged: false, charging: false))
assert(batteryApp.banner == nil)
batteryApp.applyBattery(Battery(level: 60, plugged: true, charging: false))
assert(bannerTitle(batteryApp) == "전원 연결됨")
let expires = batteryApp.bannerHideAt
batteryApp.applyBattery(Battery(level: 60, plugged: true, charging: true))
assert(bannerTitle(batteryApp) == "충전 중" && batteryApp.bannerHideAt == expires)
batteryApp.applyBattery(Battery(level: 80, plugged: true, charging: false))
assert(bannerTitle(batteryApp) == "전원 연결됨" && batteryApp.bannerHideAt == expires)
batteryApp.applyBattery(Battery(level: 80, plugged: false, charging: false))
assert(batteryApp.banner == nil && batteryApp.bannerHideAt == nil)
batteryApp.applyBattery(Battery(level: 100, plugged: true, charging: false))
assert(bannerTitle(batteryApp) == "충전됨")
batteryApp.syncActivities()
assert(batteryApp.acts.isEmpty)
print("App audio, seek, timer banner and charging regression checks passed")

// Synthetic covers verify hue extraction, neutral artwork and colour propagation to both graphs.
func cover(_ background: NSColor, patch: NSColor? = nil) -> NSImage {
    let context = CGContext(data: nil, width: 48, height: 48, bitsPerComponent: 8, bytesPerRow: 48 * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(background.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: 48, height: 48))
    if let patch {
        context.setFillColor(patch.cgColor)
        context.fill(CGRect(x: 16, y: 16, width: 16, height: 16))
    }
    return NSImage(cgImage: context.makeImage()!, size: NSSize(width: 48, height: 48))
}
func rgb(_ color: NSColor) -> (CGFloat, CGFloat, CGFloat) {
    let c = color.usingColorSpace(.sRGB)!
    return (c.redComponent, c.greenComponent, c.blueComponent)
}
let blueCover = cover(.blue)
let blue = playbackColor(from: blueCover)
let (br, bg, bb) = rgb(blue)
assert(bb > 0.8 && br < 0.1 && bg < 0.1)
let (wr, wg, wb) = rgb(playbackColor(from: cover(.white, patch: .blue)))
assert(wb > 0.8 && wr < 0.1 && wg < 0.1) // Neutral margins must not wash out the accent.
let (gr, gg, gb) = rgb(playbackColor(from: cover(NSColor(srgbRed: 0.3, green: 0.3, blue: 0.3, alpha: 1))))
assert(abs(gr - gg) < 0.01 && abs(gg - gb) < 0.01 && gg >= 0.84)
let (dr, dg, db) = rgb(playbackColor(from: cover(NSColor(srgbRed: 0, green: 0.2, blue: 0, alpha: 1))))
assert(dg >= 0.84 && dr < 0.1 && db < 0.1)
assert(playbackColor(from: cover(.clear)) == accent)
let colorApp = makeTestApp()
let blueTrack = track("Blue cover")
colorApp.artCache[colorApp.artworkKey(blueTrack)] = (blueCover, blue)
colorApp.media = blueTrack
colorApp.shape = .expanded
colorApp.syncActivities()
colorApp.loadArtwork(for: blueTrack)
colorApp.populate(colorApp.c, bn: nil, kind: .media)
colorApp.refreshSlots()
let colorEq = colorApp.slotItems[.media]!.detail as! EqView
assert(colorApp.c.bodyEq.color == blue && colorEq.color == blue)
let greenCover = cover(.green)
let green = playbackColor(from: greenCover)
let greenTrack = track("Green cover")
colorApp.artCache[colorApp.artworkKey(greenTrack)] = (greenCover, green)
colorApp.media = greenTrack
colorApp.loadArtwork(for: greenTrack)
colorApp.populate(colorApp.c, bn: nil, kind: .media)
colorApp.refreshSlots()
assert(colorApp.c.bodyEq.color == green && colorEq.color == green)
colorApp.media = nil
colorApp.populate(colorApp.c, bn: nil, kind: nil)
colorApp.refreshSlots()
print("Artwork colour extraction and both playback graph colour checks passed")

// A cover that is not there yet is asked for again, and the previous song's cover never stands in for it.
let coverApp = makeTestApp()
var coverAsks: [(NSImage?) -> Void] = []
coverApp.artworkSource = { _, done in coverAsks.append(done) }
func answerCover(_ index: Int, _ image: NSImage?) { coverAsks[index](image); RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
func playCover(_ m: Media) { coverApp.media = m; coverApp.loadArtwork(for: m) }
let firstCovered = track("First covered"), lateCovered = track("Late cover")
playCover(firstCovered)
answerCover(0, blueCover)
assert(coverApp.artwork === blueCover)
playCover(lateCovered)
assert(coverApp.artwork === blueCover && coverAsks.count == 2)          // kept while the new one is on its way
answerCover(1, nil)
assert(coverApp.artwork == nil && coverApp.artColor == accent)
playCover(lateCovered)                                                   // a poll right after the failure does not ask again
assert(coverAsks.count == 2)
for retry in 1...App.artworkRetryDelays.count {
    coverApp.artworkRetryAt = .distantPast; playCover(lateCovered)
    assert(coverAsks.count == 2 + retry)
    answerCover(1 + retry, nil)
}
coverApp.artworkRetryAt = .distantPast; playCover(lateCovered)           // the tries are used up
assert(coverAsks.count == 2 + App.artworkRetryDelays.count)
playCover(firstCovered)                                                  // cached: no new question
assert(coverApp.artwork === blueCover && coverAsks.count == 2 + App.artworkRetryDelays.count)
playCover(lateCovered)                                                   // played again: fresh tries
let lateAsk = coverAsks.count - 1
assert(lateAsk == 2 + App.artworkRetryDelays.count)
playCover(firstCovered)
answerCover(lateAsk, greenCover)                                         // a late answer for a song that has gone
assert(coverApp.artwork === blueCover)
playCover(lateCovered)
assert(coverApp.artwork === greenCover)                                  // ... was still kept for when it returns
coverApp.media = nil
let coverTile = ArtView(radius: 4)
do { let passing = cover(.red); coverTile.setImage(passing) }
coverTile.setImage(nil)
assert(coverTile.layer?.contents == nil)                                 // a released picture is still cleared away
let coverPNG = NSBitmapImageRep(data: blueCover.tiffRepresentation!)!.representation(using: .png, properties: [:])!
let coverAnswer = String(data: try! JSONSerialization.data(withJSONObject: ["title": "Song", "data": coverPNG.base64EncodedString()]), encoding: .utf8)!
assert(parseArtwork(coverAnswer, title: "Song") != nil)
assert(parseArtwork(coverAnswer, title: "Another song") == nil && parseArtwork("", title: "Song") == nil)
print("Cover retry, stale answer and player cover parsing checks passed")

// The lyrics panel grows to the right without shifting the music card or its controls.
let lyricsApp = makeTestApp()
var lyricMedia = track("가사 미리보기", artist: "NotchIsland", bundle: "com.apple.Music")
lyricMedia.elapsed = 6
lyricsApp.media = lyricMedia
lyricsApp.pinned = true; lyricsApp.locked = true
lyricsApp.selected = .media; lyricsApp.shape = .expanded
lyricsApp.syncActivities()
func timedLyricLine(start: Double, end: Double, text: String) -> LyricsLine {
    let tokens = text.split(separator: " ").map(String.init)
    let string = text as NSString
    var offset = 0
    let words = tokens.enumerated().map { index, token -> LyricsWord in
        let range = string.range(of: token, range: NSRange(location: offset, length: string.length - offset))
        offset = NSMaxRange(range)
        let duration = (end - start) / Double(tokens.count)
        return LyricsWord(start: start + Double(index) * duration, end: start + Double(index + 1) * duration, range: range)
    }
    return LyricsLine(start: start, end: end, text: text, words: words)
}
let lyricDocument = LyricsDocument(lines: [
    LyricsLine(start: 1, end: 5, text: "이전 가사가 여기에 표시됩니다"),
    timedLyricLine(start: 5, end: 9, text: "지금 재생 중인 가사를 함께 읽어요"),
    LyricsLine(start: 9, end: 13, text: "다음 가사를 기다려요")
], plainText: "Synthetic test lyrics")
lyricsApp.lyrics.accept(.document(lyricDocument), for: lyricsApp.lyricsTrack!, request: lyricsApp.lyrics.requestID)
lyricsApp.artwork = blueCover; lyricsApp.artColor = blue
func layoutLyricsApp() {
    let frame = lyricsApp.frame(for: .expanded)
    lyricsApp.panel.setFrame(frame, display: false)
    lyricsApp.view.frame = NSRect(origin: .zero, size: frame.size)
    lyricsApp.view.needsLayout = true
    lyricsApp.view.layoutSubtreeIfNeeded()
    lyricsApp.c.needsLayout = true
    lyricsApp.c.layoutSubtreeIfNeeded()
}
lyricsApp.refreshUI(); layoutLyricsApp()
let closedFrame = lyricsApp.frame(for: .expanded)
let closedArtwork = lyricsApp.c.art.frame
let closedProgress = lyricsApp.c.progress.frame
lyricsApp.lyricsTapped(); layoutLyricsApp()
let openFrame = lyricsApp.frame(for: .expanded)
assert(openFrame == closedFrame)                         // the island never changes size: the lyrics replace the card's content
let openPaneSize = lyricsApp.c.lyricsPane.frame.size
assert(lyricsApp.lyricsVisible && lyricsApp.locked && lyricsApp.c.lyricsB.image != nil)
assert(lyricsApp.c.lyricsPane.frame.maxX == lyricsApp.c.mediaCardWidth!)
assert(lyricsApp.c.lyricsPane.frame.minX > lyricsApp.c.art.frame.maxX) // the existing artwork column stays beside the lyrics
assert(lyricsApp.c.lyricsB.frame.width == 24 && lyricsApp.c.lyricsB.frame.maxX <= lyricsApp.c.mediaCardWidth!)
let rows = lyricsApp.c.lyricsPane.subviews.compactMap { $0 as? LyricRowView }.sorted { $0.lineIndex < $1.lineIndex }
assert(rows.count == 3)
// Rows are spaced by their own heights (each may wrap onto several lines): a fixed gap between the text blocks.
func lyricRowGap(_ upper: NSView, _ lower: NSView) -> CGFloat {
    (lower.frame.midY - upper.frame.midY) - (upper.frame.height + lower.frame.height - 48) / 2
}
assert(abs(lyricRowGap(rows[0], rows[1]) - lyricRowGap(rows[1], rows[2])) < 0.001)
assert(rows[1].wordProgress.contains(where: { $0 > 0 && $0 < 1 }))
lyricsApp.c.lyricsPane.advance(to: 7)
let heldPosition = lyricsApp.c.lyricsPane.position
lyricsApp.c.lyricsPane.advance(to: 7)
assert(heldPosition == lyricsApp.c.lyricsPane.position) // Paused timing does not drift.
lyricsApp.c.lyricsPane.advance(to: 6)
layoutLyricsApp()
let lyricPoint = lyricsApp.c.convert(NSPoint(x: lyricsApp.c.lyricsPane.frame.midX, y: lyricsApp.c.lyricsPane.frame.midY), to: lyricsApp.view.superview!)
assert(lyricsApp.view.hitTest(lyricPoint) === lyricsApp.c.lyricsPane)
let toggleCenter = NSPoint(x: lyricsApp.c.lyricsB.frame.midX, y: lyricsApp.c.lyricsB.frame.midY)
assert(lyricsApp.view.hitTest(lyricsApp.c.convert(toggleCenter, to: lyricsApp.view.superview!)) === lyricsApp.c.lyricsB)   // still toggles back
let reloadCentre = NSPoint(x: lyricsApp.c.lyricsPane.reloadButton.frame.midX, y: lyricsApp.c.lyricsPane.reloadButton.frame.midY)
assert(lyricsApp.c.lyricsPane.reloadButton.isHidden)                  // loaded lyrics: no reload button, and no clicks for it
assert(lyricsApp.view.hitTest(lyricsApp.c.lyricsPane.convert(reloadCentre, to: lyricsApp.view.superview!)) === lyricsApp.c.lyricsPane)
assert(lyricsApp.c.lyricsPane.reloadButton.frame.minX == 18)       // where the full-text button used to be
if let path = ProcessInfo.processInfo.environment["NI_LYRICS_PREVIEW_PATH"] {
    // Freeze cross-fades for an inspectable offscreen snapshot using synthetic text only.
    for element in lyricsApp.c.all { element.layer?.removeAllAnimations() }
    lyricsApp.c.art.alphaValue = 1; lyricsApp.c.titleL.alphaValue = 1; lyricsApp.c.artistL.alphaValue = 1
    lyricsApp.c.bodyEq.alphaValue = 1; lyricsApp.c.progress.alphaValue = 1
    lyricsApp.c.elapsedL.alphaValue = 1; lyricsApp.c.remainL.alphaValue = 1
    lyricsApp.c.lyricsB.alphaValue = 1
    lyricsApp.c.lyricsPane.alphaValue = 1
    lyricsApp.c.lyricsPane.layoutSubtreeIfNeeded()
    if let bitmap = lyricsApp.view.bitmapImageRepForCachingDisplay(in: lyricsApp.view.bounds) {
        lyricsApp.view.cacheDisplay(in: lyricsApp.view.bounds, to: bitmap)
        try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    }
    let resting = LyricsDocument(lines: [LyricsLine(start: 0, end: 1, text: "마지막으로 부른 문장"),
                                         LyricsLine(start: 10, end: 12, text: "이어서 부를 다음 문장")],
                                  plainText: "Synthetic preview", songwriters: ["테스트 작사가"])
    for (suffix, time) in [("waiting", 5.5), ("credits", 14.0)] {
        lyricsApp.c.lyricsPane.update(.document(resting), time: time, duration: 120)
        lyricsApp.c.lyricsPane.layoutSubtreeIfNeeded()
        if let bitmap = lyricsApp.view.bitmapImageRepForCachingDisplay(in: lyricsApp.view.bounds) {
            lyricsApp.view.cacheDisplay(in: lyricsApp.view.bounds, to: bitmap)
            let output = URL(fileURLWithPath: path).deletingPathExtension().path + "-" + suffix + ".png"
            try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
        }
    }
    for element in [lyricsApp.c.titleL, lyricsApp.c.artistL, lyricsApp.c.progress, lyricsApp.c.elapsedL, lyricsApp.c.remainL] as [NSView] {
        element.alphaValue = 0                 // as on the real lyrics view
    }
    for (suffix, state) in [("preparing", LyricsState.loading), ("notfetched", .notFetched), ("nolyrics", .noLyrics), ("cachegone", .cacheGone)] {
        lyricsApp.c.lyricsPane.update(state, time: 0)
        lyricsApp.c.lyricsPane.layoutSubtreeIfNeeded()
        if let bitmap = lyricsApp.view.bitmapImageRepForCachingDisplay(in: lyricsApp.view.bounds) {
            lyricsApp.view.cacheDisplay(in: lyricsApp.view.bounds, to: bitmap)
            let output = URL(fileURLWithPath: path).deletingPathExtension().path + "-" + suffix + ".png"
            try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
        }
    }
    lyricsApp.c.lyricsPane.update(.document(lyricDocument), time: 6, duration: 120)
}
var followingTrack = lyricMedia; followingTrack.title = "다음 곡"
lyricsApp.media = followingTrack
assert(lyricsApp.lyricsRequested && lyricsApp.lyrics.state == .idle)
lyricsApp.showBanner(.battery(title: "충전 중", level: 50, color: bannerGreen), feedback: false)
lyricsApp.refreshUI()
assert(!lyricsApp.lyricsVisible && lyricsApp.lyricsRequested)
lyricsApp.banner = nil; lyricsApp.bannerHideAt = nil
lyricsApp.refreshUI()
assert(lyricsApp.lyricsVisible)
lyricsApp.mainP.x.jump(openFrame.minX); lyricsApp.mainP.h.jump(openFrame.height)
lyricsApp.mainP.w.jump(openFrame.width); lyricsApp.mainP.active = true; lyricsApp.mainP.visible = true
lyricsApp.lyricsTapped()
assert(!lyricsApp.lyricsRequested && lyricsApp.locked)
assert(lyricsApp.mainP.w.cur == closedFrame.width && !lyricsApp.c.lyricsVisible)
lyricsApp.media = track(bundle: "test.otherplayer")
lyricsApp.refreshUI()
assert(!lyricsApp.c.lyricsB.isEnabled && lyricsApp.lyricsTrack == nil)
lyricsApp.media = track(bundle: "com.spotify.client")      // Spotify: lyrics from LRCLIB
lyricsApp.refreshUI()
assert(lyricsApp.c.lyricsB.isEnabled && lyricsApp.lyricsTrack?.player == "com.spotify.client")
lyricsApp.media = nil
lyricsApp.refreshUI()
print("Lyrics expansion, controls, hit testing, transient banners and player switching checks passed")

// Without lyrics the pane says why, and offers to fetch them only where that can help.
let noticePanel = LyricsPanelView(frame: NSRect(origin: .zero, size: openPaneSize))
let noticeHost = NSView(frame: noticePanel.frame); noticeHost.addSubview(noticePanel)
var paneRequests = 0
noticePanel.onRequest = { paneRequests += 1 }
var noticeTitles = Set<String>()
for (state, offers) in [(LyricsState.loading, false), (.notFetched, true), (.noLyrics, false), (.cacheGone, false), (.failed, false)] {
    noticePanel.update(state, time: 0); noticePanel.layoutSubtreeIfNeeded()
    assert(noticePanel.notice == LyricsPanelView.notice(for: state) && noticePanel.requestButton.isHidden == !offers)
    noticeTitles.insert(noticePanel.notice!.title)
    assert(!noticePanel.reloadButton.isHidden && noticePanel.layer?.mask == nil)
    let shownLabels = noticePanel.subviews.compactMap { $0 as? NSTextField }.filter { !$0.isHidden && !$0.stringValue.isEmpty }
    assert(shownLabels.count == 2)
    for label in shownLabels {       // whole, below the strip kept for the buttons
        assert(label.cell!.cellSize.width <= label.frame.width && label.frame.minY >= 22 && label.frame.maxY <= noticePanel.bounds.height)
    }
}
assert(noticeTitles.count == 5)       // every reason reads differently
noticePanel.update(.notFetched, time: 0); noticePanel.layoutSubtreeIfNeeded()
let fetchButton = noticePanel.requestButton
assert(fetchButton.frame.maxY <= noticePanel.bounds.height)
assert(noticePanel.hitTest(noticePanel.convert(NSPoint(x: fetchButton.frame.midX, y: fetchButton.frame.midY), to: noticeHost)) === fetchButton)
fetchButton.performClick(nil)
assert(paneRequests == 1)
noticePanel.update(.document(lyricDocument), time: 6)
assert(noticePanel.notice == nil && noticePanel.requestButton.isHidden)
assert(noticePanel.reloadButton.isHidden)
noticePanel.layoutSubtreeIfNeeded()
let fades = (noticePanel.layer!.mask as! CAGradientLayer).locations!.map(\.doubleValue)
let fadeShare = Double(LyricsPanelView.fadeHeight / noticePanel.bounds.height)
assert(zip(fades, [0, fadeShare, 1 - fadeShare, 1]).allSatisfy { abs($0 - $1) < 0.001 })    // the same fade at both ends
noticePanel.update(.failed, time: 0)
assert(!noticePanel.reloadButton.isHidden && noticePanel.layer?.mask == nil)
noticePanel.update(.document(lyricDocument), time: 6)

// "가사 불러오기" asks Music and waits for the lyrics; an answer for a song that has gone is ignored.
struct NothingCached: LyricsProviding { func lookup(_ track: LyricsTrack) -> LyricsState { .notFetched } }
let fetchApp = makeTestApp()
fetchApp.lyrics = LyricsController(provider: NothingCached())
var fetchAnswers: [(MusicLyricsRequest.Outcome) -> Void] = []
fetchApp.musicLyricsRequest = { fetchAnswers.append($0) }
fetchApp.media = track(bundle: "test.otherplayer")
fetchApp.fetchLyricsTapped()
assert(fetchAnswers.isEmpty)          // only Apple Music can be asked
fetchApp.media = track(bundle: "com.spotify.client")
fetchApp.fetchLyricsTapped()
assert(fetchAnswers.isEmpty)          // Spotify's lyrics come from LRCLIB: there is no Music cache to fill
fetchApp.media = track("Fetch me", bundle: "com.apple.Music")
fetchApp.fetchLyricsTapped()
assert(fetchAnswers.count == 1 && fetchApp.lyrics.state == .loading)
RunLoop.main.run(until: Date().addingTimeInterval(0.1))
assert(fetchApp.lyrics.state == .loading)      // still on their way: "nothing yet" is not reported
fetchAnswers[0](.requested)
assert(fetchApp.lyrics.state == .loading)
fetchApp.media = track("Next one", bundle: "com.apple.Music")
fetchAnswers[0](.unavailable)         // for the previous song: Music is not brought forward over it
assert(fetchApp.lyrics.state == .idle)
fetchApp.media = nil
print("Lyrics reasons, the fetch button and the request flow checks passed")

// No-gap line changes keep moving through repeated layout passes, with a hard speed ceiling.
let continuousPanel = LyricsPanelView(frame: NSRect(x: 0, y: 0, width: 300, height: 112))
let continuousLyrics = LyricsDocument(lines: [LyricsLine(start: 0, end: 1, text: "First"), LyricsLine(start: 1, end: 2, text: "Second")], plainText: "First Second")
continuousPanel.update(.document(continuousLyrics), time: 0.8, frameTime: 100)
continuousPanel.advance(to: 0.91, frameTime: 100.01)
let firstStep = continuousPanel.position
assert(firstStep > 0 && firstStep < 1)
continuousPanel.layout()
continuousPanel.advance(to: 0.92, frameTime: 100.02)
assert(continuousPanel.position > firstStep && continuousPanel.position - firstStep <= 0.03 + 0.00001)
let waitingDocument = LyricsDocument(lines: [LyricsLine(start: 0, end: 1, text: "Previous"), LyricsLine(start: 10, end: 12, text: "Upcoming")], plainText: "Previous Upcoming", songwriters: ["Fixture Writer"])
continuousPanel.update(.document(waitingDocument), time: 3, frameTime: 101)
assert(continuousPanel.subviews.contains { $0 is LyricsWaitView })
let restingPosition = continuousPanel.position
continuousPanel.advance(to: 4, frameTime: 101.01)
assert(continuousPanel.position == restingPosition)
continuousPanel.advance(to: 13, frameTime: 102)
let credit = continuousPanel.subviews.compactMap { $0 as? LyricsCreditsView }.first!
assert(credit.label.stringValue == "작사: Fixture Writer")
credit.needsLayout = true; credit.layoutSubtreeIfNeeded()
assert(abs(credit.label.frame.midY - credit.bounds.midY) < 0.001)
let precedingLyric = continuousPanel.subviews.compactMap { $0 as? LyricRowView }.max { $0.lineIndex < $1.lineIndex }!
assert(credit.frame.midY - precedingLyric.frame.midY >= continuousPanel.rowSpacing + 9)

// Raster checks cover the actual drawing path, not just the scale/timing model.
func renderLift(_ time: Double) -> NSBitmapImageRep {
    let row = LyricRowView(frame: NSRect(x: 0, y: 0, width: 180, height: 44))
    row.configure(LyricsLine(start: 0, end: 1, text: "MMMM", words: [LyricsWord(start: 0, end: 1, range: NSRange(location: 0, length: 4))]), maximumLines: 1)
    row.advance(to: time, emphasis: 1)
    let frame = row.frame
    row.layoutSubtreeIfNeeded()
    let bitmap = row.bitmapImageRepForCachingDisplay(in: row.bounds)!
    row.cacheDisplay(in: row.bounds, to: bitmap)
    assert(row.frame == frame)
    if let path = ProcessInfo.processInfo.environment["NI_LYRICS_PREVIEW_PATH"] {
        let output = URL(fileURLWithPath: path).deletingPathExtension().path + "-word-" + String(time) + ".png"
        try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
    }
    return bitmap
}
func pixelLight(_ bitmap: NSBitmapImageRep, _ x: Int, _ y: Int) -> Double {
    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return 0 }
    return Double(max(color.redComponent, color.greenComponent, color.blueComponent) * color.alphaComponent)
}
func inkBounds(_ bitmap: NSBitmapImageRep) -> NSRect {
    var minX = bitmap.pixelsWide, minY = bitmap.pixelsHigh, maxX = 0, maxY = 0
    for y in 0..<bitmap.pixelsHigh {
        for x in 0..<bitmap.pixelsWide where pixelLight(bitmap, x, y) > 0.04 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        }
    }
    return NSRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
}
let readingWord = renderLift(0.5)
let finishedWord = renderLift(1)
let unreadWord = renderLift(0)
let readingBounds = inkBounds(readingWord), finishedBounds = inkBounds(finishedWord), unreadBounds = inkBounds(unreadWord)
assert(abs(finishedBounds.width - unreadBounds.width) <= 2) // Same font size and glyph advances.
if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { assert(finishedBounds.minY < unreadBounds.minY) }
var brightSide = 0.0, dimSide = 0.0, intermediatePixels = 0
for y in Int(readingBounds.minY)..<Int(readingBounds.maxY) {
    for x in Int(readingBounds.minX)..<Int(readingBounds.maxX) {
        let light = pixelLight(readingWord, x, y)
        if CGFloat(x) < readingBounds.minX + readingBounds.width / 4 { brightSide = max(brightSide, light) }
        if CGFloat(x) > readingBounds.maxX - readingBounds.width / 4 { dimSide = max(dimSide, light) }
        if light > 0.45 && light < 0.85 { intermediatePixels += 1 }
    }
}
assert(brightSide > dimSide + 0.2 && intermediatePixels > 10)
func renderRigidCharacter(_ time: Double) -> NSBitmapImageRep {
    let row = LyricRowView(frame: NSRect(x: 0, y: 0, width: 80, height: 44))
    row.configure(LyricsLine(start: 0, end: 1, text: "명", words: [LyricsWord(start: 0, end: 1, range: NSRange(location: 0, length: 1))]), maximumLines: 1)
    row.advance(to: time, emphasis: 1)
    let bitmap = row.bitmapImageRepForCachingDisplay(in: row.bounds)!
    row.cacheDisplay(in: row.bounds, to: bitmap)
    return bitmap
}
// The cloud-like lift also changes with time: compare the partial reveal (rising) with a completed one at the same lift (falling).
let referenceWord = LyricsWord(start: 0, end: 1, range: NSRange(location: 0, length: 1))
let partialLift = referenceWord.lift(at: 0.5, emphasis: 1, reduceMotion: false)
var fallLow = 0.9, fallHigh = 1 + LyricsWord.maximumLiftSpan
for _ in 0..<60 {
    let mid = (fallLow + fallHigh) / 2
    if referenceWord.lift(at: mid, emphasis: 1, reduceMotion: false) > partialLift { fallLow = mid } else { fallHigh = mid }
}
let partialCharacter = renderRigidCharacter(0.5), completedCharacter = renderRigidCharacter((fallLow + fallHigh) / 2)
var shapeDifference = 0.0, shapeSamples = 0
for x in 0..<partialCharacter.pixelsWide {
    let peakA = (0..<partialCharacter.pixelsHigh).map { pixelLight(partialCharacter, x, $0) }.max() ?? 0
    let peakB = (0..<completedCharacter.pixelsHigh).map { pixelLight(completedCharacter, x, $0) }.max() ?? 0
    guard peakA > 0.05, peakB > 0.05 else { continue }
    for y in 0..<partialCharacter.pixelsHigh {
        shapeDifference += abs(pixelLight(partialCharacter, x, y) / peakA - pixelLight(completedCharacter, x, y) / peakB)
        shapeSamples += 1
    }
}
assert(shapeSamples > 0 && shapeDifference / Double(shapeSamples) < 0.035) // Gradient changes colour, never part of a character's geometry.
let staggered = LyricRowView(frame: NSRect(x: 0, y: 0, width: 180, height: 44))
staggered.configure(LyricsLine(start: 0, end: 1, text: "가나다라", words: [LyricsWord(start: 0, end: 1, range: NSRange(location: 0, length: 4))]), maximumLines: 1)
staggered.advance(to: 0.15, emphasis: 1)
if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
    let lifts = staggered.characterLifts
    assert(lifts[0] > 0 && lifts[1] > 0 && lifts[1] < lifts[0] && lifts[2] < lifts[1]) // followers are pulled along, fading out
}
print("Composed-character stagger, rigid glyph geometry, fixed font size and gradient checks passed")
print("Continuous scroll speed, long-rest countdown and songwriter credit checks passed")

if ProcessInfo.processInfo.environment["NI_LYRICS_INTEGRATION"] == "1" {
    let realProvider = AppleMusicLyricsProvider()
    let cacheFiles = realProvider.root.appendingPathComponent("fsCachedData")
    var checkedIDs = Set<String>()
    var cachedDocuments = 0
    var timedWords = 0
    for file in (try? FileManager.default.contentsOfDirectory(at: cacheFiles, includingPropertiesForKeys: [.fileSizeKey])) ?? [] {
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 8 * 1024 * 1024,
              let data = try? Data(contentsOf: file, options: .mappedIfSafe),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let songs = json["data"] as? [[String: Any]] else { continue }
        for song in songs {
            guard let id = song["id"] as? String, checkedIDs.insert(id).inserted,
                  let attr = song["attributes"] as? [String: Any],
                  let title = attr["name"] as? String, let artist = attr["artistName"] as? String,
                  let relationships = song["relationships"] as? [String: Any], relationships["syllable-lyrics"] != nil else { continue }
            let query = LyricsTrack(title: title, artist: artist, album: attr["albumName"] as? String ?? "",
                                    duration: Int((attr["durationInMillis"] as? NSNumber)?.doubleValue ?? 0) / 1000, catalogID: id)
            if case .document(let doc) = realProvider.lookup(query), !doc.lines.isEmpty {
                cachedDocuments += 1; timedWords += doc.lines.reduce(0) { $0 + $1.words.count }
            }
        }
    }
    print("Real Apple Music cache integration: timed documents loaded:", cachedDocuments, "timed words/spans:", timedWords)
    assert(cachedDocuments > 0 && timedWords > 0)
    if case .media(let nowPlaying) = queryNowPlaying(), nowPlaying.bundleID == "com.apple.Music" {
        let query = LyricsTrack(title: nowPlaying.title, artist: nowPlaying.artist, album: nowPlaying.album,
                                duration: Int(nowPlaying.duration.rounded()), catalogID: nowPlaying.storeID)
        switch realProvider.lookup(query) {
        case .document(let doc): print("Current Apple Music song: cached lyrics loaded; timed lines:", doc.lines.count)
        case .notFetched: print("Current Apple Music song: no matching cached lyrics yet")
        default: print("Current Apple Music song: no lyrics, or the cache cannot be read")
        }
    }
}

// Lock, dismissal, play-tap and symbol regressions.
let lockApp = makeTestApp()
lockApp.pinned = true; lockApp.locked = true
assert(!lockApp.dismissIsland() && lockApp.pinned)                 // a locked island refuses every dismiss path
lockApp.locked = false
assert(lockApp.dismissIsland() && !lockApp.pinned)
lockApp.locked = true; lockApp.pinned = false
_ = lockApp.desiredShape()
assert(!lockApp.locked)                                            // the lock never outlives the pin
lockApp.playTapGeneration = 2
lockApp.playHoldUntil = Date().addingTimeInterval(5)
lockApp.confirmPlayState(true, retry: true, generation: 1)         // a stale confirmation neither queries nor touches the hold
assert(lockApp.playHoldUntil > Date())
let baseWidth = lockApp.expandedSize().w
_ = lockApp.frame(for: .expanded)
assert(lockApp.expandedSize().w == baseWidth && baseWidth == expandedCardWidth)   // frame(for:) has no side effects
let symbolButton = makeSymbolButton("play.fill", 30, .white)
setSymbol(symbolButton, "pause.fill", 30)
let firstImage = symbolButton.image
setSymbol(symbolButton, "pause.fill", 30)
assert(symbolButton.image === firstImage && symbolButton.identifier == nil)   // cached, and the identifier stays free
symbolButton.image = NSImage(size: NSSize(width: 4, height: 4))
setSymbol(symbolButton, "pause.fill", 30)
assert(symbolButton.image !== firstImage && symbolButton.image?.size != NSSize(width: 4, height: 4))   // an outside change is restored
print("Lock, dismissal, stale play-tap and symbol cache checks passed")

// Lyrics that are not fully timed are a still list from the top: every line reachable by scrolling, nothing follows.
func panelRows(_ panel: LyricsPanelView) -> [LyricRowView] {
    panel.subviews.compactMap { $0 as? LyricRowView }.sorted { $0.lineIndex < $1.lineIndex }
}
func panelRow(_ panel: LyricsPanelView, _ index: Int) -> LyricRowView? { panelRows(panel).first { $0.lineIndex == index } }
/// The part of a lyric row its words take (the frame carries 12pt above and below for the lift).
func wordsRect(_ row: LyricRowView) -> NSRect { row.frame.insetBy(dx: 0, dy: 12) }
let readerPanel = LyricsPanelView(frame: NSRect(x: 0, y: 0, width: 260, height: 112))
let readerHost = Flip(frame: readerPanel.frame)
readerHost.addSubview(readerPanel)
let fullReaderText = (1...30).map { "가사 전문 줄 \($0)" }.joined(separator: "\n")
readerPanel.update(.document(LyricsDocument(lines: [], plainText: fullReaderText, trailingPlainLines: [1])), time: 0)
readerPanel.layoutSubtreeIfNeeded()
assert(!readerPanel.needsAdvance(at: 0) && !readerPanel.needsAdvance(at: 30) && !readerPanel.browsing)
assert(panelRows(readerPanel).count < 12 && panelRows(readerPanel).first!.lineIndex == 0)     // only rows near what is seen
assert(abs(wordsRect(panelRow(readerPanel, 0)!).minY - 30) < 0.5)                              // clear of the fade and the toggle
assert(panelRows(readerPanel).allSatisfy { abs($0.alphaValue - 1) < 0.001 && $0.wordProgress.isEmpty })
assert(readerPanel.subviews.allSatisfy { !($0 is LyricsWaitView || $0 is LyricsCreditsView || $0 is NSScrollView) })
readerPanel.scroll(by: 100_000, at: 10)
assert(abs(wordsRect(panelRow(readerPanel, 29)!).maxY - 92) < 0.5)                             // the last line, clear of the fade
readerPanel.advance(to: 50, frameTime: 100)                                                    // long after: still where it was put
assert(abs(wordsRect(panelRow(readerPanel, 29)!).maxY - 92) < 0.5 && !readerPanel.needsAdvance(at: 50))
readerPanel.scroll(by: -100_000, at: 101)
assert(abs(wordsRect(panelRow(readerPanel, 0)!).minY - 30) < 0.5)
let buttonPoint = NSPoint(x: readerPanel.reloadButton.frame.midX, y: readerPanel.reloadButton.frame.midY)
assert(readerPanel.reloadButton.isHidden && readerPanel.hitTest(buttonPoint) === readerPanel)
readerPanel.update(.notFetched, time: 0)
readerPanel.layoutSubtreeIfNeeded()
assert(!readerPanel.reloadButton.isHidden && readerPanel.hitTest(buttonPoint) === readerPanel.reloadButton)
var reloadCount = 0
readerPanel.onReload = { reloadCount += 1 }
readerPanel.reloadButton.performClick(nil)
assert(reloadCount == 1)
readerPanel.update(.document(LyricsDocument(lines: continuousLyrics.lines, plainText: "First\nSecond\nUntimed", hasUntimedLines: true)), time: 0)
assert(readerPanel.reloadButton.isHidden && !readerPanel.needsAdvance(at: 1))
assert(panelRows(readerPanel).count == 3)
assert(panelRows(readerPanel).allSatisfy { $0.wordProgress.isEmpty })
readerPanel.scroll(by: 50, at: 102)                                                            // only as far as its end needs
assert(abs(wordsRect(panelRow(readerPanel, 2)!).maxY - 92) < 0.5)
readerPanel.update(.document(LyricsDocument(lines: [], plainText: "One\nTwo")), time: 0)
readerPanel.scroll(by: 50, at: 103)                                                            // a list that fits does not move
assert(abs(wordsRect(panelRow(readerPanel, 0)!).minY - 30) < 0.5)

// Every wrapped page is retained, including the final characters, and seeks can go backwards.
let pagedRow = LyricRowView(frame: NSRect(x: 0, y: 0, width: 100, height: 44))
let pagedText = "긴 가사가 여러 줄로 이어져도 마지막 문장까지 모두 볼 수 있어야 합니다"
pagedRow.configure(timedLyricLine(start: 0, end: 20, text: pagedText), maximumLines: 2)
func renderPagedRow(at time: Double) -> NSBitmapImageRep {
    pagedRow.advance(to: time, emphasis: 1)
    let bitmap = pagedRow.bitmapImageRepForCachingDisplay(in: pagedRow.bounds)!
    pagedRow.cacheDisplay(in: pagedRow.bounds, to: bitmap)
    return bitmap
}
let pageFirst = renderPagedRow(at: 0)
assert(pagedRow.pageOffsets.count > 1)
let finalPageStart = pagedRow.pageOffsets.last!.start
assert(pagedRow.pageOffset(at: finalPageStart, reduceMotion: false) == pagedRow.pageOffsets.last!.offset)
let pageLast = renderPagedRow(at: 20)
assert(inkBounds(pageLast).width > 1 && inkBounds(pageLast).height <= 44 * 2)
assert(pageFirst.representation(using: .png, properties: [:]) != pageLast.representation(using: .png, properties: [:]))
_ = renderPagedRow(at: 0)
assert(pagedRow.pageOffset(at: 0, reduceMotion: false) == 0)
print("Untimed list scrolling, reload button and long-line paging checks passed")

// Long lyrics wrap onto as many lines as the band holds and show all of them at once, without paging.
let multiPanel = LyricsPanelView(frame: NSRect(x: 0, y: 0, width: 230, height: 112))
let multiCapacity = multiPanel.lineCapacity
assert(multiCapacity >= 3)                                    // 3 lines at least must fit the real pane height (112)
print("Lyric line capacity at pane height 112:", multiCapacity, "line height:", LyricRowView.lineHeight)
let multiLongText = "긴 가사가 여러 줄로 이어져도 마지막 문장까지 모두 한꺼번에 볼 수 있어야 합니다 정말로"
let multiShortText = "짧은 줄"
let multiHugeText = Array(repeating: multiLongText, count: 4).joined(separator: " ")
let multiDocument = LyricsDocument(lines: [timedLyricLine(start: 0, end: 4, text: multiShortText),
                                           timedLyricLine(start: 4, end: 12, text: multiLongText),
                                           timedLyricLine(start: 12, end: 16, text: multiShortText),
                                           timedLyricLine(start: 16, end: 40, text: multiHugeText)], plainText: "multi")
multiPanel.update(.document(multiDocument), time: 6, frameTime: 500)
func multiRow(_ index: Int) -> LyricRowView? { multiPanel.subviews.compactMap { $0 as? LyricRowView }.first { $0.lineIndex == index } }
multiPanel.advance(to: 6, frameTime: 500.01)                  // rows get their frame in the first pass and shape in the next
let multiActive = multiRow(1)!
let multiLines = multiActive.visibleLineCount(forWidth: multiActive.bounds.width)
assert(multiLines >= 3 && multiLines <= multiCapacity)       // 3+ lines shown together
assert(multiActive.pageOffsets.count == 1)                    // ... with no paging
assert(abs(multiActive.frame.height - (CGFloat(multiLines) * LyricRowView.lineHeight + 24)) < 0.001)
assert(multiActive.frame.height > multiRow(0)!.frame.height)  // rows grow with their line count
// The active row is centred in the pane; stacking uses the cumulative heights.
assert(abs(multiActive.frame.midY - multiPanel.bounds.height / 2) < 0.5)
assert(multiRow(2)!.frame.minY >= multiActive.frame.midY + multiActive.frame.height / 2 - 12)
// Every character of the active row is drawn (no clipping of a later page): ink spans the full block height.
let multiBitmap = multiActive.bitmapImageRepForCachingDisplay(in: multiActive.bounds)!
multiActive.advance(to: 12, emphasis: 1)
multiActive.cacheDisplay(in: multiActive.bounds, to: multiBitmap)
assert(inkBounds(multiBitmap).height > CGFloat(multiLines - 1) * LyricRowView.lineHeight)
// A fractional position stays continuous while rows differ in height.
var lastMid = multiRow(1)!.frame.midY
for step in 1...40 {
    multiPanel.advance(to: 6 + Double(step) * 0.2, frameTime: 500 + Double(step) / 60)
    let mid = multiRow(1)?.frame.midY ?? lastMid
    assert(abs(mid - lastMid) < 12)
    lastMid = mid
}
// Only a lyric taller than the band falls back to paging, by `capacity` lines per page.
multiPanel.update(.document(multiDocument), time: 20, frameTime: 600)
let hugeRow = multiRow(3)!
multiPanel.advance(to: 20, frameTime: 600.02)
assert(hugeRow.visibleLineCount(forWidth: hugeRow.bounds.width) == multiCapacity && hugeRow.pageOffsets.count > 1)
// Width changes re-wrap once: the same width reuses the shaping cache, a new width recomputes line counts.
let widthRow = LyricRowView(frame: NSRect(x: 0, y: 0, width: 110, height: 44))
widthRow.configure(timedLyricLine(start: 0, end: 4, text: multiLongText), maximumLines: 8)
let narrowLines = widthRow.visibleLineCount(forWidth: 110), narrowAgain = widthRow.visibleLineCount(forWidth: 110)
assert(narrowLines == narrowAgain && widthRow.visibleLineCount(forWidth: 400) < narrowLines)
print("Multi-line lyric layout (variable height, no paging within capacity, paging fallback beyond it) checks passed")

if let path = ProcessInfo.processInfo.environment["NI_LYRICS_PREVIEW_PATH"] {
    func savePanel(_ panel: NSView, suffix: String) {
        panel.layoutSubtreeIfNeeded()
        let bitmap = panel.bitmapImageRepForCachingDisplay(in: panel.bounds)!
        panel.cacheDisplay(in: panel.bounds, to: bitmap)
        let output = URL(fileURLWithPath: path).deletingPathExtension().path + suffix + ".png"
        try! bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
    }
    savePanel(readerPanel, suffix: "-reader")
    readerPanel.update(.document(continuousLyrics), time: 1.2)
    savePanel(readerPanel, suffix: "-panel")
    savePanel(pagedRow, suffix: "-long-first")
    pagedRow.advance(to: 20, emphasis: 1)
    savePanel(pagedRow, suffix: "-long-last")
}

// Frozen playback must hold highlighting, release lift/swell, finish scrolling and stop requesting frames.
let pausePanel = LyricsPanelView(frame: NSRect(x: 0, y: 0, width: 300, height: 112))
let pauseDocument = LyricsDocument(lines: [timedLyricLine(start: 0, end: 4, text: "가 나 다 라"),
                                         timedLyricLine(start: 4, end: 8, text: "마 바 사 아")], plainText: "Pause fixture")
pausePanel.update(.document(pauseDocument), time: 0.8, frameTime: 100)
let pauseRow = pausePanel.subviews.compactMap { $0 as? LyricRowView }.first { $0.lineIndex == 0 }!
let frozenProgress = pauseRow.wordProgress
let initialLift = pauseRow.characterLifts.reduce(0, +)
let initialScale = pauseRow.characterScales.max()!
assert(initialLift > 0 && initialScale > 1)
assert(pausePanel.needsAdvance(at: 0.8, playing: false))
pausePanel.advance(to: 0.8, frameTime: 100.01, playing: false)
let pauseStartLift = pauseRow.characterLifts.reduce(0, +)
assert(abs(pauseStartLift - initialLift) < 0.00001)
for frame in 1...30 {
    pausePanel.advance(to: 0.8, frameTime: 100.01 + Double(frame) / 60, playing: false)
    assert(pauseRow.wordProgress == frozenProgress)
}
assert(pauseRow.characterLifts.reduce(0, +) < initialLift)
assert(pauseRow.characterScales.max()! < initialScale)
for frame in 31...180 { pausePanel.advance(to: 0.8, frameTime: 100.01 + Double(frame) / 60, playing: false) }
assert(pauseRow.characterLifts.allSatisfy { $0 == 0 })
assert(pauseRow.characterScales.allSatisfy { $0 == 1 })
assert(pausePanel.settled && !pausePanel.needsAdvance(at: 0.8, playing: false))
pausePanel.advance(to: 0.8, frameTime: 104, playing: true)
assert(pauseRow.characterLifts.allSatisfy { $0 == 0 })
pausePanel.advance(to: 0.85, frameTime: 104.1, playing: true)
assert(pauseRow.characterLifts.contains { $0 > 0 })
assert(pauseRow.wordProgress != frozenProgress)
// A line change interrupted by pause must still finish its presentation scroll.
pausePanel.advance(to: 3.89, frameTime: 105, playing: true)
pausePanel.advance(to: 3.91, frameTime: 105.01, playing: true)
let interruptedPosition = pausePanel.position
pausePanel.advance(to: 3.91, frameTime: 105.02, playing: false)
for frame in 1...240 { pausePanel.advance(to: 3.91, frameTime: 105.02 + Double(frame) / 60, playing: false) }
assert(pausePanel.position > interruptedPosition && pausePanel.position == 1 && pausePanel.settled)
// Backward seeks reset stale paused motion, and paused-open panels start at rest.
pausePanel.advance(to: 0.5, frameTime: 110, playing: false)
assert(pausePanel.position == 0 && pausePanel.settled)
let pausedOpen = LyricsPanelView(frame: pausePanel.frame)
pausedOpen.update(.document(pauseDocument), time: 0.8, playing: false, frameTime: 200)
assert(pausedOpen.subviews.compactMap { $0 as? LyricRowView }.allSatisfy { $0.characterLifts.allSatisfy { $0 == 0 } })
print("Paused lyrics release, frozen highlights, gentle resume and finite scroll settling checks passed")

// Finish a partially turned long-line page during pause, and do not rewind it on resume.
let pagePauseRow = LyricRowView(frame: NSRect(x: 0, y: 0, width: 100, height: 44))
pagePauseRow.configure(timedLyricLine(start: 0, end: 20, text: pagedText), maximumLines: 2)
pagePauseRow.advance(to: 0, emphasis: 1, frameTime: 300)
let nextPage = pagePauseRow.pageOffsets[1]
let pagePauseTime = nextPage.start - 0.1
pagePauseRow.advance(to: pagePauseTime, emphasis: 1, frameTime: 301, resetMotion: true)
let partialPage = pagePauseRow.displayedPageOffset
assert(partialPage > 0 && partialPage < Double(nextPage.offset))
pagePauseRow.advance(to: pagePauseTime, emphasis: 1, playing: false, frameTime: 301.01)
for frame in 1...240 { pagePauseRow.advance(to: pagePauseTime, emphasis: 1, playing: false, frameTime: 301.01 + Double(frame) / 60) }
assert(pagePauseRow.pageSettled && pagePauseRow.displayedPageOffset == Double(nextPage.offset))
pagePauseRow.advance(to: pagePauseTime, emphasis: 1, playing: true, frameTime: 306)
pagePauseRow.advance(to: pagePauseTime + 0.05, emphasis: 1, playing: true, frameTime: 306.05)
assert(pagePauseRow.displayedPageOffset == Double(nextPage.offset))
pagePauseRow.advance(to: 0, emphasis: 1, playing: false, frameTime: 307, resetMotion: true)
assert(pagePauseRow.displayedPageOffset == 0)
print("Paused long-line page completion and forward-only resume checks passed")

// The second voice of a duet reads from the right edge, wrapped lines included.
let wrappedVoice = "두 번째 가수가 길게 이어 부르는 줄은 여러 줄로 접혀도 가장자리에 맞춰집니다"
for trailing in [false, true] {
    var line = timedLyricLine(start: 0, end: 4, text: wrappedVoice)
    line.trailing = trailing
    let wrappedCount = LyricRowView.lineCount(of: wrappedVoice, width: 180)
    assert(wrappedCount >= 3)
    let row = LyricRowView(frame: NSRect(x: 0, y: 0, width: 180, height: CGFloat(wrappedCount) * LyricRowView.lineHeight + 24))
    row.configure(line, maximumLines: 8)
    row.advance(to: 0, emphasis: 1)
    let bitmap = row.bitmapImageRepForCachingDisplay(in: row.bounds)!
    row.cacheDisplay(in: row.bounds, to: bitmap)
    let scale = CGFloat(bitmap.pixelsWide) / row.bounds.width
    for index in 0..<wrappedCount {                        // every wrapped line touches its own edge
        let band = Int((12 + (CGFloat(index) + 0.2) * LyricRowView.lineHeight) * scale)..<Int((12 + (CGFloat(index) + 0.8) * LyricRowView.lineHeight) * scale)
        let lit = (0..<bitmap.pixelsWide).filter { x in band.contains { pixelLight(bitmap, x, $0) > 0.04 } }
        if trailing { assert(CGFloat(lit.max()!) / scale > 180 - 9) }
        else { assert(CGFloat(lit.min()!) / scale < 9) }
    }
}
print("Right-aligned duet voice checks passed")

// A long line breaks at spaces into lines of similar length, never leaving a scrap on the last one.
for sentence in ["오늘 밤에는 길게 이어지는 가사 한 줄이 고르게 나뉘는지 확인해 봅니다",
                 "this made up sentence is long enough to need a second line of its own"] {
    let pieces = LyricRowView.wrappedLines(of: sentence, width: 188)
    assert(pieces.count >= 2 && pieces.count == LyricRowView.lineCount(of: sentence, width: 188) && pieces.joined() == sentence)
    assert(pieces.dropLast().allSatisfy { $0.hasSuffix(" ") })              // only at spaces
    let inked = pieces.map { ($0.trimmingCharacters(in: .whitespaces) as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 16, weight: .semibold)]).width }
    assert(inked.max()! <= 182.5 && inked.min()! > inked.max()! * 0.6)
}
// Writing from right to left still starts at the right edge; other writing at the left.
func wrapStart(_ text: String) -> CGFloat {
    let string = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 16, weight: .semibold)])
    return LyricsWrap.lines(string, width: 188, lineHeight: LyricRowView.lineHeight)!.origins[0].x
}
assert(wrapStart("שלום") > 120 && wrapStart("مرحبا") > 120 && wrapStart("안녕") == 0 && wrapStart("(hello)") == 0)
print("Balanced wrapping at spaces checks passed")

// A line passing under the button over the corner fades out before it: nothing is drawn where the button sits.
let cornerPanel = LyricsPanelView(frame: NSRect(x: 0, y: 0, width: 230, height: 112))
cornerPanel.cornerButton = NSRect(x: 190, y: -2, width: 24, height: 28)
var longRight = timedLyricLine(start: 0, end: 2, text: "오른쪽 끝까지 꽉 차는 줄")
longRight.trailing = true
cornerPanel.update(.document(LyricsDocument(lines: [longRight, timedLyricLine(start: 2, end: 6, text: "다음")], plainText: "corner")),
                   time: 3, frameTime: 600)
cornerPanel.layoutSubtreeIfNeeded()
let cornerBitmap = cornerPanel.bitmapImageRepForCachingDisplay(in: cornerPanel.bounds)!
cornerPanel.cacheDisplay(in: cornerPanel.bounds, to: cornerBitmap)
func lit(_ xs: Range<CGFloat>, _ ys: Range<CGFloat>) -> Bool {
    let scale = CGFloat(cornerBitmap.pixelsWide) / cornerPanel.bounds.width
    return (Int(xs.lowerBound * scale)..<Int(xs.upperBound * scale)).contains { x in
        (Int(ys.lowerBound * scale)..<Int(ys.upperBound * scale)).contains { pixelLight(cornerBitmap, x, $0) > 0.04 }
    }
}
assert(lit(100..<170, 6..<26))              // the line is there, up beside the corner
assert(!lit(190..<230, 0..<20))             // but not under the button
print("Corner button clearance check passed")

// Two lines sung at once are shown together: framed in the middle with a tight gap, both lit and both moving.
func voiced(_ line: LyricsLine) -> LyricsLine { var line = line; line.trailing = true; return line }
let duetDocument = LyricsDocument(lines: [timedLyricLine(start: 0, end: 2, text: "먼저 부른 줄"),
                                          timedLyricLine(start: 4, end: 8, text: "왼쪽 가수의 줄"),
                                          voiced(timedLyricLine(start: 5, end: 9, text: "겹치는 오른쪽 줄")),
                                          timedLyricLine(start: 12, end: 14, text: "다음 줄")], plainText: "duet")
let duetPanel = LyricsPanelView(frame: NSRect(x: 0, y: 0, width: 230, height: 112))
duetPanel.update(.document(duetDocument), time: 6, frameTime: 700)
duetPanel.advance(to: 6, frameTime: 700.01)
let upperVoice = panelRow(duetPanel, 1)!, lowerVoice = panelRow(duetPanel, 2)!
assert(abs(upperVoice.alphaValue - 1) < 0.001 && abs(lowerVoice.alphaValue - 1) < 0.001)
assert(upperVoice.wordProgress.contains { $0 > 0 } && lowerVoice.wordProgress.contains { $0 > 0 })
assert(wordsRect(upperVoice).minY >= 20 && wordsRect(lowerVoice).maxY <= 92)            // both wholly between the fades
assert(abs(wordsRect(lowerVoice).minY - wordsRect(upperVoice).maxY - LyricsPanelView.tightGap) < 0.001)
assert(abs((wordsRect(upperVoice).minY + wordsRect(lowerVoice).maxY) / 2 - 56) < 0.5)   // the pair is what is centred
assert(abs(panelRow(duetPanel, 0)!.alphaValue - 0.45) < 0.001)
duetPanel.advance(to: 8.5, frameTime: 702.5)                                            // the first voice has finished
assert(abs(panelRow(duetPanel, 1)!.alphaValue - 0.45) < 0.001 && abs(panelRow(duetPanel, 2)!.alphaValue - 1) < 0.001)
assert(duetPanel.position == 2)
// A pair taller than the band: the newest line is followed instead.
let tallPair = LyricsDocument(lines: [timedLyricLine(start: 0, end: 8, text: multiLongText),
                                      timedLyricLine(start: 2, end: 9, text: multiLongText)], plainText: "tall")
let tallPanel = LyricsPanelView(frame: NSRect(x: 0, y: 0, width: 230, height: 112))
tallPanel.update(.document(tallPair), time: 5, frameTime: 710)
assert(tallPanel.position == 1 && abs(panelRow(tallPanel, 1)!.frame.midY - 56) < 0.5)
print("Simultaneous lines framing, lighting and tall-pair checks passed")

// Scrolling by hand: the list stays put while the song goes on, unlit lines are easier to read, and it glides back 3s
// after the last scroll, also when paused.
let browseDocument = LyricsDocument(lines: (0..<30).map { timedLyricLine(start: Double($0) * 2, end: Double($0) * 2 + 2, text: "\($0)번째 줄") },
                                    plainText: "browse")
let browsePanel = LyricsPanelView(frame: NSRect(x: 0, y: 0, width: 230, height: 112))
browsePanel.update(.document(browseDocument), time: 2.5, playing: false, frameTime: 1000)
assert(abs(panelRow(browsePanel, 1)!.frame.midY - 56) < 0.5 && !browsePanel.needsAdvance(at: 2.5, playing: false))
assert(panelRows(browsePanel).count < 8)                                                // only rows near what is seen
browsePanel.scroll(by: 100, at: 1000)
assert(browsePanel.browsing && browsePanel.needsAdvance(at: 2.5, playing: false))
assert(abs(panelRow(browsePanel, 3)!.frame.midY - (56 - 100 + 80)) < 0.5)               // moved one to one
for frame in 0...30 { browsePanel.advance(to: 4.5 + Double(frame) / 60, frameTime: 1000.5 + Double(frame) / 60) }
assert(abs(panelRow(browsePanel, 3)!.frame.midY - 36) < 0.5)                            // the song moved on, the list did not
assert(abs(panelRow(browsePanel, 2)!.alphaValue - 1) < 0.001 && abs(panelRow(browsePanel, 3)!.alphaValue - 0.75) < 0.001)
assert(panelRow(browsePanel, 2)!.wordProgress.contains { $0 > 0 })
browsePanel.advance(to: 5, frameTime: 1002.9, playing: false)
assert(browsePanel.browsing)                                                            // not quite 3 seconds yet
browsePanel.advance(to: 5, frameTime: 1003.01, playing: false)
assert(!browsePanel.browsing && abs(panelRow(browsePanel, 3)!.frame.midY - 36) < 0.5)  // starts back from where it was
var glideAt = panelRow(browsePanel, 3)!.frame.midY
for frame in 1...60 {
    browsePanel.advance(to: 5, frameTime: 1003.01 + Double(frame) / 60, playing: false)
    let now = panelRow(browsePanel, 3)!.frame.midY
    assert(now >= glideAt - 0.001 && now - glideAt < 10)                               // one smooth way back
    glideAt = now
}
assert(abs(panelRow(browsePanel, 2)!.frame.midY - 56) < 0.5 && browsePanel.settled)
assert(!browsePanel.needsAdvance(at: 5, playing: false))
browsePanel.scroll(by: 100_000, at: 1010)                                               // both ends stop it
assert(abs(browsePanel.subviews.compactMap { $0 as? LyricsCreditsView }.first!.frame.midY - 66) < 0.5)
browsePanel.scroll(by: -100_000, at: 1011)
assert(abs(panelRow(browsePanel, 0)!.frame.midY - 56) < 0.5)

// Which scroll events the list takes: swipes that began on it (with their momentum) and the wheel.
final class ScrollCatcher: Flip {
    var caught = 0
    override func scrollWheel(with event: NSEvent) { caught += 1 }
}
/// A scroll event as a trackpad (points, with phases) or a wheel (notches) sends it. Positive `dy` goes back up.
func scrollEvent(_ dy: Int32, dx: Int32 = 0, phase: Int64 = 0, momentum: Int64 = 0, wheel: Bool = false) -> NSEvent {
    let cg = CGEvent(scrollWheelEvent2Source: nil, units: wheel ? .line : .pixel, wheelCount: 2, wheel1: dy, wheel2: dx, wheel3: 0)!
    if !wheel {
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis1, value: Double(dy))
        cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: Double(dx))
    }
    cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
    cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
    return NSEvent(cgEvent: cg)!
}
let catcher = ScrollCatcher(frame: browsePanel.frame)
catcher.addSubview(browsePanel)
browsePanel.resetBrowsing()
browsePanel.advance(to: 5, frameTime: 1020, playing: false)
assert(abs(panelRow(browsePanel, 2)!.frame.midY - 56) < 0.5)
browsePanel.scrollWheel(with: scrollEvent(-30, phase: 2))                // a swipe that began elsewhere
browsePanel.scrollWheel(with: scrollEvent(0, phase: 4))
browsePanel.scrollWheel(with: scrollEvent(-30, momentum: 1))
browsePanel.scrollWheel(with: scrollEvent(0, momentum: 3))
assert(catcher.caught == 4 && !browsePanel.browsing)                     // passed on, the list untouched
browsePanel.scrollWheel(with: scrollEvent(0, phase: 1))
assert(!browsePanel.browsing)                                            // fingers down are not yet a scroll
browsePanel.scrollWheel(with: scrollEvent(-2, dx: 40, phase: 2))         // sideways: nothing
assert(!browsePanel.browsing)
browsePanel.scrollWheel(with: scrollEvent(-30, phase: 2))
browsePanel.scrollWheel(with: scrollEvent(0, phase: 4))
browsePanel.scrollWheel(with: scrollEvent(-20, momentum: 1))
browsePanel.scrollWheel(with: scrollEvent(-10, momentum: 2))
browsePanel.scrollWheel(with: scrollEvent(0, momentum: 3))
assert(catcher.caught == 4 && browsePanel.browsing && abs(panelRow(browsePanel, 2)!.frame.midY - (56 - 60)) < 0.5)
browsePanel.resetBrowsing()
browsePanel.scrollWheel(with: scrollEvent(-2, wheel: true))              // two notches: two lines further
assert(abs(panelRow(browsePanel, 2)!.frame.midY - (56 - 2 * LyricRowView.lineHeight)) < 0.5)
print("Manual scrolling, clamping, auto-return and gesture ownership checks passed")

// A tap on a timed line asks to play from it; nothing else does.
func mouse(_ type: NSEvent.EventType, at location: NSPoint, time: TimeInterval) -> NSEvent {
    NSEvent.mouseEvent(with: type, location: location, modifierFlags: [], timestamp: time, windowNumber: 0, context: nil,
                       eventNumber: 0, clickCount: 1, pressure: 1)!
}
func click(_ panel: LyricsPanelView, at point: NSPoint, dragTo: NSPoint? = nil, held: TimeInterval = 0.1) {
    panel.mouseDown(with: mouse(.leftMouseDown, at: panel.convert(point, to: nil), time: 50))
    if let dragTo { panel.mouseDragged(with: mouse(.leftMouseDragged, at: panel.convert(dragTo, to: nil), time: 50.05)) }
    panel.mouseUp(with: mouse(.leftMouseUp, at: panel.convert(dragTo ?? point, to: nil), time: 50 + held))
}
var seeks: [TimeInterval] = []
browsePanel.onSeek = { seeks.append($0) }
browsePanel.resetBrowsing()
browsePanel.advance(to: 5, frameTime: 1030, playing: false)
let tapRow = panelRow(browsePanel, 3)!, tapPoint = NSPoint(x: tapRow.frame.midX, y: tapRow.frame.midY)
click(browsePanel, at: tapPoint)
assert(seeks == [6])
click(browsePanel, at: NSPoint(x: tapPoint.x, y: (wordsRect(panelRow(browsePanel, 2)!).maxY + wordsRect(tapRow).minY) / 2))   // between lines
click(browsePanel, at: NSPoint(x: tapPoint.x, y: 4))                     // the faintest part of the top fade
click(browsePanel, at: NSPoint(x: 6, y: tapPoint.y))                     // left of the column
click(browsePanel, at: tapPoint, held: 0.5)                              // a hold is not a tap
click(browsePanel, at: tapPoint, dragTo: NSPoint(x: tapPoint.x + 9, y: tapPoint.y))
assert(seeks == [6])
// ... and back from a scrolled list, it glides there while the highlight is already on the line.
browsePanel.scroll(by: 150, at: 1040)
let shownBefore = panelRow(browsePanel, 7)!.frame.midY
browsePanel.seeked(to: 14, playing: true, frameTime: 1040.5)
assert(!browsePanel.browsing && browsePanel.position == 7)
assert(abs(panelRow(browsePanel, 7)!.frame.midY - shownBefore) < 0.5 && abs(panelRow(browsePanel, 7)!.alphaValue - 1) < 0.001)
for frame in 1...60 { browsePanel.advance(to: 14 + Double(frame) / 60, frameTime: 1040.5 + Double(frame) / 60) }
assert(abs(panelRow(browsePanel, 7)!.frame.midY - 56) < 0.5)
seeks = []
for document in [waitingDocument, LyricsDocument(lines: [], plainText: "Untimed words")] {      // dots and a still list
    browsePanel.update(.document(document), time: 3, frameTime: 1050)
    let spot = browsePanel.subviews.first { $0 is LyricsWaitView || $0 is LyricRowView && document.lines.isEmpty }!
    click(browsePanel, at: NSPoint(x: spot.frame.midX, y: spot.frame.midY))
}
assert(seeks.isEmpty)
print("Tap-to-seek hit area, hold, drag and glide checks passed")

// Through the app: a tap seeks the player to the line (through the seam only), playing or paused as it was, the island
// stays; scrolls over the lyrics stay with them; a paused song's scroll restarts the frames; reopening starts afresh.
func layOutIsland(_ app: App) {
    let frame = app.frame(for: .expanded)
    app.panel.setFrame(frame, display: false)
    app.view.frame = NSRect(origin: .zero, size: frame.size)
    app.view.needsLayout = true; app.view.layoutSubtreeIfNeeded()
    app.c.needsLayout = true; app.c.layoutSubtreeIfNeeded()
}
func makeLyricsApp(_ document: LyricsDocument, elapsed: Double, playing: Bool) -> App {
    let app = makeTestApp()
    var media = track("Lyrics fixture", bundle: "com.apple.Music")
    media.playing = playing; media.elapsed = elapsed
    app.media = media
    app.selected = .media; app.pinned = true; app.shape = .expanded
    app.syncActivities()
    app.lyrics.accept(.document(document), for: app.lyricsTrack!, request: app.lyrics.requestID)
    app.lyricsTapped()
    app.refreshUI(); layOutIsland(app)
    return app
}
let lyricTapApp = makeLyricsApp(browseDocument, elapsed: 5, playing: false)
var sentSeeks: [Double] = []
lyricTapApp.sendSeek = { sentSeeks.append($0) }
lyricTapApp.wireLyricsPane()
lyricTapApp.view.onPress = { lyricTapApp.pressBegan() }
lyricTapApp.view.onRelease = { lyricTapApp.pressEnded(inside: $0) }
lyricTapApp.view.onScroll = { lyricTapApp.handleScroll($0) }
let lyricTapPane = lyricTapApp.c.lyricsPane
assert(lyricTapApp.lyricsVisible && abs(panelRow(lyricTapPane, 2)!.frame.midY - lyricTapPane.bounds.height / 2) < 0.5)
// the toggle over the corner keeps its clicks, and lines passing under it are shaded off
let toggle = lyricTapApp.c.lyricsB, shade = lyricTapPane.subviews.first { $0 is LyricsCornerShadeView }!
assert(!shade.isHidden && lyricTapPane.cornerButton == lyricTapPane.convert(toggle.bounds, from: toggle))
assert(shade.frame.minY == 0 && shade.frame.maxX == lyricTapPane.bounds.width && shade.frame.contains(NSPoint(x: toggle.frame.midX - lyricTapPane.frame.minX, y: 12)))
assert(lyricTapPane.subviews.firstIndex(of: shade)! > lyricTapPane.subviews.lastIndex { $0 is LyricRowView }!)
assert(lyricTapApp.view.hitTest(lyricTapApp.view.superview!.convert(toggle.convert(NSPoint(x: toggle.bounds.midX, y: toggle.bounds.midY), to: nil), from: nil)) === toggle)
/// A press and release delivered the way AppKit would: to whatever the island's hit test names.
func tapIsland(_ app: App, panePoint: NSPoint) {
    let location = app.c.lyricsPane.convert(panePoint, to: nil)
    let hit = app.view.hitTest(app.view.superview!.convert(location, from: nil))!
    assert(hit === app.c.lyricsPane)
    hit.mouseDown(with: mouse(.leftMouseDown, at: location, time: 60))
    hit.mouseUp(with: mouse(.leftMouseUp, at: location, time: 60.1))
}
let nextLine = panelRow(lyricTapPane, 3)!
tapIsland(lyricTapApp, panePoint: NSPoint(x: nextLine.frame.midX, y: min(nextLine.frame.midY, lyricTapPane.bounds.height - 6)))
assert(sentSeeks == [6] && lyricTapApp.media!.elapsed == 6 && !lyricTapApp.media!.playing)
assert(lyricTapPane.position == 3 && abs(panelRow(lyricTapPane, 3)!.alphaValue - 1) < 0.001 && !lyricTapPane.browsing)
assert(lyricTapApp.lyricsRequested && lyricTapApp.pinned && lyricTapApp.shape == .expanded && lyricTapApp.selected == .media)
tapIsland(lyricTapApp, panePoint: NSPoint(x: lyricTapPane.bounds.midX, y: 12 + 24))     // not on a line: no seek, no close
assert(sentSeeks.count == 1 && lyricTapApp.pinned && lyricTapApp.lyricsRequested)
lyricTapApp.media!.playing = true; lyricTapApp.media!.readAt = Date()
lyricTapPane.advance(to: lyricTapApp.lyricsPlaybackTime, frameTime: hardwareSeconds() + 1)
let secondLine = panelRow(lyricTapPane, 2)!
tapIsland(lyricTapApp, panePoint: NSPoint(x: secondLine.frame.midX, y: secondLine.frame.midY))
assert(sentSeeks == [6, 4] && lyricTapApp.media!.playing && lyricTapApp.media!.elapsed == 4)
// scrolls over the lyrics belong to them
lyricTapApp.media!.playing = false; lyricTapApp.media!.elapsed = 4
let overList = lyricTapApp.view.hitTest(lyricTapApp.view.superview!.convert(lyricTapPane.convert(NSPoint(x: lyricTapPane.bounds.midX, y: 80), to: nil), from: nil))!
assert(overList === lyricTapPane)
overList.scrollWheel(with: scrollEvent(0, phase: 1))
overList.scrollWheel(with: scrollEvent(-40, phase: 2))
overList.scrollWheel(with: scrollEvent(0, dx: 60, phase: 2))
overList.scrollWheel(with: scrollEvent(0, phase: 4))
assert(lyricTapPane.browsing && lyricTapApp.selected == .media && lyricTapApp.shape == .expanded && lyricTapApp.seekFraction == nil && lyricTapApp.lyricsRequested)
// a swipe that began elsewhere goes on to the island
var islandScrolls = 0
lyricTapApp.view.onScroll = { _ in islandScrolls += 1 }
lyricTapPane.resetBrowsing()
lyricTapPane.scrollWheel(with: scrollEvent(0, dx: 12, phase: 2))
assert(islandScrolls == 1 && !lyricTapPane.browsing)
// paused and at rest, a scroll gets the frames going again
lyricTapPane.advance(to: lyricTapApp.lyricsPlaybackTime, frameTime: hardwareSeconds() + 2, playing: false)
lyricTapPane.advance(to: lyricTapApp.lyricsPlaybackTime, frameTime: hardwareSeconds() + 4, playing: false)
assert(!lyricTapPane.needsAdvance(at: lyricTapApp.lyricsPlaybackTime, playing: false) && !lyricTapApp.lyricsDriver.running)
lyricTapPane.scroll(by: -20)
lyricTapApp.step()
assert(lyricTapApp.lyricsDriver.running)
lyricTapApp.lyricsDriver.stop(); lyricTapApp.stepTimer?.invalidate()
// closed and opened again, or on to another song: not where it was left scrolled
assert(lyricTapPane.browsing)
lyricTapApp.lyricsTapped(); lyricTapApp.lyricsTapped()
assert(lyricTapApp.lyricsRequested && !lyricTapPane.browsing)
lyricTapPane.scroll(by: -20)
lyricTapApp.media = track("Another song", bundle: "com.apple.Music")
lyricTapApp.refreshUI()
assert(!lyricTapPane.browsing)
lyricTapApp.scrubbed(0.5, final: true)                                          // the progress bar goes through the same seam
assert(sentSeeks.last == 60)
lyricTapApp.media = nil
print("Lyrics tap-to-seek, scroll routing, driver restart and reset app checks passed")

// Offscreen pictures of the card, with made-up lines only.
if let path = ProcessInfo.processInfo.environment["NI_LYRICS_PREVIEW_PATH"] {
    let previewLines = [timedLyricLine(start: 0, end: 3, text: "먼저 혼자 부르는 왼쪽 가수의 줄"),
                        timedLyricLine(start: 4, end: 8, text: "왼쪽 가수가 길게 부르고"),
                        voiced(timedLyricLine(start: 5, end: 9, text: "오른쪽 가수가 겹쳐 불러요")),
                        voiced(timedLyricLine(start: 10, end: 14, text: "이번에는 오른쪽 가수가 혼자서 길게 이어 부르는 접히는 줄입니다")),
                        timedLyricLine(start: 15, end: 17, text: "다시 왼쪽 가수가 부르는 줄"),
                        timedLyricLine(start: 18, end: 22, text: "왼쪽 가수도 아주 길게 이어 부르면 두 줄 세 줄로 고르게 나뉘어 보입니다"),
                        voiced(timedLyricLine(start: 23, end: 25, text: "짧은 대답")),
                        voiced(timedLyricLine(start: 26, end: 29, text: "오른쪽 끝까지 꽉 차는 긴 가사 한 줄")),
                        timedLyricLine(start: 30, end: 33, text: "마지막으로 함께 마무리해요")]
    let previewDocument = LyricsDocument(lines: previewLines, plainText: previewLines.map(\.text).joined(separator: "\n"),
                                         songwriters: ["테스트 작사가"])
    let previewApp = makeLyricsApp(previewDocument, elapsed: 6, playing: false)
    previewApp.artwork = blueCover; previewApp.artColor = blue
    previewApp.refreshUI(); layOutIsland(previewApp)
    let pane = previewApp.c.lyricsPane
    func save(_ suffix: String) {
        for element in previewApp.c.all { element.layer?.removeAllAnimations() }
        for element in [previewApp.c.titleL, previewApp.c.artistL, previewApp.c.progress, previewApp.c.elapsedL, previewApp.c.remainL,
                        previewApp.c.prevB, previewApp.c.playB, previewApp.c.nextB] as [NSView] { element.alphaValue = 0 }
        for element in [previewApp.c.art, previewApp.c.bodyEq, previewApp.c.lyricsB, pane] as [NSView] { element.alphaValue = 1 }
        let view = previewApp.view!, button = previewApp.c.lyricsB
        view.layoutSubtreeIfNeeded()
        // An offscreen drawing leaves out the pane's fade mask: it is painted on here, and the button drawn over it.
        button.isHidden = true
        let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: bitmap)
        button.isHidden = false
        let face = button.bitmapImageRepForCachingDisplay(in: button.bounds)!
        button.cacheDisplay(in: button.bounds, to: face)
        let image = NSImage(size: view.bounds.size)
        image.lockFocus()
        bitmap.draw(in: view.bounds)
        if pane.layer?.mask != nil {
            let area = view.convert(pane.bounds, from: pane), fade = LyricsPanelView.fadeHeight
            NSGraphicsContext.current!.cgContext.setBlendMode(.sourceAtop)      // not outside the island's outline
            let shadow = NSGradient(starting: .black, ending: NSColor.black.withAlphaComponent(0))!
            shadow.draw(in: NSRect(x: area.minX, y: area.maxY - fade, width: area.width, height: fade), angle: -90)
            shadow.draw(in: NSRect(x: area.minX, y: area.minY, width: area.width, height: fade), angle: 90)
            NSGraphicsContext.current!.cgContext.setBlendMode(.normal)
        }
        face.draw(in: view.convert(button.bounds, from: button), from: .zero, operation: .sourceOver, fraction: 1,
                  respectFlipped: true, hints: nil)
        image.unlockFocus()
        let output = URL(fileURLWithPath: path).deletingPathExtension().path + suffix + ".png"
        try! NSBitmapImageRep(data: image.tiffRepresentation!)!.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
    }
    pane.advance(to: 6.5, frameTime: 2000, playing: false); save("-duet")
    pane.advance(to: 11.5, frameTime: 2010, playing: false); save("-right-wrapped")
    pane.advance(to: 15.5, frameTime: 2020, playing: false); save("-right-line-above")
    pane.advance(to: 20, frameTime: 2030, playing: false); save("-long-left")
    pane.advance(to: 27, frameTime: 2040, playing: false); save("-right-full")
    pane.advance(to: 31, frameTime: 2050, playing: false); save("-right-full-above")
    pane.scroll(by: -70, at: 2060)
    for frame in 1...20 { pane.advance(to: 31, frameTime: 2060 + Double(frame) / 60, playing: false) }
    save("-browsing")
    let listLines = (1...12).map { $0 % 3 == 0 ? "오른쪽 가수의 가사 \($0)번째 줄" : "시간 정보가 없는 가사 \($0)번째 줄" }
    pane.update(.document(LyricsDocument(lines: [], plainText: listLines.joined(separator: "\n"), trailingPlainLines: [2, 5, 8, 11])), time: 0)
    save("-static")
    pane.scroll(by: 40, at: 0); save("-static-scrolled")
    pane.update(.notFetched, time: 0); save("-notice")
    previewApp.media = nil
}
