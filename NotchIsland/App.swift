import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

// MARK: - App

struct LockBorderGeometry: Equatable {
    var strip: NSRect
    var island: NSRect
    var scale: CGFloat = 1             // `strip` and `island` are design coordinates (see UIScale.swift)
    var window: NSRect? = nil          // where the strip is on screen; nil: the strip itself
    var earLeft: Bool
    var earRight: Bool
}

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    enum Shape { case collapsed, activity, peek, pressed, expanded }

    // press / long-press state
    var pressing = false                 // finger down on a closed island, long-press not yet fired
    var pressedWhileExpanded = false
    var longPressTimer: Timer?
    var sensorRecognizer = SensorGestureRecognizer()                 // light-sensor cover -> tap / hold / double tap (see SensorGesture.swift)
    var lyricsHoldFired = false          // this press already toggled the lyrics: its release must not also close the island
    var idleHold: IdleHold? { didSet { pasteKey.enabled = idleHold != nil || islandHeld } }     // the empty notch is held down (see App+Note.swift)
    var islandHeld = false { didSet { pasteKey.enabled = idleHold != nil || islandHeld } }      // the pointer is held down on the island
    let pasteKey = PasteKey()
    var pasteDirectory = App.defaultPasteDirectory               // where pasted text is saved as files (tests replace it)
    var discardFile: (URL) -> Void = { try? FileManager.default.trashItem(at: $0, resultingItemURL: nil) }     // to the Trash (tests replace it)
    var note: String?                    // text shown large until it is clicked (a pasted file's "view")
    var noteSizeCache: (text: String, screen: CGSize, notch: CGFloat, w: CGFloat, h: CGFloat)?

    // spring-driven window size (smooth, interruptible, velocity-preserving)
    var link: CADisplayLink?
    var mainP: Piece!
    var rowView: ActivityRowView { c.activityRow }
    var stiffness = SpringSpec.compact.stiffness, damping = SpringSpec.compact.friction     // the island's spring (changes with the shape)
    var lastFrame: CFTimeInterval?                          // the previous animation frame (nil while the link rests)
    let lyricsDriver = FrameDriver()                        // lyrics move with the screen's refresh
    var shownKind: ActKind?                                 // the activity on the card at the last refresh (slide direction)
    var heroPlaces: HeroPlaces?                             // what the pictures' places were decided by at the last refresh
    var shownExpanded = false
    var signalSources: [DispatchSourceSignal] = []
    var simLux: Double?
    var atRest = true                      // spring has settled
    var popUntil = Date.distantPast       // brief swell-and-return when there is nothing to show

    var panel: NSPanel!
    var view: IslandView!
    var c: Content { view.content }
    static func pickScreen() -> NSScreen { NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main ?? NSScreen.screens[0] }
    var screen: NSScreen = App.pickScreen() { didSet { measuredNotch = nil; measuredScale = nil } }       // (set again on every screen change)
    var measuredNotch: CGSize?
    var measuredScale: CGFloat?
    var scaleProbe: (NSScreen) -> CGFloat = UIScale.of          // tests replace it (see UIScale.swift)
    let timer = TimerModel()
    var shape: Shape = .collapsed

    // inputs
    var pinned = false
    var lockIsland = NSRect.zero
    var expandedSwell: CGFloat = 0       // the open island swells when the pointer is on its notch, more while held (see pinSwell)
    var swellSuppressed = false          // after pinning: stay small until the pointer has left
    var pinClosing = false               // just tapped to pin: the swell holds until the line has closed (착)
    var pinTaps = 0                      // pin / unpin taps so far (a late safety net only acts for the latest one)
    var pinOutline: PinOutline?          // dashes offering to pin; a solid line once pinned (see PinOutline.swift)
    var notchPress = false               // this press began on the notch of the open island
    var notchPointerProbe: (() -> Bool)?         // tests and harnesses say where the pointer is instead of moving it
    var lockBorder: NSPanel? { pinOutline?.window }
    var playTapGeneration = 0           // bumped by every play / pause tap: delayed confirmations of an older tap are ignored
    var locked = false                 // pinned by tapping the expanded island: ignores outside clicks / Esc / sensor until tapped again
    var hoverUntil = Date.distantPast
    var missionControl = false         // Mission Control is up: the island folds away (even when locked) and comes back after
    var missionControlBusy = false, missionControlRecheck = false
    var windowsHidden = false          // the island's windows are off screen (mirroring or a locked screen)
    var mirrorCallbackRegistered = false
    var hoverLeftAt: Date?
    var tLockCheck = 0.0
    var lockProbe: () -> Bool = App.sessionScreenLocked                     // tests replace it
    var screenLocked = false           // the Mac's screen is locked: no peek, sensor gestures or new alerts meanwhile
    var hoverEnteredAt: Date?          // when the pointer reached the island (the peek waits `HoverDwell.dwell`)
    var hoverTicked = false            // the haptic tick for this stay has been given
    var pointer: () -> NSPoint = { NSEvent.mouseLocation }       // tests and harnesses say where the pointer is
    var pointerInside = false, pointerOnNotch = false            // what `pointerMoved` last saw
    var islandSuppressed: Bool { mirrorHidden || screenLocked }
    var displayAsleep = false          // the Mac or its screen sleeps (see `watchSleep`)
    /// Nobody can see the island: what only draws (the equalizer, and with it the audio tap) stops.
    var islandUnseen: Bool { displayAsleep || islandSuppressed }
    var mirrorHidden = false           // the built-in display is mirrored: the island's windows are off screen (see Mirroring.swift)
    var mirrorInfo: () -> [DisplayMirrorInfo]? = MirrorPolicy.current        // tests replace it
    var lux = -1.0
    let soundMonitor = SoundMonitor()
    var soundPlaying: Bool?            // another app is making a sound (see SoundMonitor.swift); nil: cannot tell
    var media: Media? {
        didSet { playerChanged(oldValue?.trackID, media?.trackID) }
    }
    var others: [OtherPlayer] = [] {                    // further players, in the order they started (see App+Players.swift)
        didSet { if oldValue.map(\.media.trackID) != others.map(\.media.trackID) { playerChanged(nil, nil) } }
    }
    let helper = NowPlayingHelper()
    var latestPlayers: [Media] = []
    var missingPlayers: [String: Date] = [:]
    var holdApp: String?                                // whose old state the holds after a tap are about
    private func playerChanged(_ old: Media.TrackID?, _ new: Media.TrackID?) {
        if old != new, others.isEmpty || old == seekTrack { cancelPendingSeek() }
        lyrics.select(lyricsTrack)
        if !supportsLyrics && media?.bundleID != App.musicApp && other(App.musicApp) == nil { lyricsRequested = false }
    }
    var lyrics = LyricsController()
    var musicLyricsRequest: (@escaping (MusicLyricsRequest.Outcome) -> Void) -> Void = MusicLyricsRequest.perform   // tests replace it
    var lyricsRequested = false {
        didSet {
            if oldValue && !lyricsRequested { lyrics.suspend() }
            if !oldValue && lyricsRequested { c.lyricsPane.resetBrowsing() }      // opened again: not where it was left scrolled
        }
    }
    static let musicApp = "com.apple.Music"
    var supportsLyrics: Bool { shownMedia?.bundleID == App.musicApp }
    var lyricsTrack: LyricsTrack? {
        guard supportsLyrics, let m = shownMedia else { return nil }
        return LyricsTrack(title: m.title, artist: m.artist, album: m.album,
                           duration: Int(max(0, m.duration).rounded()), catalogID: m.storeID)
    }
    var lyricsPlaybackTime: TimeInterval { shownMedia?.lyricsPosition(seekFraction: seekFraction) ?? 0 }
    var lyricsVisible: Bool { lyricsRequested && supportsLyrics && shape == .expanded && body == .media }

    var lastPlayingAt = Date.distantPast
    var artwork: NSImage?
    var artColor: NSColor = accent
    var artworkFor = ""
    var artCache: [String: (NSImage, NSColor)] = [:]
    var battery: Battery?
    var batteryNotifications = BatteryNotifications()
    var banner: BannerKind?
    // live activities, oldest first; at most 5 are shown (the oldest are dropped first)
    var actOrder: [ActKind] = []
    var rankedOrder: [ActKind] = []            // what the island shows: the pocket as one, the most pressing first
    var selected: ActKind? {                   // which activity the expanded card shows
        didSet { if case .file(let u)? = selected { pocketFile = u } }
    }
    var pocketFile: URL?                       // the file the pocket shows: the one last chosen
    var chosen: (kind: ActKind, at: Date)?     // the activity last looked at on an open card: it goes first for a while
    var rowRevealed = false                    // the pointer has stayed: the third and later activities hang below
    var pressKind: ActKind?
    var airList: [AirPodsInfo] = []
    var bannerHideAt: Date?
    // the pocket: every file dropped on the notch is an activity of its own (paths only, nothing is copied)
    var clearedFiles: [URL] = []
    var files: [URL] = []
    var fileBookmarks: [URL: Data] = [:]       // finds a file again after it is renamed or moved
    var bookmarkedID: [URL: UInt64] = [:]      // which file each bookmark was made of
    var missingSince: [URL: Date] = [:]
    var tPasteSweep = 0.0
    var pocketLoaded = false                   // the saved pocket has been read
    var fileShown: URL?
    var fileInfo: [URL: String] = [:]
    var dragEntered = false, dragNear = false, dragActive = false, wasBtn = false, downChange = 0
    var dropping: Bool { dragEntered || dragNear }        // a file drag is over / close to the island
    var slotItems: [ActKind: SlotItem] = [:]
    var lastPlan: Plan?
    var usedViews: [NSView] = []
    // volume / brightness HUD (transient: it goes away by itself, unlike alerts)
    var hudKind: LevelKind = .volume
    var hudValue: Float = 0
    var hudMuted = false
    var hudUntil = Date.distantPast
    var lastVol: Float?, lastMute: Bool?
    let keyTap = MediaKeyTap()
    let islandShortcut = IslandShortcut()
    let settingsWindow = SettingsWindowController()
    let updater = Updater()                            // new releases on GitHub (App+Update.swift)
    let privacyMonitor = PrivacyMonitor()
    let transferMonitor = TransferMonitor()            // downloads and copies other apps publish progress for
    let calendarMonitor = CalendarMonitor()
    var calendarEvents: [CalendarEvent] = []           // today's events; the one to show is chosen by CalendarRules.featured
    var calendarAlerted = Set<String>()                // events that already got their "in 5 minutes" alert
    var privacy = PrivacyState()                       // who is using the microphone / camera right now
    var keyboardReturnApp: NSRunningApplication?
    var brightTarget: Float?
    var brightCur: Float = 0
    var brightTimer: Timer?
    var keyTapTimer: Timer?
    var statusItem: NSStatusItem?
    var bannerSymbol = ""
    var airBusy = false
    var mediaBaseline = false            // first poll only records what was already playing
    var prevTimerStarted = false
    let airMonitor = AirPodsMonitor()
    var airConnections = AirPodsConnections()
    var airRefreshWork: DispatchWorkItem?
    var airRefreshPending = false
    var airFailures = 0
    var airSettleUntil = Date.distantPast      // a Bluetooth or output notice is recent: the report is asked often until then
    var lastAudibleVolume: Float = 0.5
    var alertText: String?
    var alertSymbol = "bell.fill"                 // the alert card's icon (what the alert is about) and its colour
    var alertTint = accent
    var alertUntil = Date.distantPast
    var openFile: (URL) -> Void = { NSWorkspace.shared.open($0) }     // the file card's "open" (tests replace it)
    var tick = 0
    var musicBusy = false
    var ambient = -1.0               // slow average of the light while uncovered: the touch threshold follows it
    var nothingPolls = 0             // consecutive 'nothing is playing' answers
    var idleRefreshed = false
    /// Covering the light sensor with a finger makes macOS dim the screen. A sudden dark is a touch, so macOS's automatic
    /// brightness is paused for it; real darkness (a slow fade is never latched, or a long cover) hands control back.
    var autoBrightnessHeld = false
    var lightBase = -1.0                 // slow average of the light: a fade moves it along, a sudden drop does not
    var dropSince: Date?                 // when the light fell away suddenly (nil = no drop in progress)
    var recoveredSince: Date?            // light back near its old level (debounces a flickering cover)
    var lastBrightness: Float?
    var lastBrightnessRead = Date.distantPast
    static let realDarkAfter: TimeInterval = 5
    static let autoBrightnessHeldKey = "autoBrightnessHeld"
    var darkLatched = false          // dark state with hysteresis: set below threshold, cleared above 1.2x

    // Measured once per screen: NSScreen asks the window server on every read of these areas, and the island's geometry is
    // asked for many times each frame.
    var notchSize: CGSize {
        if let measured = measuredNotch { return measured }
        var width: CGFloat = 180
        if let l = screen.auxiliaryTopLeftArea, let r = screen.auxiliaryTopRightArea { width = screen.frame.width - l.width - r.width }
        let size = CGSize(width: width / uiScale, height: max(screen.safeAreaInsets.top / uiScale, 32))      // design points
        measuredNotch = size
        return size
    }
    var notchW: CGFloat { notchSize.width }
    var notchH: CGFloat { notchSize.height }

    // state of App+Activities.swift
    var dialWasOn = false
    var holdH: CGFloat = 0                              // while scrolling the card never gets lower, so the pointer stays on the dial
    var lastScrollAt = Date.distantPast
    var dialPos: CGFloat = 0                            // where the fingers have turned the wheel, in activities (continuous)
    var dialTracking = false                            // fingers (or the pointer) on the wheel
    var dialCaptured = false                            // a trackpad swipe that began on the dial
    var dialSwallow = false                             // its momentum is not used: the wheel coasts by itself
    var dialIndex = 0, dialStart = 0                    // the activity at the mark, and where this touch began
    var dialPastEnd = false
    var dialSamples: [(t: CFTimeInterval, pos: CGFloat)] = []      // the last moments, for the speed of a flick
    var dialSettle: Timer?
    let iconWing: CGFloat = 46                                       // space beside the notch for one icon

    // state of App+Seeking.swift
    var seekFraction: CGFloat?                  // where the user has put the playhead, until it is committed
    var seekTrack: Media.TrackID?
    var scrubbingTrack: Media.TrackID?           // keep the original drag target until mouse-up, even if the track changes
    var playHoldUntil = Date.distantPast        // right after a play / pause tap the poll may still report the old state
    var seekHoldUntil = Date.distantPast        // right after a seek the poll still reports the old position: ignore it
    var seekTimer: Timer?
    var sendSeek: (Double) -> Void = sendMediaSeek          // tests replace it

    // state of App+Events.swift
    var volDev = AudioObjectID(0)
    var volBlock: AudioObjectPropertyListenerBlock?
    var batteryRL: CFRunLoopSource?
    var musicDebounce: Timer?
    var lastOutDev: AudioObjectID = 0
    var outDebounce: Timer?

    // state of App+Step.swift
    var stepTimer: Timer?, stepBusy = false, stepRate = StepRate.idle
    var needsRefresh = false, tRefresh = 0.0
    var sensorWasOn = false, sensorDt = 0.0, lastSensorSample = 0.0, lastSensorReading = 0.0
    var sensorEnabled = true, tSensorConfig = 0.0, sensorActiveAt = 0.0     // sensorActiveAt: CFAbsoluteTime of the last finger-like reading
    var tTimerSave = 0.0, savedTimer: TimerSnapshot?
    /// Seconds since the user last touched the keyboard, mouse or trackpad (anywhere in the session); tests replace it.
    var inputIdleSeconds: () -> TimeInterval = { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) }
    var deferredAlerts: [(since: Date, run: () -> Bool)] = []       // see whenQuiet
    var tAppearance = 0.0, tFiles = 0.0, tVolume = 0.0, tBattery = 0.0, tMusic = 0.0, tAirPods = 0.0, tCalendar = 0.0, tMission = 0.0

    // state of App+Polling.swift
    var artworkWanted = ""                                           // the track whose cover was asked for last
    var artworkFailures = 0, artworkRetryAt = Date.distantPast
    var artworkSource: (Media, @escaping (NSImage?) -> Void) -> Void = loadCover      // tests replace it


    func applicationDidFinishLaunching(_ n: Notification) {
        releaseAutoBrightness()                      // a previous run that died while holding it
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in self?.releaseAutoBrightness(); self?.saveTimerIfChanged(); exit(0) }
            src.resume(); signalSources.append(src)
        }
        makeIsland()
        view.onPress = { [weak self] in self?.pressBegan() }
        view.onRelease = { [weak self] inside in self?.pressEnded(inside: inside) }
        rowView.onPress = { [weak self] in self?.pressBegan() }
        rowView.onRelease = { [weak self] inside in self?.pressEnded(inside: inside) }
        wire(c.prevB, #selector(prevTapped)); wire(c.playB, #selector(playPauseTapped)); wire(c.nextB, #selector(nextTapped))
        wire(c.lyricsB, #selector(lyricsTapped))
        wireLyricsPane()
        lyrics.onChange = { [weak self] in
            guard let self else { return }
            self.refreshUI(); self.applyShape()
        }
        wire(c.pauseB, #selector(timerToggleTapped)); wire(c.cancelB, #selector(timerCancelTapped))
        makeSlotItems()

        if let t = demoAlert { showAlert(t) }
        if demoTimer { timer.toggle(); pinned = true }
        if demoCharging { showBanner(.battery(title: "충전 중", level: 55, color: bannerGreen)) }
        if demoAirpods { showBanner(.airpods(symbol: "airpodspro", level: 80), autoHide: ProcessInfo.processInfo.environment["NI_AUTOHIDE"] != nil ? 4 : nil) }
        if let n = demoActsN {                                         // --demo-acts N: N fake activities, none pinned open
            if let pick = demoPick {
                if pick.contains("media") { media = Media(title: "승리를 위하여", artist: "트랜스픽션", playing: true, duration: 208, elapsed: 29, readAt: Date(), storeID: "") }
                if pick.contains("timer") { startDemoTimer() }
                prevTimerStarted = timer.started
                for (name, k) in [("charging", ActKind.charging), ("airpods", .airpods), ("lowBattery", .lowBattery)] where pick.contains(name) { demoKinds.insert(k) }
            } else {
            if n >= 1 { media = Media(title: "승리를 위하여", artist: "트랜스픽션", playing: true, duration: 208, elapsed: 29, readAt: Date(), storeID: "") }
            if n >= 2 { startDemoTimer() }
            prevTimerStarted = timer.started                           // don't auto-open for the demo stopwatch
            for (i, k) in [ActKind.charging, .airpods, .lowBattery].enumerated() where n >= 3 + i { demoKinds.insert(k) }
            }
        }
        if demoVolume { showHUD(.volume, 0.62, muted: false, seconds: 30) }
        if demoBrightness { showHUD(.brightness, 0.78, muted: false, seconds: 30) }
        if demoMedia {
            media = Media(title: "승리를 위하여", artist: "트랜스픽션", playing: true, duration: 208, elapsed: 29, readAt: Date(), storeID: "")
            pinned = ProcessInfo.processInfo.environment["NI_NOPIN"] == nil     // NI_NOPIN=1: start collapsed (screenshots)
        }
        battery = readBattery()
        if let b = battery { _ = batteryNotifications.update(b) }
        NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let s = self, s.pinned else { return }
            s.dismissIsland()                        // click anywhere outside the island closes it
        }
        watchPointer()
        for mask in [NSEvent.EventTypeMask.leftMouseDown, .leftMouseDragged] {      // the loop may be resting when a file drag begins
            NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] _ in
                guard let self, self.stepRate == .sensorless else { return }
                self.trackFileDrag(NSEvent.mouseLocation)
                if self.dragActive { self.wake() }
            }
        }
        if ProcessInfo.processInfo.environment["NI_TEST_SIGNALS"] != nil {     // test hook: simulate the sensor
            signal(SIGUSR1, SIG_IGN); signal(SIGUSR2, SIG_IGN); signal(SIGWINCH, SIG_IGN); signal(SIGURG, SIG_IGN)
            signal(SIGHUP, SIG_IGN)
            let stallSrc = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)     // SIGHUP = kill the audio tap silently (test hook)
            stallSrc.setEventHandler { AudioLevels.shared.debugStall() }
            stallSrc.resume(); signalSources.append(stallSrc)
            let hudSrc = DispatchSource.makeSignalSource(signal: SIGURG, queue: .main)     // SIGURG = pop a brightness HUD (test hook)
            hudSrc.setEventHandler { [weak self] in self?.showHUD(.brightness, 0.6, seconds: 1.8) }
            hudSrc.resume(); signalSources.append(hudSrc)
            let endSrc = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .main)   // SIGWINCH = every activity ends
            endSrc.setEventHandler { [weak self] in self?.timer.reset(); self?.media = nil; self?.alertText = nil; self?.banner = nil }
            endSrc.resume(); signalSources.append(endSrc)
            for (sig, down) in [(SIGUSR1, true), (SIGUSR2, false)] {
                let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
                src.setEventHandler { [weak self] in
                    guard let s = self else { return }
                    s.simLux = down ? 1 : 1000               // goes through the normal edge detection
                }
                src.resume(); signalSources.append(src)
            }
        }
        if ProcessInfo.processInfo.environment["NI_NOSENSOR"] != nil { simLux = 1000 }     // test hook: ignore the real light sensor
        FileLookup.shared.onChange = { [weak self] u in self?.fileLookedUp(u) }
        fileLoad()
        restoreTimer()
        view.onDragEnter = { [weak self] in self?.dragEntered = true }
        view.onDragExit = { [weak self] in self?.dragEntered = false }
        let dropped: ([URL]) -> Void = { [weak self] urls in
            guard let s = self else { return }
            s.fileAdd(urls)
            if let last = urls.last(where: { s.files.contains($0) }) { s.selected = .file(last) }   // the new file activity appears quietly
        }
        view.onDrop = dropped
        view.onScroll = { [weak self] e in self?.handleScroll(e) }
        for v in [view as FileDragView, rowView as FileDragView] {   // dragging a file out of the island
            v.fileForDrag = { [weak self] e in self?.fileForDrag(e) }
            v.onDragBegan = { [weak self] in self?.cancelPress() }
            v.onPressMoved = { [weak self] in self?.pressMoved() }
            v.onDragFinished = { [weak self] u, taken in if taken { self?.fileRemove(u) } }   // taken out: it leaves the pocket (⌘ keeps it)
        }
        c.pocketStrip.onPick = { [weak self] u in self?.pickFile(u) }
        c.pocketStrip.onDragBegan = { [weak self] in self?.cancelPress() }
        c.pocketStrip.onDragFinished = { [weak self] u, taken in if taken { self?.fileRemove(u) } }
        wire(c.fOpenB, #selector(openFileTapped)); wire(c.fViewB, #selector(viewFileTapped))
        wire(c.fRevealB, #selector(revealFileTapped)); wire(c.fRemoveB, #selector(removeFileTapped))
        c.hBar.onChange = { [weak self] v in self?.hudDragged(v) }
        c.progress.onScrub = { [weak self] f, final in self?.scrubbed(f, final: final) }
        view.dial.onDrag = { [weak self] dx, ph in self?.dialDragged(dx, ph) }
        view.dial.onTap = { [weak self] offset in self?.dialTapped(offset) }
        view.onOpenSource = { [weak self] in    // on the lyrics the cover is a play / pause button; otherwise it opens the music app
            guard let s = self else { return }
            if s.lyricsVisible { s.playPauseTapped() } else { s.openSourceApp() }
        }
        pasteKey.onPaste = { [weak self] in self?.pasteNote() }
        setupStatusItem()
        keyTap.onKey = { [weak self] code, down, fine in self?.handleMediaKey(code, down, fine) ?? false }
        setupKeyTap()
        if !UserDefaults.standard.bool(forKey: "hasSeenGuide") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.showGuide() }
        }
        refreshUI()
        scheduleStep(.full)
        airMonitor.onChange = { [weak self] in self?.airPodsChanged() }
        airMonitor.start()
        soundMonitor.onChange = { [weak self] playing in self?.soundChanged(playing) }
        soundMonitor.start()
        privacyMonitor.onChange = { [weak self] state in
            self?.privacy = state; self?.refreshUI(); self?.applyShape()
        }
        applyPrivacySetting()
        calendarMonitor.onChange = { [weak self] events in
            self?.calendarEvents = events
            self?.calendarAlerted.formIntersection(events.map(\.id))         // forget events that are gone
            self?.pollCalendar()
        }
        applyCalendarSetting()
        transferMonitor.onChange = { [weak self] in self?.refreshUI(); self?.applyShape() }
        transferMonitor.onFinished = { [weak self] t, ok in
            guard ok, Settings.downloadsEnabled else { return }              // stopped half way: no "done"
            self?.showAlert("\(TransferRules.completionLabel(t.operation)) · \(t.name)", seconds: 4, symbol: "checkmark.circle.fill", tint: bannerGreen)
        }
        if demoTransfer { transferMonitor.startDemo() } else { applyTransferSetting() }
        if demoSettings { DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in self?.settingsWindow.show() } }
        settingsWindow.caption = { key in key == Settings.Key.calendar ? CalendarMonitor.statusCaption : nil }
        setupUpdater()
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged), name: Settings.changed, object: nil)
        watchOutputDevice()
        watchSleep()
        watchVolume()
        watchBattery()
        watchMusicApps()
        watchScreens()
        watchMirroring()
        watchEscape()
        islandShortcut.onToggle = { [weak self] in
            guard NSApp.modalWindow == nil else { return }
            self?.menuToggleIsland()
        }
        islandShortcut.start()
        accessibilityLabels()
        let n0 = CFAbsoluteTimeGetCurrent()          // stagger the first polls so launch does not run every helper at once
        startHelper()
        tMusic = 0; tAirPods = n0 - 119; tFiles = n0; tVolume = n0; tBattery = n0     // what plays at once, AirPods a second later
        tPasteSweep = n0 - 6 * 3600 + 60         // old pasted files are swept a minute in, after renamed ones have been found again
    }
}
