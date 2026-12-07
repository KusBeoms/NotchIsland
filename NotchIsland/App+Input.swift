import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

// MARK: - Pointer and light-sensor presses on the island.

extension App {
    /// Which activity is under the pointer. Anything on the notch itself or to the left of it is the activity attached
    /// to the notch on the left (the first one); the right wing, the detached icon and the pill pick their own.
    func kindAtMouse() -> ActKind? {
        let a = acts
        guard !a.isEmpty else { return nil }
        let m = pointer()
        if !rowView.isHidden, a.count >= 3 {
            let point = rowView.convert(panel.convertPoint(fromScreen: m), from: nil)
            if rowView.bounds.contains(point) {
                let items = Array(a.dropFirst(2))
                if let index = rowView.itemFrames.firstIndex(where: { $0.contains(point) }), items.indices.contains(index) { return items[index] }
                return nil
            }
        }
        if shape == .expanded {
            let point = c.convert(panel.convertPoint(fromScreen: m), from: nil)
            if let left = lastPlan?.left, c.leftView?.frame.contains(point) == true { return left }
            if let right = lastPlan?.right, c.rightView?.frame.contains(point) == true { return right }
            return nil
        }
        if a.count >= 2, toDesign(m).x > notchRight { return a[1] }
        return a[0]
    }

    /// Finger down: react at once (swell; the trackpad's own click is the only haptic). With something running, a quick tap opens it on release,
    /// and holding opens it after 0.25s without waiting for the release. With nothing running it pops out and back.
    func pressBegan() {
        notchPress = false
        defer { wake() }                             // react in this frame, not at the loop's next tick
        if note != nil { dismissNote(); return }     // a click on the note removes it at once
        islandHeld = true                            // while held down, Command-V pastes into the pocket
        pressKind = kindAtMouse()
        pressedWhileExpanded = (shape == .expanded)
        notchPress = pressedWhileExpanded && overRealNotch
        if notchPress { updateLockBorder() }         // the dashes start to stretch under the finger
        lyricsHoldFired = false
        if pressedWhileExpanded {                    // already open: the release (a tap) closes it ...
            if cardKind == .media && supportsLyrics && body == .media && !overRealNotch {    // ... but holding a music card toggles the lyrics
                longPressTimer?.invalidate()
                let t = Timer(timeInterval: LyricsPanelView.holdDelay, repeats: false) { [weak self] _ in
                    guard let s = self, s.pressedWhileExpanded, s.shape == .expanded, s.body == .media, s.supportsLyrics else { return }
                    guard s.frame(for: s.shape).insetBy(dx: -40, dy: -40).contains(s.toDesign(NSEvent.mouseLocation)) else { return }   // dragged away
                    s.lyricsHoldFired = true
                    haptic(.levelChange)
                    s.lyricsTapped()
                }
                RunLoop.main.add(t, forMode: .common)
                longPressTimer = t
            }
            return
        }
        if !liveActivity {                           // nothing to show: pop out a little, and stay out while held
            idleHold = .pointer
            popUntil = Date().addingTimeInterval(0.22)
            return
        }
        pressing = true
        longPressTimer?.invalidate()
        let t = Timer(timeInterval: 0.25, repeats: false) { [weak self] _ in
            guard let s = self, s.pressing else { return }
            let zone = s.frame(for: s.shape)
            guard zone.insetBy(dx: -40, dy: -40).contains(s.toDesign(NSEvent.mouseLocation)) else { return }   // dragged away while holding: do nothing
            s.pressing = false
            s.selected = s.pressKind
            s.pinned = true                          // popped out: stays out until you click elsewhere
            s.wake()
        }
        RunLoop.main.add(t, forMode: .common)
        longPressTimer = t
    }

    /// The pointer travelled past the drag threshold while pressed: that is a drag, so the long press must not fire later and
    /// a release afterwards is no tap either. (A file drag starts through `onDragBegan`, which also ends here.)
    func pressMoved() { if idleHold == nil { cancelPress(); islandHeld = true } }     // an empty notch has nothing to drag: the hold survives a wobble (and Command-V still pastes)

