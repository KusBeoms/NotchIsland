import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

// MARK: - The main loop: its timer and the periodic work done on every tick.

extension App {
    /// The main loop runs at 60Hz only while something is under way; when the island rests it drops to 30Hz
    /// (the light sensor's own rate), with a little tolerance so the system can coalesce the wakeups.
    func scheduleStep(_ rate: StepRate) {
        stepTimer?.invalidate()
        stepRate = rate
        stepBusy = rate == .full
        let t = Timer(timeInterval: rate.interval, repeats: true) { [weak self] _ in self?.step() }
        t.tolerance = stepBusy ? 0.002 : max(0.006, rate.interval / 10)
        RunLoop.main.add(t, forMode: .common)       // .common: also runs while a menu is open or a drag is in progress
        stepTimer = t
    }

    /// Something the island shows right now changes with time, so it is redrawn ten times a second. Otherwise what changes
    /// it says so (`setNeedsRefresh`), and a slow redraw is only the net under that.
    var contentMoves: Bool {
        shape == .expanded || shape == .peek || shape == .pressed || !atRest || pointerInside || hudActive || banner != nil
            || alertText != nil || dropping || dialTracking || seekFraction != nil || timer.running || !transferMonitor.transfers.isEmpty
    }
    static let movingRefresh: TimeInterval = 0.095, restingRefresh: TimeInterval = 1

    /// Something changed what the island shows: redraw at the next tick, which is now.
    func setNeedsRefresh() { needsRefresh = true; wake() }

    /// Something the loop itself has to follow closely is under way. What is merely on screen does not need it: the island's
    /// motion runs on the display link, the pointer is told by mouse events, and its contents are redrawn 10 times a second
    /// at either rate.
    var stepNeedsFullRate: Bool {
        if islandSuppressed { return false }          // hidden: nothing moves on screen
        return !atRest || hudActive || pressing || dragActive || dropping || scrollHolding || alertText != nil || banner != nil
    }

    /// Players that announce every play, pause and track change (see `watchMusicApps`).
    static let announcingPlayers: Set<String> = ["com.apple.Music", "com.spotify.client"]

    /// How often to ask what is playing (each time a process is started): often while a card shows it, seldom while only the
    /// wings do and the player would say so itself if anything changed, and hardly at all while nothing plays and no app
    /// makes a sound (one that starts is looked up right then, see `soundChanged`).
    var musicPollInterval: TimeInterval {
        if shape == .expanded { return 2 }
        guard let m = media, anyPlaying else { return soundPlaying == false ? 60 : 5 }
        return m.playing && others.isEmpty && Self.announcingPlayers.contains(m.bundleID) ? 10 : 3
    }

    /// Bluetooth and the sound output announce their changes (see `airPodsChanged`), so the periodic report (each time a
    /// process is started) is only the net under those notices. Right after one it is asked a few times: the device list,
    /// and then the battery level, can lag behind.
    /// How often the helper looks by itself (it also looks at every notice).
    var helperInterval: TimeInterval {
        if islandSuppressed { return 30 }
        if shape == .expanded || anyPlaying { return 1 }
        return soundPlaying == false ? 10 : 3
    }

    var airPodsPollInterval: TimeInterval { Date() < airSettleUntil ? 3 : (airList.isEmpty ? 600 : 120) }

    // MARK: periodic work

    /// True (and re-arms `last`) when `every` seconds have passed since it last was.
    func due(_ last: inout Double, _ every: Double) -> Bool {
        let n = CFAbsoluteTimeGetCurrent()
        guard n - last >= every else { return false }
        last = n; return true
    }

    /// Asks the window server whether Mission Control is up (see `MissionControlPolling` for when that is worth doing).
    /// The question is asked off the main thread: it is a round trip to the window server that can take a few frames.
    func checkMissionControl(forced: Bool) {
        let visible = !acts.isEmpty || shape != .collapsed || pinned || locked
        let n = CFAbsoluteTimeGetCurrent()
        guard forced || n - tMission >= MissionControlPolling.visibleInterval else { return }      // (asking for the input's age is a call of its own)
        guard MissionControlPolling.shouldCheck(islandVisible: visible, missionControlUp: missionControl, sinceLast: n - tMission, forced: forced,
                                                inputIdle: inputIdleSeconds()) else { return }
        guard !missionControlBusy else { if forced { missionControlRecheck = true }; return }
        tMission = n
        missionControlBusy = true
        let size = screen.frame.size
        DispatchQueue.global(qos: .userInitiated).async {
            let up = App.missionControlUp(screen: size)
            DispatchQueue.main.async { [weak self] in self?.missionControlAnswered(up) }
        }
    }