    func pressEnded(inside: Bool) {
        notchPress = false
        defer { wake(); if pinned || locked || pinOutline != nil { updateLockBorder() } }
        longPressTimer?.invalidate(); longPressTimer = nil
        islandHeld = false
        let wasPressing = pressing
        pressing = false
        if idleHold == .pointer { idleHold = nil }
        if wasPressing && inside && liveActivity {   // a quick tap (trackpad click / tap-to-click) opens it
            selected = pressKind
            pinned = true
        }
        let heldForLyrics = lyricsHoldFired
        lyricsHoldFired = false
        if pressedWhileExpanded && inside && !heldForLyrics && !view.pressOnLyrics {   // a tap on the lyrics themselves does nothing
            if let kind = pressKind, kind != cardKind {
                pressedWhileExpanded = false            // (else the swell would stay as if still held)
                selected = kind; pinned = true; refreshUI(); return
            }
            if hudActive { hudUntil = .distantPast }
            else if overRealNotch && pinned { togglePin() }   // tap the real notch again: lock / unlock (only a pinned island can lock)
            else { dismissIsland() }
        }
        pressedWhileExpanded = false
    }

    // MARK: sensor touch (covering the ambient light sensor)

    /// Where the island is when the sensor is covered: the gestures can be set per context (see SensorGestureMap).
    var sensorContext: SensorContext {
        guard shape == .expanded || pinned else { return .closed }
        if shape == .expanded && cardKind == .media && body == .media && supportsLyrics { return .openMusic }
        if cardKind == .timer && body == .timer && timer.mode == .stopwatch { return .openStopwatch }
        return .openOther
    }

    /// Covered. What happens is up to the user's gesture map; the defaults are the original behaviour:
    /// open island -> shrinks back (on the stopwatch card a short cover pauses / resumes, a long one closes, a double one turns it off;
    /// on a music card a short cover closes it, a long one toggles the lyrics);
    /// closed and something running -> reacts at once, and keeping it covered 0.3s pops it open and keeps it;
    /// closed and nothing running -> pops out and straight back in.
    func sensorTouchBegan() {
        haptic(.alignment)
        let context = sensorContext
        if context == .closed {
            if !liveActivity && note == nil { popUntil = Date().addingTimeInterval(0.22); idleHold = .sensor(since: Date()) }
            else { pressing = true }
        }
        longPressTimer?.invalidate(); longPressTimer = nil
        runSensor(sensorRecognizer.down(at: hardwareSeconds(), context: context, map: SensorGestureMap(Settings.sensorGestureMap)))
    }

    /// Uncovered: a short cover is a tap (or the first half of a double tap).
    func sensorTouchEnded() {
        pressing = false
        releaseSensorHold()
        runSensor(sensorRecognizer.up(at: hardwareSeconds()))
    }

    /// Every loop pass: a hold fires once the sensor has stayed covered long enough, a lone tap once no second one can follow.
    func sensorTick() {
        guard !sensorRecognizer.isIdle else { return }
        runSensor(sensorRecognizer.tick(at: hardwareSeconds()))
    }

    func runSensor(_ events: [SensorGestureRecognizer.Event]) {
        for e in events { performSensor(e.action) }
    }

    func performSensor(_ action: SensorAction) {
        switch action {
        case .none: return
        case .openIsland:
            guard !acts.isEmpty else { return }
            pressing = false
            selected = acts.first                    // touching the sensor picks the activity attached to the notch (left)
            pinned = true
            haptic(.levelChange)
        case .closeIsland: sensorDismiss()
        case .lyrics:
            guard supportsLyrics else { return }
            haptic(.levelChange); lyricsTapped()
        case .playPause: if media != nil { haptic(.levelChange); playPauseTapped() }
        case .nextTrack: if media != nil { haptic(.levelChange); nextTapped() }
        case .previousTrack: if media != nil { haptic(.levelChange); prevTapped() }
        case .toggleTimer:
            haptic(.levelChange)
            if timer.started { timer.toggle() } else { timer.startStopwatch() }
            refreshUI()
        case .cancelTimer:
            guard timer.started else { return }
            haptic(.levelChange)
            timer.reset(); refreshUI()               // same as the card's cancel button; the island closes once nothing is left to show
        case .startPomodoro:
            haptic(.levelChange)
            if timer.pomodoro != nil { timer.toggle() } else { timer.startPomodoro(Settings.pomodoro) }
            refreshUI()
        }
    }