    func missionControlAnswered(_ up: Bool) {
        missionControlBusy = false
        if missionControlRecheck { missionControlRecheck = false; checkMissionControl(forced: true) }
        guard up != missionControl else { return }
        missionControl = up
        if up { cancelPress() }                      // a press that began before it must not finish behind it (also stops the long-press timer)
        refreshUI(); applyShape()
    }

    /// Something the user did changed what the island should look like: run the loop now instead of at its next tick (the
    /// resting loop can be 50ms away, which is felt as lag).
    func wake() { stepTimer?.fireDate = Date() }

    /// The lyrics move with the screen's own refresh (a timer drifts against it and judders). False: nothing to follow.
    @discardableResult func driveLyrics() -> Bool {
        if lyricsDriver.running { return true }
        return lyricsDriver.start(in: c.lyricsPane, rate: ambientFrameRate) { [weak self] _, link in
            guard let self, self.lyricsVisible else { return true }
            let playing = self.shownMedia?.playing ?? false
            let lead = max(0, link.targetTimestamp - CACurrentMediaTime())       // draw for the moment the frame is shown
            let time = self.shownMedia?.lyricsPosition(at: Date().addingTimeInterval(lead), seekFraction: self.seekFraction) ?? 0
            guard self.c.lyricsPane.needsAdvance(at: time, playing: playing) else { return true }
            self.c.lyricsPane.advance(to: time, frameTime: hardwareSeconds() + lead, playing: playing)
            return false
        }
    }

    /// Runs `show` now when the user has been idle for a moment and no other alert is on screen, otherwise queues it (see `AlertTiming`).
    /// `show` looks at the state again when it runs (the thing it announces may be gone by then) and returns false to be dropped
    /// without showing anything.
    func whenQuiet(_ show: @escaping () -> Bool) {
        if deferredAlerts.isEmpty, !alertOnScreen, !islandSuppressed, AlertTiming.shouldShow(secondsSinceInput: inputIdleSeconds(), waited: 0) { _ = show() }
        else {
            deferredAlerts.append((Date(), show))
            if deferredAlerts.count > 5 { deferredAlerts.removeFirst(deferredAlerts.count - 5) }      // only the latest few matter
        }
    }

    /// The alert sound. It is kept while mirroring unless the user chose to mute it there (a presentation).
    func beep() {
        if mirrorHidden && Settings.muteWhenMirroring { return }
        NSSound.beep()
    }

    var alertOnScreen: Bool { alertText != nil && Date() < alertUntil }

    /// At most one queued alert per pass, in order, and only once the previous one has gone from the screen.
    func runDeferredAlerts() {
        guard !deferredAlerts.isEmpty, !alertOnScreen, !islandSuppressed else { return }       // queued alerts wait for the island to come back
        let idle = inputIdleSeconds(), now = Date()
        while let first = deferredAlerts.first {
            guard AlertTiming.shouldShow(secondsSinceInput: idle, waited: now.timeIntervalSince(first.since)) else { return }
            deferredAlerts.removeFirst()
            if first.run() { return }                  // shown: the rest waits for it to end (stale ones are skipped on the spot)
        }
    }

    // MARK: hover

    /// The island's hover area: the current shape, a little padded, up to the screen's top edge.
    var hoverZone: NSRect {
        let pad: CGFloat = shape == .expanded ? 8 : 4
        let hit = frame(for: shape).insetBy(dx: -pad, dy: -pad)
        return NSRect(x: hit.minX, y: hit.minY, width: hit.width, height: hit.height + 4)
    }

    /// The pointer on the island nudges it (and keeps a HUD or a banner up). Run by the loop, and the moment the pointer
    /// crosses the edge (`pointerMoved`).
    func trackHover(_ now: Date) {
        let inside = !islandSuppressed && hoverZone.contains(designPointer)
        if inside { hoverLeftAt = nil }
        else if hoverEnteredAt != nil {                // leaving counts only after a short grace, so a jittery edge does not restart the wait
            if hoverLeftAt == nil { hoverLeftAt = now }
            if islandSuppressed || HoverDwell.hasLeft(leftAt: hoverLeftAt ?? now, now: now) { hoverEnteredAt = nil; hoverLeftAt = nil; hoverTicked = false }
        }
        if inside {
            let since = hoverEnteredAt ?? now
            hoverEnteredAt = since
            if HoverDwell.met(enteredAt: since, now: now, alreadyOpen: shape != .collapsed && shape != .activity) {
                hoverUntil = now.addingTimeInterval(HoverDwell.hold)
                if !hoverTicked && shape == .peek && now.timeIntervalSince(since) >= HoverDwell.tickAfter { hoverTicked = true; haptic(.alignment) }
            }
            if case .airpods? = banner, let expires = bannerHideAt { bannerHideAt = max(expires, now.addingTimeInterval(1.2)) }
            if hudActive { hudUntil = max(hudUntil, now.addingTimeInterval(0.9)) }   // pointer on the HUD: keep it
        }
        let overHUD = hudActive && inside
        if c.hBar.sliderMode != overHUD { c.hBar.sliderMode = overHUD }              // cells melt into a slider under the pointer
    }

    /// Mouse moves anywhere tell at once when the pointer reaches the island or leaves it: the loop alone would notice only
    /// at its next tick (and rests at 20 a second).
    func watchPointer() {
        NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in self?.pointerMoved() }
        NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] e in self?.pointerMoved(); return e }
    }

    /// Deeper than any island that is not open (the wings, the row of further activities and its padding).
    static let pointerBand: CGFloat = 160

    func pointerMoved() {
        guard !islandSuppressed else { return }
        // Moves far below the island (nearly all of them) cannot change anything: no geometry is worked out for them.
        if !pointerInside && !pointerOnNotch && shape != .expanded && notchPointerProbe == nil
            && pointer().y < screen.frame.maxY - Self.pointerBand * uiScale { return }
        let inside = hoverZone.contains(designPointer), onNotch = overRealNotch
        guard inside != pointerInside || onNotch != pointerOnNotch else { return }     // only crossing an edge matters
        let entered = inside && !pointerInside, left = !inside && pointerInside
        pointerInside = inside; pointerOnNotch = onNotch
        let now = Date()
        trackHover(now)
        if left { hoverUntil = min(hoverUntil, now.addingTimeInterval(HoverDwell.leaveGrace)) }
        applyShape()
        wake()
        // what only time brings about happens on time, not at a later tick: the dwell being met (and the longer one that
        // lets the row down), a left hover ending
        guard entered || left else { return }
        for wait in entered ? [HoverDwell.dwell, HoverDwell.rowAfter] : [HoverDwell.leaveGrace] {
            DispatchQueue.main.asyncAfter(deadline: .now() + wait + 0.002) { [weak self] in
                guard let self else { return }
                self.trackHover(Date()); self.applyShape()
            }
        }
    }

    func step() {
        tick += 1
        let now = Date()

        trackHover(now)

        if due(&tLockCheck, 5) { applyLockState() }        // the lock notices are only hints: re-ask the session now and then
        if due(&tSensorConfig, 1) { applySensorSetting() }
        if !sensorEnabled || islandSuppressed {
            if sensorWasOn { resetSensorState() }
        } else if !stepBusy || tick % 2 == 0 {     // 30Hz (20Hz in deep idle) in both modes: the ambient light sensor is the touch sensor
            sensorWasOn = true
            let clock = CFAbsoluteTimeGetCurrent()
            sensorDt = lastSensorSample > 0 ? min(0.25, clock - lastSensorSample) : 0
            lastSensorSample = clock
            let v = simLux ?? als_read()              // simLux is only set by the test hook below
            if v >= 0 { lux = v; lastSensorReading = clock }     // raw value, no smoothing; hysteresis below prevents flicker
            else if SensorSmoothing.isStale(silentFor: clock - lastSensorReading) { lux = -1 }   // ~2s of silence: stop trusting old data
            let wasCovered = darkLatched
            if simLux == nil, lux >= 0 { trackSuddenDark(lux, now) }
            // in a dim room covering the sensor hardly changes the reading: the bar follows the room's own light (but never above `threshold`)
            let thr = max(2, ambient > 0 ? min(threshold, ambient * 0.3) : threshold)
            if (lux >= 0 && lux < thr) || dropSince != nil { darkLatched = true }   // covered  = finger down (a drop to under 40% of the light counts, even if it reads 80)
            else if lux < 0 || lux > thr * 1.2 { darkLatched = false }       // uncovered = finger up
            if !darkLatched && lux >= 0 { ambient = ambient < 0 ? lux : SensorSmoothing.blend(ambient, lux, dt: sensorDt) }
            if darkLatched && !wasCovered { sensorTouchBegan() }
            else if !darkLatched && wasCovered { sensorTouchEnded() }
            if StepRatePolicy.sensorActive(lux: lux, threshold: thr, ambient: ambient, covered: darkLatched, dropInProgress: dropSince != nil, gestureBusy: !sensorRecognizer.isIdle) {
                sensorActiveAt = CFAbsoluteTimeGetCurrent()
            }
        }
        sensorTick()                                  // a long cover or a waiting tap matures with time, not with a light change
        if case .sensor(let since)? = idleHold, now.timeIntervalSince(since) > Self.sensorHoldLimit { idleHold = nil }
        if let t = bannerHideAt, now > t {                      // a timed banner (AirPods connecting) goes away by itself
            bannerHideAt = nil
            banner = nil; if selected == nil && alertText == nil { pinned = false }
        }
        if alertText != nil && now >= alertUntil {
            alertText = nil
            if selected == nil && banner == nil { pinned = false }
        }
        if due(&tAppearance, 2) { view.dial.lightAppearance = NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua }   // tick colour follows light / dark mode
        trackFileDrag(NSEvent.mouseLocation)
        // a release that never arrived must not leave Command-V taken from the other apps
        if islandHeld && NSEvent.pressedMouseButtons & 1 == 0 { islandHeld = false }
        if due(&tFiles, 5) { fileInfo.removeAll(); c.fileShown = nil; checkFiles() }
        if due(&tPasteSweep, 6 * 3600) { sweepPasted() }                // (the first pass after launch, then now and then)
        if due(&tVolume, 2) { pollVolume() }       // safety net only: volume changes normally arrive as events (watchVolume)
        if lyricsVisible {
            lyrics.refreshIfNeeded()
            let playing = shownMedia?.playing ?? false
            // Keep presentation frames coming until paused motion has settled.
            if c.lyricsPane.needsAdvance(at: lyricsPlaybackTime, playing: playing), !driveLyrics() {
                c.lyricsPane.advance(to: lyricsPlaybackTime, playing: playing)
            }
        }
        if due(&tBattery, 5) { pollBattery() }     // safety net; battery changes normally arrive from IOKit (watchBattery)
        if !islandSuppressed && due(&tMusic, musicPollInterval) { pollMusic() }
        dropPausedPlayers(now: now)                   // paused for a while: let it go
        helper.setInterval(helperInterval)
        if !islandSuppressed { checkMissionControl(forced: false) }
        if due(&tCalendar, 15) { pollCalendar() }  // an event becomes an activity (or its alert is due) as time passes, with nothing else happening
        if due(&tAirPods, airPodsPollInterval) { pollAirPods() }    // system_profiler is heavy

        
        if due(&tTimerSave, 1) { saveTimerIfChanged() }
        runDeferredAlerts()
        prevTimerStarted = timer.started
        if timer.running && timer.finished {
            if let phase = timer.advancePomodoro() {
                // A Pomodoro never stops by itself: the next phase is already running. A short alert tells you, without
                // taking over the card (the alert closes on its own).
                beep()
                whenQuiet { [weak self] in
                    guard let s = self, s.timer.running, s.timer.pomodoro == phase else { return false }     // the set moved on or was stopped
                    let work = phase.phase == .work
                    s.showAlert(phase.announcement, seconds: 4, symbol: work ? "brain.head.profile" : "cup.and.saucer.fill",
                                tint: work ? accent : bannerGreen); return true
                }
                refreshUI()
            } else {
                timer.toggle() // Keep the completed activity until it is dismissed or restarted.
                beep(); haptic(.levelChange)
                whenQuiet { [weak self] in                // the island does not jump open under the user's hands
                    guard let s = self, s.timer.finished, !s.timer.running else { return false }          // restarted or cancelled meanwhile
                    s.selected = .timer; s.pinned = true; s.refreshUI(); return true
                }
                refreshUI()
            }
        }

        if islandSuppressed {
            // nothing is seen: what comes back is redrawn when the island does (see `syncIslandVisibility`)
        } else if !liveActivity && shape == .collapsed && atRest && !pinned && !stepBusy {
            if !idleRefreshed || needsRefresh { idleRefreshed = true; needsRefresh = false; refreshUI() }     // resting and empty: then nothing to redraw
        } else {
            idleRefreshed = false
            if due(&tRefresh, contentMoves ? Self.movingRefresh : Self.restingRefresh) || needsRefresh { needsRefresh = false; refreshUI() }
        }
        applyShape()
        if !sensorRecognizer.isIdle { sensorActiveAt = CFAbsoluteTimeGetCurrent() }      // a tap still waiting for its partner keeps the sampling up
        let wantFull = stepNeedsFullRate
        let restingCollapsed = !liveActivity && shape == .collapsed && atRest && !pinned
        let canSleep = !sensorEnabled && atRest && !pointerInside && (shape == .collapsed || shape == .activity) && !dragActive
        let want = StepRatePolicy.rate(needsFull: wantFull, restingCollapsed: restingCollapsed, sinceSensorActivity: CFAbsoluteTimeGetCurrent() - sensorActiveAt,
                                       suppressed: islandSuppressed, canSleep: canSleep)
        if want != stepRate { scheduleStep(want) }
    }
}