    func sensorDismiss() {
        if hudActive { guard dismissIsland(clearHUD: true, keepPinned: true) else { return } }
        else { guard dismissIsland() else { return } }
        haptic(.levelChange)
    }

    /// Toggles the lyrics over the media card itself; the island keeps its size.
    @objc func lyricsTapped() {
        guard supportsLyrics else { return }
        lyricsRequested.toggle()
        if lyricsRequested {
            selected = .media; pinned = true
            lyrics.select(lyricsTrack)
            lyrics.requestNow()                      // asked for explicitly: no waiting for a back-off
            lyrics.refreshIfNeeded()
        }
        refreshUI(); applyShape()
    }

    /// The buttons of the lyrics pane, and a tap on one of its lines.
    func wireLyricsPane() {
        c.lyricsPane.onReload = { [weak self] in
            guard let self else { return }
            self.lyrics.requestNow(force: true)
            self.lyrics.refreshIfNeeded()
            self.refreshUI()
        }
        c.lyricsPane.onRequest = { [weak self] in self?.fetchLyricsTapped() }
        c.lyricsPane.onSeek = { [weak self] start in self?.seekToLyric(start) }
        c.lyricsPane.contextMenu = { [weak self] in self?.lyricsTimingMenu() }
    }

    /// Right-click on lyrics that follow the song: move them half a second at a time when they run ahead of or behind
    /// it. The choice is kept for that song (see LyricsOffset.swift).
    func lyricsTimingMenu() -> NSMenu? {
        guard lyricsTrack != nil, case .document(let document) = lyrics.state, document.followsPlayback else { return nil }
        let menu = NSMenu()
        let header = NSMenuItem(title: "가사 싱크: " + LyricsOffsets.label(lyricsDelay), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())
        let choices: [(title: String, change: TimeInterval?)] = [("가사를 0.5초 늦게 (가사가 빠를 때)", LyricsOffsets.step),
                                                                 ("가사를 0.5초 빠르게 (가사가 느릴 때)", -LyricsOffsets.step),
                                                                 ("원래대로", nil)]
        for (title, change) in choices {
            let item = NSMenuItem(title: title, action: #selector(lyricsTimingPicked(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = change.map { NSNumber(value: $0) }
            item.isEnabled = change != nil || lyricsDelay != 0
            menu.addItem(item)
        }
        menu.autoenablesItems = false
        return menu
    }

    @objc func lyricsTimingPicked(_ sender: NSMenuItem) {
        guard let track = lyricsTrack else { return }
        let offsets = LyricsOffsets(defaults: Settings.store)
        offsets.set((sender.representedObject as? NSNumber).map { lyricsDelay + $0.doubleValue } ?? 0, for: track)
        lyricsDelay = offsets.delay(for: track)
        c.lyricsPane.seeked(to: lyricsPlaybackTime, playing: media?.playing ?? false)
        refreshUI()
    }

    /// "가사 불러오기": have Music show its lyrics, then wait for them to reach its cache.
    func fetchLyricsTapped() {
        guard let asked = lyricsTrack, asked.player == LyricsTrack.music else { return }    // only Music keeps a cache to fill
        lyrics.expect(); lyrics.refreshIfNeeded(); refreshUI()
        musicLyricsRequest { [weak self] outcome in
            guard let self, outcome != .requested, self.lyricsTrack == asked else { return }
            self.lyrics.stopExpecting()
            if outcome == .noPermission { self.requestAccessibility() }
            else { self.openSourceApp() }                // no button to press: Music comes forward for the user to do it
            self.refreshUI()
        }
    }
}
