// Appended after AppTests.swift by run.sh (it uses makeTestApp() and the other helpers defined there).

// Never read or write the real preferences from here.
let testSuite = "com.kusbeoms.NotchIsland.tests"
Settings.store = UserDefaults(suiteName: testSuite)!
Settings.store.removePersistentDomain(forName: testSuite)

// Pomodoro: a finished phase starts the next one by itself and says so with a short alert; it never parks on a finished card.
let pomodoroApp = makeTestApp()
pomodoroApp.timer.startPomodoro(PomodoroConfig())
pomodoroApp.syncActivities()
assert(pomodoroApp.isActive(.timer) && pomodoroApp.timer.pomodoro?.phase == .work)
pomodoroApp.populate(pomodoroApp.c, bn: nil, kind: .timer)
assert(pomodoroApp.c.tLabel.stringValue == "집중 1/4")
pomodoroApp.timer.target = 0                                 // the work phase is over
pomodoroApp.step()
assert(pomodoroApp.timer.pomodoro?.phase == .rest && pomodoroApp.timer.running && !pomodoroApp.timer.finished)
assert(pomodoroApp.timer.target == 5 * 60 && pomodoroApp.alertText == "휴식 5분")
assert(pomodoroApp.selected != .timer)                        // the card is not taken over
pomodoroApp.populate(pomodoroApp.c, bn: nil, kind: .timer)
pomodoroApp.refreshSlots()
assert(pomodoroApp.c.tLabel.stringValue == "휴식")
assert((pomodoroApp.slotItems[.timer]?.icon as? TimerRing)?.pomodoro == .rest)
assert(pomodoroApp.activityName(.timer).hasPrefix("포모도로 휴식"))
pomodoroApp.timerCancelTapped()                              // cancel ends the whole set
assert(pomodoroApp.timer.pomodoro == nil && !pomodoroApp.timer.started)
pomodoroApp.refreshSlots()
assert((pomodoroApp.slotItems[.timer]?.icon as? TimerRing)?.pomodoro == nil)

// A plain countdown still stops on the finished card, as before.
let plainApp = makeTestApp()
plainApp.timer.startCountdown(minutes: 1)
plainApp.timer.target = 0
plainApp.step()
assert(plainApp.timer.pomodoro == nil && !plainApp.timer.running && plainApp.timer.finished && plainApp.selected == .timer)

print("Pomodoro app wiring checks passed")

// Microphone / camera: an activity while something records, with the generic info card; gone when it stops or is switched off.
let privacyApp = makeTestApp()
privacyApp.syncActivities()
assert(!privacyApp.isActive(.privacy) && privacyApp.acts.isEmpty)
privacyApp.privacy = PrivacyState(mic: true, camera: false, micApps: ["Zoom"])
privacyApp.syncActivities()
assert(privacyApp.isActive(.privacy) && privacyApp.acts == [.privacy])
assert(privacyApp.bodyFor(.privacy) == .info)
privacyApp.selected = .privacy; privacyApp.pinned = true
assert(privacyApp.body == .info)
privacyApp.populate(privacyApp.c, bn: nil, kind: .privacy)
assert(privacyApp.c.iTitle.stringValue == "마이크 사용 중" && privacyApp.c.iSub.stringValue == "Zoom")
assert(privacyApp.c.iIconName == "mic.fill" && !privacyApp.c.infoShowsBar)
privacyApp.refreshSlots()
assert(privacyApp.slotItems[.privacy]?.icon.identifier?.rawValue == "mic.fill")
assert(privacyApp.activityName(.privacy) == "마이크 사용 중: Zoom")
privacyApp.privacy = PrivacyState(mic: true, camera: true, micApps: ["Zoom"])         // the camera takes over the glyph and colour
privacyApp.populate(privacyApp.c, bn: nil, kind: .privacy)
privacyApp.refreshSlots()
assert(privacyApp.c.iTitle.stringValue == "카메라·마이크 사용 중" && privacyApp.c.iIconName == "video.fill")
assert(privacyApp.privacyColor == bannerGreen && privacyApp.slotItems[.privacy]?.icon.identifier?.rawValue == "video.fill")
Settings.setBool(Settings.Key.privacy, false)                                           // switched off in the settings window
privacyApp.syncActivities()
assert(!privacyApp.isActive(.privacy) && privacyApp.acts.isEmpty)
Settings.setBool(Settings.Key.privacy, true)
privacyApp.privacy = PrivacyState()                                                     // it stopped
privacyApp.syncActivities()
assert(privacyApp.acts.isEmpty)

print("Microphone / camera app wiring checks passed")

// Calendar: an event 4 minutes away becomes an activity and gets one alert; it goes away when the events do or it is switched off.
let calendarApp = makeTestApp()
calendarApp.syncActivities()
assert(!calendarApp.isActive(.calendar) && calendarApp.acts.isEmpty)
let soon = CalendarEvent(id: "t", title: "디자인 리뷰", location: "회의실 3",
                         start: Date().addingTimeInterval(4 * 60), end: Date().addingTimeInterval(64 * 60))
calendarApp.calendarEvents = [soon]
calendarApp.pollCalendar()
assert(calendarApp.isActive(.calendar) && calendarApp.acts == [.calendar] && calendarApp.bodyFor(.calendar) == .info)
assert(calendarApp.alertText == "4분 후 · 디자인 리뷰" && calendarApp.calendarAlerted.contains("t"))
calendarApp.alertText = nil
calendarApp.pollCalendar()
assert(calendarApp.alertText == nil)                                                    // one alert per event
calendarApp.selected = .calendar; calendarApp.pinned = true
assert(calendarApp.body == .info)
calendarApp.populate(calendarApp.c, bn: nil, kind: .calendar)
assert(calendarApp.c.iTitle.stringValue == "디자인 리뷰" && calendarApp.c.iIconName == "calendar")
assert(calendarApp.c.iTrail.stringValue == "4분" && calendarApp.c.iSub.stringValue.hasSuffix(" · 회의실 3") && !calendarApp.c.infoShowsBar)
calendarApp.refreshSlots()
assert((calendarApp.slotItems[.calendar]?.detail as? NSTextField)?.stringValue == "4분")
assert(calendarApp.activityName(.calendar) == "일정: 디자인 리뷰 (4분)")
Settings.setBool(Settings.Key.calendar, false)
calendarApp.syncActivities()
assert(!calendarApp.isActive(.calendar) && calendarApp.acts.isEmpty)                  // switched off in the settings window
Settings.setBool(Settings.Key.calendar, true)
calendarApp.syncActivities()
assert(calendarApp.acts == [.calendar])
calendarApp.calendarEvents = []                                                         // the event is gone
calendarApp.pollCalendar()
assert(calendarApp.acts.isEmpty)

print("Calendar app wiring checks passed")

// Transfers: a published download becomes an activity with a progress card, and disappears when it ends.
let transferApp = makeTestApp()
let transferDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ni-feature-transfer-\(getpid())")
try! FileManager.default.createDirectory(at: transferDir, withIntermediateDirectories: true)
transferApp.transferMonitor.start(folders: [transferDir])
let download = Progress(totalUnitCount: 100)
download.kind = .file; download.fileOperationKind = .downloading
download.fileURL = transferDir.appendingPathComponent("movie.mp4.crdownload")
download.publish()
RunLoop.main.run(until: Date().addingTimeInterval(0.6))
transferApp.syncActivities()
assert(transferApp.transferMonitor.transfers.count == 1)
let transferID = transferApp.transferMonitor.transfers[0].id
assert(transferApp.isActive(.transfer(transferID)) && transferApp.acts == [.transfer(transferID)])
download.completedUnitCount = 40
RunLoop.main.run(until: Date().addingTimeInterval(0.4))                                 // the new value reaches the subscriber
transferApp.selected = .transfer(transferID); transferApp.pinned = true
assert(transferApp.body == .info)
transferApp.populate(transferApp.c, bn: nil, kind: .transfer(transferID))
assert(transferApp.c.iTitle.stringValue == "movie.mp4" && transferApp.c.iTrail.stringValue == "40%")
assert(transferApp.c.iIconName == "arrow.down.circle.fill" && transferApp.c.infoShowsBar && transferApp.c.iBar.fraction == 0.4)
assert(transferApp.c.iSub.stringValue.hasPrefix("다운로드 중"))
_ = transferApp.slotItem(.transfer(transferID))
transferApp.refreshSlots()
assert((transferApp.slotItems[.transfer(transferID)]?.detail as? NSTextField)?.stringValue == "40%")
assert(transferApp.activityName(.transfer(transferID)) == "다운로드 중: movie.mp4 40%")
Settings.setBool(Settings.Key.downloads, false)                                         // switched off in the settings window
transferApp.syncActivities()
assert(transferApp.acts.isEmpty)
Settings.setBool(Settings.Key.downloads, true)
transferApp.syncActivities()
assert(transferApp.acts == [.transfer(transferID)])
download.completedUnitCount = 100
download.unpublish()
RunLoop.main.run(until: Date().addingTimeInterval(0.6))
transferApp.syncActivities()
assert(transferApp.transferMonitor.transfers.isEmpty && transferApp.acts.isEmpty)
assert(transferApp.slotItems[.transfer(transferID)] == nil)                             // its views are released with it
transferApp.transferMonitor.stop()
try? FileManager.default.removeItem(at: transferDir)

print("Transfer app wiring checks passed")

// Sensor gestures through the real App paths (covering = sensorTouchBegan, uncovering = sensorTouchEnded).
func sensorSpin(_ seconds: Double, _ app: App) {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); app.sensorTick() }     // what step() does each pass
}
Settings.sensorGestureMap = [:]

// defaults, closed with something running: reacts at once, held 0.3s it opens on the first activity
let sensorApp = makeTestApp()
sensorApp.timer.startStopwatch(); sensorApp.syncActivities()
assert(sensorApp.sensorContext == .closed && !sensorApp.pinned)
sensorApp.sensorTouchBegan()
assert(sensorApp.pressing && !sensorApp.pinned)
sensorSpin(0.45, sensorApp)
assert(sensorApp.pinned && sensorApp.selected == .timer && !sensorApp.pressing)
sensorApp.sensorTouchEnded()
assert(sensorApp.pinned)                                                                  // letting go does not close it

// defaults, open on a non-music, non-stopwatch card (a countdown): covering closes it at once, the countdown is untouched
let countApp = makeTestApp()
countApp.timer.startCountdown(minutes: 5); countApp.syncActivities()
countApp.selected = .timer; countApp.pinned = true
assert(countApp.sensorContext == .openOther)
countApp.sensorTouchBegan()
assert(!countApp.pinned && countApp.timer.running && countApp.timer.mode == .countdown)
countApp.sensorTouchEnded()
sensorSpin(0.5, countApp)
assert(countApp.timer.running)                                                            // nothing else fired later

// defaults, open on the stopwatch card: short = pause / resume (after the double-cover window), long = close, double = off
assert(sensorApp.sensorContext == .openStopwatch && sensorApp.timer.running)
sensorApp.sensorTouchBegan(); assert(sensorApp.pinned && sensorApp.timer.running)         // touching does nothing yet
sensorApp.sensorTouchEnded(); assert(sensorApp.timer.running)                              // waits for a possible second cover
sensorSpin(0.5, sensorApp)
assert(!sensorApp.timer.running && sensorApp.timer.started && sensorApp.pinned && sensorApp.sensorContext == .openStopwatch)   // paused, still a started stopwatch
sensorApp.syncActivities()
assert(sensorApp.acts.contains(.timer) && sensorApp.sensorContext == .openStopwatch)       // its card is still there
let pausedAt = sensorApp.timer.elapsed
sensorApp.sensorTouchBegan(); sensorApp.sensorTouchEnded()
sensorSpin(0.5, sensorApp)
assert(sensorApp.timer.running && sensorApp.timer.elapsed >= pausedAt && sensorApp.pinned)  // resumed
sensorApp.sensorTouchBegan()                                                              // long cover: closes, does not pause
sensorSpin(0.7, sensorApp)
assert(!sensorApp.pinned && sensorApp.timer.running)
sensorApp.sensorTouchEnded()
sensorSpin(0.5, sensorApp)
assert(!sensorApp.pinned && sensorApp.timer.running)                                      // no late pause from the release

let offApp = makeTestApp()
offApp.timer.startStopwatch(); offApp.syncActivities()
offApp.selected = .timer; offApp.pinned = true
offApp.sensorTouchBegan(); offApp.sensorTouchEnded()
offApp.sensorTouchBegan(); offApp.sensorTouchEnded()                                      // double cover: turned off
assert(!offApp.timer.started && !offApp.timer.running)
sensorSpin(0.5, offApp)
assert(!offApp.timer.started)                                                             // the first cover did not pause / resume it on its own
offApp.syncActivities()
assert(!offApp.acts.contains(.timer) && offApp.sensorContext != .openStopwatch)

// a paused stopwatch can be turned off too
let pausedOff = makeTestApp()
pausedOff.timer.startStopwatch(); pausedOff.timer.toggle(); pausedOff.syncActivities()
pausedOff.selected = .timer; pausedOff.pinned = true
assert(pausedOff.timer.started && !pausedOff.timer.running && pausedOff.sensorContext == .openStopwatch)
pausedOff.sensorTouchBegan(); pausedOff.sensorTouchEnded()
pausedOff.sensorTouchBegan(); pausedOff.sensorTouchEnded()
assert(!pausedOff.timer.started)

// the stopwatch gestures can be changed like any other (here: a short cover closes)
Settings.sensorGestureMap = [SensorGestureMap.key(.openStopwatch, .tap): SensorAction.closeIsland.rawValue]
let remapApp = makeTestApp()
remapApp.timer.startStopwatch(); remapApp.syncActivities()
remapApp.selected = .timer; remapApp.pinned = true
remapApp.sensorTouchBegan(); remapApp.sensorTouchEnded()
sensorSpin(0.5, remapApp)
assert(!remapApp.pinned && remapApp.timer.running)
Settings.sensorGestureMap = [:]

// defaults, closed and quick: nothing opens
let quickApp = makeTestApp()
quickApp.timer.startStopwatch(); quickApp.syncActivities()
quickApp.sensorTouchBegan(); quickApp.sensorTouchEnded()
sensorSpin(0.5, quickApp)
assert(!quickApp.pinned && !quickApp.pressing)

// a configured short cover on the closed island: it acts on release, and a hold still opens
Settings.sensorGestureMap = [SensorGestureMap.key(.closed, .tap): SensorAction.toggleTimer.rawValue]
let tapApp = makeTestApp()
tapApp.timer.startStopwatch(); tapApp.syncActivities()
assert(tapApp.timer.running)
tapApp.sensorTouchBegan(); tapApp.sensorTouchEnded()
assert(!tapApp.timer.running && !tapApp.pinned)                                           // paused by the tap
tapApp.sensorTouchBegan()
sensorSpin(0.45, tapApp)
tapApp.sensorTouchEnded()
assert(tapApp.pinned && tapApp.timer.started && !tapApp.timer.running)                    // the hold opened it, no extra tap action

// a double cover on an open island runs its action and does not also close it
Settings.sensorGestureMap = [SensorGestureMap.key(.openOther, .doubleTap): SensorAction.toggleTimer.rawValue]
let doubleApp = makeTestApp()
doubleApp.timer.startCountdown(minutes: 5); doubleApp.syncActivities()
doubleApp.selected = .timer; doubleApp.pinned = true
assert(doubleApp.sensorContext == .openOther && doubleApp.timer.running)
doubleApp.sensorTouchBegan(); doubleApp.sensorTouchEnded()
doubleApp.sensorTouchBegan(); doubleApp.sensorTouchEnded()
assert(!doubleApp.timer.running && doubleApp.pinned)
sensorSpin(0.5, doubleApp)
assert(doubleApp.pinned)                                                                  // no late "close" from the first cover
// ... while a single cover now closes after the double-tap window
doubleApp.sensorTouchBegan(); doubleApp.sensorTouchEnded()
assert(doubleApp.pinned)
sensorSpin(0.5, doubleApp)
assert(!doubleApp.pinned)

// actions with nothing to act on do nothing
Settings.sensorGestureMap = [SensorGestureMap.key(.closed, .hold): SensorAction.nextTrack.rawValue]
let noMediaApp = makeTestApp()
noMediaApp.timer.startStopwatch(); noMediaApp.syncActivities()
noMediaApp.sensorTouchBegan()
sensorSpin(0.45, noMediaApp)
noMediaApp.sensorTouchEnded()
assert(!noMediaApp.pinned)                                                                 // hold remapped away from "open"
Settings.sensorGestureMap = [:]

print("Sensor gesture app wiring checks passed")

// A system-started alert waits while the user is busy, then shows; a finished timer does not pop the card open under the user's hands
let quietApp = makeTestApp()
var shown = 0
quietApp.inputIdleSeconds = { 0.4 }
quietApp.whenQuiet { shown += 1; return true }
quietApp.runDeferredAlerts()
assert(shown == 0 && quietApp.deferredAlerts.count == 1)
quietApp.inputIdleSeconds = { 5 }
quietApp.runDeferredAlerts()
assert(shown == 1 && quietApp.deferredAlerts.isEmpty)
quietApp.whenQuiet { shown += 1; return true }
assert(shown == 2)                                                     // idle already: at once
let busyTimerApp = makeTestApp()
busyTimerApp.inputIdleSeconds = { 0.2 }
busyTimerApp.timer.startCountdown(minutes: 1); busyTimerApp.timer.target = 0
busyTimerApp.syncActivities()
busyTimerApp.step()
assert(busyTimerApp.timer.finished && !busyTimerApp.timer.running && !busyTimerApp.pinned && busyTimerApp.deferredAlerts.count == 1)
busyTimerApp.inputIdleSeconds = { 9 }
busyTimerApp.step()
assert(busyTimerApp.pinned && busyTimerApp.selected == .timer)
print("Deferred alert checks passed")

// Dragging the pointer past the threshold while pressing ends the long-press: it does not open the island half a second later
let dragApp = makeTestApp()
dragApp.timer.startStopwatch(); dragApp.syncActivities()
dragApp.pressBegan()
assert(dragApp.pressing && dragApp.longPressTimer != nil)
dragApp.view.onPressMoved = { [weak dragApp] in dragApp?.pressMoved() }
dragApp.view.onPressMoved?()
assert(!dragApp.pressing && dragApp.longPressTimer == nil)
dragApp.pressEnded(inside: true)
assert(!dragApp.pinned)                                                // not a tap either
assert(FileDragView.dragThreshold == 4)
print("Press drag threshold checks passed")

// A4: switching every gesture off and on again leaves no stale cover behind (no phantom hold, no tap)
Settings.sensorGestureMap = [:]
let resetApp = makeTestApp()
resetApp.lightBase = 400; resetApp.ambient = 400; resetApp.darkLatched = true; resetApp.lux = 1; resetApp.dropSince = Date()
_ = resetApp.sensorRecognizer.down(at: hardwareSeconds(), context: .closed, map: SensorGestureMap())
resetApp.pressing = true
resetApp.resetSensorState()
assert(!resetApp.darkLatched && resetApp.lux == -1 && resetApp.dropSince == nil && resetApp.recoveredSince == nil)
assert(resetApp.lightBase == -1 && resetApp.ambient == -1 && resetApp.sensorRecognizer.isIdle && !resetApp.pressing)
resetApp.timer.startStopwatch(); resetApp.syncActivities()
sensorSpin(0.6, resetApp)
assert(!resetApp.pinned)                                                                  // the cancelled cover never matures into an open

// A5: queued alerts re-check the state, run one at a time and in order
let queueApp = makeTestApp()
var order: [Int] = []
queueApp.inputIdleSeconds = { 0 }
queueApp.whenQuiet { order.append(1); return true }
queueApp.whenQuiet { order.append(2); return true }
queueApp.whenQuiet { order.append(3); return false }                                       // stale: dropped without showing
queueApp.whenQuiet { order.append(4); return true }
assert(order.isEmpty && queueApp.deferredAlerts.count == 4)
queueApp.inputIdleSeconds = { 10 }
queueApp.runDeferredAlerts()
assert(order == [1] && queueApp.deferredAlerts.count == 3)                                  // one per pass
queueApp.alertText = "on screen"; queueApp.alertUntil = Date().addingTimeInterval(5)
queueApp.runDeferredAlerts()
assert(order == [1])                                                                       // waits while an alert is showing
queueApp.alertText = nil
queueApp.runDeferredAlerts()
assert(order == [1, 2] && queueApp.deferredAlerts.count == 2)
queueApp.runDeferredAlerts()
assert(order == [1, 2, 3, 4] && queueApp.deferredAlerts.isEmpty)                            // the stale one is skipped on the spot
// a finished timer that was restarted before its turn is not announced
let staleApp = makeTestApp()
staleApp.inputIdleSeconds = { 0 }
staleApp.timer.startCountdown(minutes: 1); staleApp.timer.target = 0
staleApp.syncActivities(); staleApp.step()
assert(staleApp.deferredAlerts.count == 1 && staleApp.timer.finished)
staleApp.timer.reset()                                                                     // cancelled meanwhile
staleApp.inputIdleSeconds = { 10 }
staleApp.step()
assert(staleApp.deferredAlerts.isEmpty && !staleApp.pinned && staleApp.selected == nil)
// A9: cancelling a press also drops the sensor's pending touch and the pop-out
let cancelApp = makeTestApp()
cancelApp.timer.startStopwatch(); cancelApp.syncActivities()
_ = cancelApp.sensorRecognizer.down(at: hardwareSeconds(), context: .closed, map: SensorGestureMap())
cancelApp.popUntil = Date().addingTimeInterval(5); cancelApp.lyricsHoldFired = true
cancelApp.cancelPress()
assert(cancelApp.sensorRecognizer.isIdle && cancelApp.popUntil <= Date() && !cancelApp.lyricsHoldFired)
print("Sensor reset, queued alert and press cancel checks passed")

// B: mirroring the built-in display takes the island off screen and back; its state keeps running and nothing shows meanwhile
Settings.sensorGestureMap = [:]
let mirroredList = [DisplayMirrorInfo(id: 1, isBuiltin: true, inMirrorSet: true, mirrorsDisplay: 0), DisplayMirrorInfo(id: 2, isBuiltin: false, inMirrorSet: true, mirrorsDisplay: 1)]
let plainList = [DisplayMirrorInfo(id: 1, isBuiltin: true, inMirrorSet: false, mirrorsDisplay: 0)]
let mirrorApp = makeTestApp()
mirrorApp.timer.startStopwatch(); mirrorApp.syncActivities()
mirrorApp.selected = .timer; mirrorApp.pinned = true; mirrorApp.shape = .expanded
mirrorApp.mirrorInfo = { mirroredList }
mirrorApp.pressing = true; mirrorApp.dragActive = true; mirrorApp.hudUntil = Date().addingTimeInterval(5)
mirrorApp.applyMirroring()
assert(mirrorApp.mirrorHidden && mirrorApp.windowsHidden && !mirrorApp.panel.isVisible)
assert(!mirrorApp.pressing && !mirrorApp.dragActive && mirrorApp.hudUntil <= Date())
assert(mirrorApp.desiredShape() == .collapsed && mirrorApp.pinned)                         // nothing is drawn, the pinned card is remembered
assert(!mirrorApp.stepNeedsFullRate)                                                       // no 60 Hz loop for an invisible island
assert(!mirrorApp.handleMediaKey(0, true, false))                                           // volume keys go to the system (and its HUD)
mirrorApp.showBanner(.battery(title: "x", level: 80, color: .white)); assert(mirrorApp.banner == nil)
mirrorApp.trackFileDrag(NSPoint(x: 0, y: 0)); assert(!mirrorApp.dragActive && !mirrorApp.dragNear)
mirrorApp.showAlert("hidden", seconds: 3)
assert(mirrorApp.alertText == nil)                                                          // no alert for an invisible island
mirrorApp.inputIdleSeconds = { 0 }
mirrorApp.whenQuiet { true }
assert(mirrorApp.deferredAlerts.count == 1)                                                 // queued until it is back
mirrorApp.deferredAlerts[0].since = .distantPast
mirrorApp.runDeferredAlerts()
assert(mirrorApp.deferredAlerts.count == 1 && mirrorApp.timer.running)                      // the timer itself keeps running
// a list that cannot be read keeps the state (no flash of the island)
mirrorApp.mirrorInfo = { nil }; mirrorApp.applyMirroring()
assert(mirrorApp.mirrorHidden && mirrorApp.windowsHidden)
mirrorApp.mirrorInfo = { [] }; mirrorApp.applyMirroring()
assert(mirrorApp.mirrorHidden)
// switching the setting off brings it back at once, through settingsChanged
mirrorApp.mirrorInfo = { mirroredList }
Settings.setBool(Settings.Key.hideMirroring, false)
mirrorApp.settingsChanged()
assert(!mirrorApp.mirrorHidden && !mirrorApp.windowsHidden)
assert(mirrorApp.deferredAlerts[0].since > Date().addingTimeInterval(-5))                   // the wait starts when it is visible again
mirrorApp.runDeferredAlerts()
assert(mirrorApp.deferredAlerts.count == 1)                                                 // the user is typing: not shown the instant it returns
mirrorApp.inputIdleSeconds = { 10 }
mirrorApp.runDeferredAlerts()
assert(mirrorApp.deferredAlerts.isEmpty)
Settings.setBool(Settings.Key.hideMirroring, true)
mirrorApp.mirrorInfo = { plainList }
mirrorApp.applyMirroring()
assert(!mirrorApp.mirrorHidden)
// the lock state is asked from the session, not from the notice; a locked screen hides the windows too
let screenLockApp = makeTestApp()
screenLockApp.lockProbe = { true }
screenLockApp.applyLockState()
assert(screenLockApp.screenLocked && screenLockApp.windowsHidden && screenLockApp.islandSuppressed)
screenLockApp.lockProbe = { false }
screenLockApp.applyLockState()
assert(!screenLockApp.screenLocked && !screenLockApp.windowsHidden)
// queued alerts are capped
let alertCapApp = makeTestApp()
alertCapApp.inputIdleSeconds = { 0 }
for _ in 0..<9 { alertCapApp.whenQuiet { true } }
assert(alertCapApp.deferredAlerts.count == 5)
// every gesture off (or the island hidden): the sensor is dropped, even with the test light value in place
Settings.sensorGestureMap = [:]
let sensorOffApp = makeTestApp()
sensorOffApp.step()
assert(sensorOffApp.sensorWasOn && sensorOffApp.lux == 1000)
var allOff: [String: String] = [:]
for c in SensorContext.allCases { for g in SensorGesture.allCases { allOff[SensorGestureMap.key(c, g)] = SensorAction.none.rawValue } }
Settings.sensorGestureMap = allOff
sensorOffApp.tSensorConfig = 0
sensorOffApp.step()
assert(!sensorOffApp.sensorWasOn && sensorOffApp.lux == -1 && !sensorOffApp.darkLatched)
Settings.sensorGestureMap = [:]
print("Mirroring checks passed")

// The menu switch cancels a tap waiting for a second cover and persists independently of the gesture map.
do {
    let map = [
        SensorGestureMap.key(.closed, .tap): SensorAction.toggleTimer.rawValue,
        SensorGestureMap.key(.closed, .doubleTap): SensorAction.cancelTimer.rawValue,
    ]
    Settings.sensorGestureMap = map
    let app = makeTestApp()
    NotificationCenter.default.addObserver(app, selector: #selector(App.settingsChanged), name: Settings.changed, object: nil)
    defer { NotificationCenter.default.removeObserver(app, name: Settings.changed, object: nil) }
    let menu = NSMenu()
    func sensorMenuItem() -> NSMenuItem {
        app.menuNeedsUpdate(menu)
        return menu.items.first { $0.action == #selector(App.menuToggleSensorTouch) }!
    }
    func toggleSensor(_ item: NSMenuItem) {
        let sent = NSApp.sendAction(item.action!, to: item.target, from: item)
        assert(sent)
    }

    let enabledItem = sensorMenuItem()
    assert(enabledItem.state == .on)
    app.timer.startStopwatch(); app.syncActivities()
    app.step()
    app.sensorTouchBegan(); app.sensorTouchEnded()
    assert(app.sensorWasOn && !app.sensorRecognizer.isIdle && app.timer.running)

    toggleSensor(enabledItem)
    assert(!app.sensorWasOn && app.lux == -1 && app.sensorRecognizer.isIdle)
    let disabledItem = sensorMenuItem()
    assert(disabledItem.state == .off && Settings.sensorGestureMap == map)
    let relaunched = makeTestApp()
    relaunched.simLux = 1
    relaunched.step()
    assert(!relaunched.sensorWasOn && !relaunched.darkLatched && relaunched.lux == -1)
    app.simLux = 1
    app.step()
    assert(!app.darkLatched && app.timer.running)

    app.simLux = 1000
    toggleSensor(disabledItem)
    assert(sensorMenuItem().state == .on && Settings.sensorGestureMap == map)
    app.step(); app.step()
    assert(app.sensorWasOn && app.lux == 1000)
    sensorSpin(0.5, app)
    assert(app.timer.running)
    app.sensorTouchBegan(); app.sensorTouchEnded()
    sensorSpin(0.5, app)
    assert(app.timer.started && !app.timer.running)                      // the original custom tap works again
}
Settings.sensorGestureMap = [:]
print("Sensor menu toggle checks passed")

// Holding the empty notch keeps it popped out; Command-V then saves the text as a file in the pocket. Its card's "view"
// shows the text large until a click.
let noteApp = makeTestApp()
noteApp.pasteNote("ignored")
assert(noteApp.files.isEmpty)                        // only while held
noteApp.pressBegan()
noteApp.popUntil = .distantPast
noteApp.pressMoved()
assert(noteApp.idleHold == .pointer && noteApp.desiredShape() == .pressed)
noteApp.pressEnded(inside: true)
assert(noteApp.idleHold == nil && !noteApp.islandHeld && noteApp.desiredShape() == .collapsed)
noteApp.pressBegan()
noteApp.pasteNote("\n  \n")
assert(noteApp.files.isEmpty && noteApp.idleHold != nil)
noteApp.pasteNote("hello\nworld\n")
noteApp.pressEnded(inside: true)
assert(noteApp.files.count == 1 && noteApp.note == nil && noteApp.idleHold == nil && noteApp.desiredShape() == .activity)
let pastedFile = noteApp.files[0]
assert(noteApp.isPasted(pastedFile) && pastedFile.pathExtension == "txt")
assert((try? String(contentsOf: pastedFile, encoding: .utf8)) == "hello\nworld\n")
// held again, now that something is there: a second paste adds another, and the release does not open the island
noteApp.pressBegan()
noteApp.pasteNote("둘째 글\n더 긴 내용")
noteApp.pressEnded(inside: true)
assert(noteApp.files.count == 2 && noteApp.files[1] != pastedFile && !noteApp.pinned && !noteApp.islandHeld)
// its card: the first line under the name; "view" takes the place of "show in Finder"
noteApp.selected = .file(pastedFile); noteApp.pinned = true; noteApp.refreshUI(); noteApp.applyShape(); noteApp.refreshUI()
assert(noteApp.body == .file && noteApp.c.fileIsPasted && noteApp.c.fSub.stringValue == "hello")
assert(noteApp.c.fViewB.alphaValue == 1 && noteApp.c.fOpenB.alphaValue == 1 && noteApp.c.fRevealB.alphaValue == 0)
noteApp.c.cards[.file]!.needsLayout = true; noteApp.c.cards[.file]!.layoutSubtreeIfNeeded()
assert(noteApp.c.fViewB.frame.maxX < noteApp.c.fOpenB.frame.minX && noteApp.c.fOpenB.frame.maxX < noteApp.c.fRemoveB.frame.minX)
assert(noteApp.keyboardControls == [noteApp.c.fViewB, noteApp.c.fOpenB, noteApp.c.fRemoveB])
noteApp.viewFileTapped()
assert(noteApp.note == "hello\nworld" && noteApp.body == .note && noteApp.desiredShape() == .expanded)
assert(noteApp.dismissIsland() && noteApp.note != nil)       // outside click / Esc leave it
noteApp.pinned = true
noteApp.pressBegan()
noteApp.pressEnded(inside: true)
noteApp.refreshUI()
assert(noteApp.note == nil && noteApp.body == .file)         // a click on the text goes back to the card
// a very long text is cut in the view, not in the file
assert(noteApp.viewerText(String(repeating: "가", count: NoteView.limit + 5)).count == NoteView.limit + 1)
// removing a pasted file discards our copy of it
noteApp.removeFileTapped()
assert(noteApp.files.count == 1 && !FileManager.default.fileExists(atPath: pastedFile.path))
// an ordinary file keeps "open" and "show in Finder"
let plain = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ni-plain-\(getpid()).txt")
try! "x".write(to: plain, atomically: true, encoding: .utf8)
noteApp.fileAdd([plain]); noteApp.selected = .file(plain); noteApp.pinned = true; noteApp.refreshUI(); noteApp.applyShape(); noteApp.refreshUI()
assert(!noteApp.c.fileIsPasted && noteApp.c.fViewB.alphaValue == 0 && noteApp.c.fRevealB.alphaValue == 1)
noteApp.viewFileTapped()
assert(noteApp.note == nil)
try? FileManager.default.removeItem(at: plain)
try? FileManager.default.removeItem(at: noteApp.pasteDirectory)
noteApp.files = []; noteApp.pinned = false; noteApp.syncActivities(); noteApp.refreshUI(); noteApp.applyShape()
assert(noteApp.shape == .collapsed)
noteApp.sensorTouchBegan()
assert(noteApp.idleHold != nil)
noteApp.sensorTouchEnded()
assert(noteApp.idleHold == nil)
// a file dragged out leaves the pocket, unless Command was held (or the drop was refused)
assert(FileDragView.leavesPocket(.copy, modifiers: []) && FileDragView.leavesPocket(.generic, modifiers: [.option]))
assert(!FileDragView.leavesPocket(.copy, modifiers: [.command]) && !FileDragView.leavesPocket(.copy, modifiers: [.command, .option]))
assert(!FileDragView.leavesPocket([], modifiers: []))
print("Pasted note checks passed")

// Springs are solved exactly: the motion does not depend on the frame rate, closing never overshoots, opening bounces a little.
var coarse = SpringV(), smooth = SpringV()
coarse.tgt = 100; smooth.tgt = 100
for _ in 0..<15 { coarse.step(1.0 / 30, SpringSpec.open.stiffness, SpringSpec.open.friction) }
for _ in 0..<60 { smooth.step(1.0 / 120, SpringSpec.open.stiffness, SpringSpec.open.friction) }
assert(abs(coarse.cur - smooth.cur) < 0.001 && abs(coarse.vel - smooth.vel) < 0.01)
var closing = SpringV(); closing.jump(100); closing.tgt = 0
var lowest: CGFloat = 100
for _ in 0..<240 { closing.step(1.0 / 120, SpringSpec.close.stiffness, SpringSpec.close.friction); lowest = min(lowest, closing.cur) }
assert(lowest >= -0.0001 && closing.settled)
var bouncy = SpringV(); bouncy.tgt = 100
var highest: CGFloat = 0
for _ in 0..<240 { bouncy.step(1.0 / 120, SpringSpec.open.stiffness, SpringSpec.open.friction); highest = max(highest, bouncy.cur) }
assert(highest > 100.5 && highest < 105 && bouncy.settled)
print("Spring checks passed")

// Files: what kind they are decides their tile, and the tag beside the notch.
func kind(_ path: String, directory: Bool = false) -> FileKind { FileKind.of(URL(fileURLWithPath: path), isDirectory: directory) }
assert(kind("/x/a.PDF") == .pdf && kind("/x/회의.hwp") == .word && kind("/x/p.jpeg") == .image && kind("/x/m.mov") == .video)
assert(kind("/x/Calculator.app", directory: true) == .app && kind("/x/프로젝트", directory: true) == .folder)
assert(kind("/x/old.pages", directory: true) == .word && kind("/x/firmware.bin") == .other)
assert(FileKind.pdf.tag(for: URL(fileURLWithPath: "/x/a.pdf")) == "PDF" && FileKind.word.tag(for: URL(fileURLWithPath: "/x/a.pages")) == "PAGES")
assert(FileKind.folder.tag(for: URL(fileURLWithPath: "/x/f")) == "폴더" && FileKind.other.tag(for: URL(fileURLWithPath: "/x/README")) == "파일")
let tileApp = makeTestApp()
tileApp.fileAdd([URL(fileURLWithPath: "/tmp/ni-tile-\(getpid()).xlsx")])
let tileItem = tileApp.slotItem(.file(tileApp.files[0]))!
tileApp.refreshSlots()
assert((tileItem.icon as? FilePreviewView)?.kind == .sheet && (tileItem.detail as? NSTextField)?.stringValue == "XLSX")
tileApp.fileRemove(tileApp.files[0])
print("File tile checks passed")

// Pinning: the pointer on the notch of a pinned open island offers it (dashes, a slight swell), a press stretches the dashes
// and swells it more, the release pins (a solid line; the swell holds until it closes, then lets go). Pressing again loosens,
// releasing unpins and offers again; leaving, a HUD or hiding draws nothing.
let pinApp = makeTestApp()
var onNotch = false
pinApp.notchPointerProbe = { onNotch }
pinApp.timer.startStopwatch(); pinApp.syncActivities()
pinApp.selected = .timer; pinApp.pinned = true; pinApp.applyShape()
assert(pinApp.shape == .expanded && pinApp.pinOutlineState == .hidden && pinApp.expandedSwell == 0)
onNotch = true
pinApp.applyShape()
assert(pinApp.pinOutlineState == .offer && pinApp.expandedSwell == App.swellOffered)
pinApp.pressBegan(); pinApp.applyShape()
assert(pinApp.pinOutlineState == .pressing && !pinApp.locked && pinApp.expandedSwell == App.swellPressed)
pinApp.pressEnded(inside: true); pinApp.applyShape()
assert(pinApp.locked && pinApp.pinOutlineState == .locked && pinApp.pinOutline?.state == .locked)
if !Motion.reduce {
    assert(pinApp.pinClosing && pinApp.expandedSwell == App.swellClosing)       // taut while the line closes
    // 착 is booked for the moment the line closes, not left to a completion block (that left everything still first)
    let closes = pinApp.pinOutline!.snapAt!, now = CACurrentMediaTime()
    assert(closes > now && closes - now <= PinOutline.zipDuration)
    pinApp.pinSnapIfClosed(by: closes - 1.0 / 60)                                // the frame before: still taut
    assert(pinApp.pinClosing && pinApp.expandedSwell == App.swellClosing)
    pinApp.pinSnapIfClosed(by: closes)                                           // 착, in the frame the line closes
}
assert(!pinApp.pinClosing && pinApp.swellSuppressed && pinApp.expandedSwell == 0)
assert(!pinApp.dismissIsland())
onNotch = false; pinApp.applyShape()
assert(pinApp.pinOutlineState == .locked && !pinApp.swellSuppressed)             // the line stays while pinned
onNotch = true; pinApp.applyShape()
assert(pinApp.expandedSwell == App.swellOffered)                                 // it swells again: letting go is on offer
pinApp.pressBegan()
assert(pinApp.pinOutlineState == .loosening && pinApp.locked)
pinApp.pressEnded(inside: true); pinApp.applyShape()
assert(!pinApp.locked && !pinApp.pinClosing && pinApp.pinOutlineState == .offer && pinApp.pinOutline?.state == .offer)
assert(pinApp.expandedSwell == App.swellOffered)
pinApp.pressBegan(); pinApp.pressEnded(inside: false)                            // released elsewhere: nothing changes
assert(!pinApp.locked && pinApp.pinned && pinApp.pinOutlineState == .offer)
pinApp.pressBegan(); onNotch = false
assert(pinApp.pinOutlineState == .hidden)                                        // dragged off the notch: the offer goes
pinApp.cancelPress(); onNotch = true
assert(pinApp.pinOutlineState == .offer)                                         // a cancelled press leaves no stretch behind
pinApp.showHUD(.volume, 0.5, seconds: 5); pinApp.applyShape()
assert(pinApp.pinOutlineState == .hidden && pinApp.expandedSwell == 0)
pinApp.hudUntil = .distantPast; pinApp.refreshUI(); pinApp.applyShape()
assert(pinApp.pinOutlineState == .offer)
pinApp.togglePin()
pinApp.lockProbe = { true }; pinApp.applyLockState()                             // locked screen: gone at once
assert(pinApp.pinOutlineState == .hidden && pinApp.pinOutline?.state == .hidden && pinApp.pinOutline?.window.isVisible == false)
assert(!pinApp.pinClosing)
pinApp.lockProbe = { false }; pinApp.applyLockState()
assert(pinApp.locked && pinApp.pinOutline?.state == .locked)                     // and back, still pinned
do {   // Mission Control is told from the WindowManager's shield window; the Dock's full-screen window is there with an always-visible Dock too
    func win(_ owner: String, _ layer: Int, _ w: Double, _ h: Double) -> [String: Any] {
        [kCGWindowOwnerName as String: owner, kCGWindowLayer as String: layer,
         kCGWindowBounds as String: CGRect(x: 0, y: 0, width: w, height: h).dictionaryRepresentation]
    }
    let size = CGSize(width: 1710, height: 1112)
    let desktop = [win("Dock", 20, 1710, 1112), win("Window Server", 24, 1710, 38), win("WindowManager", -2147483624, 1710, 1112)]
    assert(!App.missionControlUp(in: desktop, screen: size))                       // Dock always shown, plain desktop
    assert(!App.missionControlUp(in: [], screen: size))
    assert(App.missionControlUp(in: desktop + [win("WindowManager", 14, 1710, 226), win("WindowManager", 19, 1710, 1112)], screen: size))
    assert(!App.missionControlUp(in: [win("WindowManager", 19, 100, 100)], screen: size))     // not full screen
}
pinApp.missionControl = true; pinApp.refreshUI()
assert(pinApp.pinOutline?.state == .hidden)
pinApp.missionControl = false; pinApp.refreshUI(); pinApp.applyShape()
assert(pinApp.pinOutline?.state == .locked)
if !Motion.reduce {
    pinApp.togglePin(); pinApp.togglePin()                                       // let go and pin again ...
    assert(pinApp.locked && pinApp.pinOutline?.snapAt != nil)
    pinApp.pressBegan()                                                          // ... pressed again before the line closed
    assert(pinApp.pinOutline?.state == .loosening && pinApp.pinOutline?.snapAt == nil)     // the 착 is taken back
    pinApp.cancelPress()
}
pinApp.togglePin(); assert(pinApp.dismissIsland()); onNotch = false; pinApp.applyShape()
assert(pinApp.pinOutlineState == .hidden && pinApp.pinOutline?.state == .hidden && pinApp.expandedSwell == 0)
// the outline is one line, left screen edge to right screen edge round the island, and the dash pattern keeps its period
let around = PinOutline.outline(island: CGRect(x: 100, y: 300, width: 200, height: 100), width: 500, height: 400, earL: true, earR: true)
assert(around.currentPoint == CGPoint(x: 500, y: 400) && around.boundingBoxOfPath.minX == 0 && around.boundingBoxOfPath.minY == 300)
for closed in [CGFloat(0), 0.45, 1] {
    let pattern = PinOutline.pattern(closed: closed)
    assert(abs(pattern[0].doubleValue + pattern[1].doubleValue - 14) < 0.0001)
}
assert(PinOutline.pattern(closed: 1)[1].doubleValue == 0)                        // closed: one line
print("Pin outline checks passed")

// Card layouts: labelled file actions (open is new), the alert's icon and second line, values in numbers, the AirPods
// percentage inside its ring, a drop zone that marches only while shown, the music times on both sides of the line.
func showCard(_ app: App, _ kind: Content.Card) {
    app.applyShape(); app.refreshUI()
    app.c.cards[kind]!.needsLayout = true; app.c.cards[kind]!.layoutSubtreeIfNeeded()
}
func fits(_ label: NSTextField) -> Bool { label.fittingSize.width <= label.frame.width + 0.5 }
let cardFile = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ni-card-\(getpid()) 회의 기록.pdf")
try! Data("x".utf8).write(to: cardFile)
let cardApp = makeTestApp()
var opened: [URL] = []
cardApp.openFile = { opened.append($0) }
cardApp.fileAdd([cardFile]); cardApp.selected = .file(cardFile); cardApp.pinned = true
showCard(cardApp, .file)
let fileButtons = [cardApp.c.fOpenB, cardApp.c.fRevealB, cardApp.c.fRemoveB]
assert(fileButtons.map(\.title) == ["열기", "Finder에서 보기", "빼기"] && fileButtons.allSatisfy(\.isEnabled))
assert(fileButtons.allSatisfy { $0.attributedTitle.size().width < $0.frame.width && cardApp.c.cards[.file]!.bounds.contains($0.frame) })
assert(cardApp.c.fOpenB.frame.maxX < cardApp.c.fRevealB.frame.minX && cardApp.c.fRevealB.frame.maxX < cardApp.c.fRemoveB.frame.minX)
assert(cardApp.c.fIcon.frame.width == 60 && cardApp.c.fIcon.frame.maxY < cardApp.c.fOpenB.frame.minY)
assert(cardApp.keyboardControls == fileButtons)
cardApp.openFileTapped()
assert(opened == [cardFile] && !cardApp.pinned)                                  // opened, and the island gets out of the way
try! FileManager.default.removeItem(at: cardFile)
cardApp.applyShape(); cardApp.selected = .file(cardFile); cardApp.pinned = true
showCard(cardApp, .file)
assert(!cardApp.c.fOpenB.isEnabled && !cardApp.c.fRevealB.isEnabled && cardApp.c.fRemoveB.isEnabled)
assert(cardApp.keyboardControls == [cardApp.c.fRemoveB] && cardApp.c.fSub.frame.height > 20)   // the long note takes two lines
cardApp.openFileTapped()
assert(opened.count == 1 && cardApp.pinned)                                      // nothing to open: the card stays
cardApp.removeFileTapped()
assert(cardApp.files.isEmpty)

let alertCardApp = makeTestApp()
alertCardApp.showAlert("휴식 5분", symbol: "cup.and.saucer.fill", tint: bannerGreen)
showCard(alertCardApp, .alert)
assert(alertCardApp.expandedExtra == 38 && alertCardApp.c.alertSymbol == "cup.and.saucer.fill" && alertCardApp.c.alertIcon.image != nil)
assert(alertCardApp.c.alertIcon.frame.maxX < alertCardApp.c.alertL.frame.minX && fits(alertCardApp.c.alertL))
alertCardApp.alertText = nil
alertCardApp.showAlert("디자인 리뷰가 5분 후에 시작됩니다 · 회의실 3 · 자료를 미리 확인하세요", symbol: "calendar")
showCard(alertCardApp, .alert)
assert(alertCardApp.expandedExtra == 56 && alertCardApp.c.alertL.frame.height == 36 && alertCardApp.c.alertSymbol == "calendar")
alertCardApp.showAlert("다운로드 완료", symbol: "checkmark.circle.fill")
assert(alertCardApp.alertSymbol == "bell.fill")                                       // merged alerts get the plain bell

let levelApp = makeTestApp()
levelApp.showHUD(.volume, 0.374, seconds: 5)
assert(levelApp.c.hValue.stringValue == "37%")
levelApp.showHUD(.volume, 0.6, muted: true, seconds: 5)
assert(levelApp.c.hValue.stringValue == "0%")
levelApp.showHUD(.brightness, 1, seconds: 5)
showCard(levelApp, .hud)
assert(levelApp.c.hValue.stringValue == "100%" && fits(levelApp.c.hValue) && levelApp.c.hBar.frame.maxX <= levelApp.c.hValue.frame.minX)

let podsApp = makeTestApp()
podsApp.showBanner(.airpods(symbol: "airpodspro", level: 100), feedback: false)
showCard(podsApp, .airpods)
assert(podsApp.c.aBattery.stringValue == "100%" && !podsApp.c.bRing.isHidden && podsApp.c.bRing.frame.contains(podsApp.c.aBattery.frame))
assert(fits(podsApp.c.aBattery) && podsApp.c.aTitle.frame.maxX < podsApp.c.bRing.frame.minX)
podsApp.showBanner(.airpods(symbol: "airpods", level: nil), feedback: false)
showCard(podsApp, .airpods)
assert(podsApp.c.bRing.isHidden && podsApp.c.aBattery.stringValue.isEmpty && podsApp.c.aState.stringValue == "연결됨 · 배터리 정보 없음")

let dropApp = makeTestApp()
dropApp.dragNear = true
showCard(dropApp, .drop)
assert(dropApp.body == .drop && dropApp.c.dropZone.isFlowing == !Motion.reduce)
assert(dropApp.c.dropZone.frame.contains(dropApp.c.dropIcon.frame) && dropApp.c.dropZone.frame.contains(dropApp.c.dropHint.frame))
dropApp.dragNear = false; dropApp.applyShape(); dropApp.refreshUI()
assert(!dropApp.c.dropZone.isFlowing)                                            // no animation left running once it is gone

let tuneApp = makeTestApp()
tuneApp.media = track(); tuneApp.selected = .media; tuneApp.pinned = true
showCard(tuneApp, .media)
assert(tuneApp.c.art.frame.width == 56 && tuneApp.c.art.frame.maxY < tuneApp.c.progress.frame.minY + 4)
assert(tuneApp.c.elapsedL.frame.maxX < tuneApp.c.progress.frame.minX && tuneApp.c.progress.frame.maxX < tuneApp.c.remainL.frame.minX)
let shortLine = tuneApp.c.progress.frame.width
var longTrack = track(artist: "long"); longTrack.duration = 3725
tuneApp.media = longTrack
showCard(tuneApp, .media)
assert(fits(tuneApp.c.remainL) && tuneApp.c.remainL.frame.width == tuneApp.c.elapsedL.frame.width && tuneApp.c.progress.frame.width <= shortLine)
print("Card layout checks passed")

// The shadow: none while resting (the island is part of the notch), under the open island, deeper under the pointer.
let shadowApp = makeTestApp()
shadowApp.attachShadow(to: shadowApp.mainP) { CGPath(rect: CGRect(origin: .zero, size: $0), transform: nil) }
shadowApp.timer.startStopwatch(); shadowApp.refreshUI(); shadowApp.applyShape()
assert(shadowApp.shape == .activity && shadowApp.mainP.shadow!.depth == .flat && ShadowView.Depth.flat.shadow.opacity == 0)
shadowApp.hoverUntil = Date().addingTimeInterval(5); shadowApp.applyShape()
assert(shadowApp.shape == .peek && shadowApp.mainP.shadow!.depth == .lifted)
shadowApp.hoverUntil = .distantPast; shadowApp.selected = .timer; shadowApp.pinned = true; shadowApp.applyShape()
assert(shadowApp.shape == .expanded && shadowApp.mainP.shadow!.depth == .floating)
shadowApp.pinned = false; shadowApp.applyShape()
assert(shadowApp.shape == .activity && shadowApp.mainP.shadow!.depth == .flat)
print("Shadow depth checks passed")

// The loop runs at full rate only while something is under way, not just because something is on screen.
let rateApp = makeTestApp()
rateApp.media = Media(title: "t", artist: "a", playing: true, duration: 100, elapsed: 1, readAt: Date(), storeID: "", bundleID: "com.apple.Music")
rateApp.refreshUI(); rateApp.applyShape(); rateApp.atRest = true
assert(rateApp.shape == .activity && !rateApp.stepNeedsFullRate)                          // music in the wings: idle rate
rateApp.selected = .media; rateApp.pinned = true; rateApp.applyShape(); rateApp.atRest = true
assert(rateApp.shape == .expanded && !rateApp.stepNeedsFullRate)                          // a resting open card too
rateApp.atRest = false; assert(rateApp.stepNeedsFullRate); rateApp.atRest = true           // while it moves
rateApp.pressing = true; assert(rateApp.stepNeedsFullRate); rateApp.pressing = false
rateApp.hudUntil = Date().addingTimeInterval(5); assert(rateApp.stepNeedsFullRate); rateApp.hudUntil = .distantPast
// what is playing: asked often while a card shows it, seldom while a player that announces changes plays in the wings
assert(rateApp.musicPollInterval == 2)
rateApp.pinned = false; rateApp.applyShape()
assert(rateApp.musicPollInterval == 10)
rateApp.media?.bundleID = "com.google.Chrome"; assert(rateApp.musicPollInterval == 3)
rateApp.media?.playing = false; assert(rateApp.musicPollInterval == 5)
rateApp.media = nil; assert(rateApp.musicPollInterval == 5)
// no app makes a sound: hardly ever asked, unless something is known to play or a card is open
rateApp.soundPlaying = false; assert(rateApp.musicPollInterval == 60)
rateApp.soundPlaying = true; assert(rateApp.musicPollInterval == 5)
rateApp.soundPlaying = false
rateApp.media = track(bundle: "com.apple.Music"); assert(rateApp.musicPollInterval == 10)
rateApp.media?.playing = false; assert(rateApp.musicPollInterval == 60)
rateApp.media = nil
// a sound that starts is looked up at once ...
rateApp.tMusic = 0; rateApp.soundChanged(true)
assert(rateApp.soundPlaying == true && rateApp.musicDebounce?.isValid == true && rateApp.tMusic > 0)
rateApp.musicDebounce?.invalidate(); rateApp.musicDebounce = nil
// ... but sounds that come and go do not ask more often than every 5s, and none is needed while something plays
rateApp.soundChanged(false); rateApp.soundChanged(true); assert(rateApp.musicDebounce == nil)
rateApp.soundChanged(false); rateApp.tMusic = 0; rateApp.media = track(); rateApp.soundChanged(true)
assert(rateApp.musicDebounce == nil)
// AirPods: the report is a safety net (rare while no headphones are connected), asked often only right after a notice
assert(rateApp.airPodsPollInterval == 600)
rateApp.airList = [AirPodsInfo(name: "pods", symbol: "airpodspro", level: 50)]; assert(rateApp.airPodsPollInterval == 120)
rateApp.airPodsChanged(); assert(rateApp.airPodsPollInterval == 3)
rateApp.airRefreshWork?.cancel()                                                          // no real report in a test
rateApp.airSettleUntil = .distantPast; assert(rateApp.airPodsPollInterval == 120)
// a resting island that shows nothing which changes with time is redrawn once a second, not ten times
rateApp.atRest = true; rateApp.pointerInside = false; rateApp.shape = .activity
assert(!rateApp.contentMoves)
rateApp.shape = .expanded; assert(rateApp.contentMoves); rateApp.shape = .activity
rateApp.timer.toggle(); assert(rateApp.contentMoves); rateApp.timer.reset()
// a sleeping screen stops the loop and the equalizer, also when an event redraws meanwhile; waking brings both back
let sleepApp = makeTestApp()
sleepApp.media = track(); sleepApp.refreshUI(); sleepApp.applyShape(); sleepApp.refreshUI()
let sleepEq = sleepApp.slotItems[.media]!.detail as! EqView
assert(sleepApp.shape == .activity && isAnimating(sleepEq))
sleepApp.setDisplayAsleep(true); assert(sleepApp.stepTimer == nil && !isAnimating(sleepEq))
sleepApp.refreshUI(); assert(!isAnimating(sleepEq))
sleepApp.setDisplayAsleep(false); assert(sleepApp.stepTimer != nil && isAnimating(sleepEq))
sleepApp.stepTimer?.invalidate(); sleepApp.stepTimer = nil
sleepApp.media = nil; sleepApp.refreshUI(); assert(!isAnimating(sleepEq))
// silence: rebuild the tap soon, then ever more seldom
assert(AudioLevels.silencePatience(restarts: 0) == 6 && AudioLevels.silencePatience(restarts: 1) == 12)
assert(AudioLevels.silencePatience(restarts: 3) == 48 && AudioLevels.silencePatience(restarts: 100) == 60)
print("Loop rate, poll interval and audio patience checks passed")

// Pasted files that left the pocket go to the Trash a week later; those in it (or just cleared) stay.
let sweepApp = makeTestApp()
var swept: [String] = []
sweepApp.discardFile = { swept.append($0.lastPathComponent); try? FileManager.default.removeItem(at: $0) }
let longAgo = Date().addingTimeInterval(-8 * 24 * 3600)
func pasted(_ text: String) -> URL {
    let u = sweepApp.savePasted(text)!
    try! FileManager.default.setAttributes([.modificationDate: longAgo], ofItemAtPath: u.path)
    return u
}
let kept = pasted("kept"), orphan = pasted("orphan"), removed = pasted("removed")
let fresh = sweepApp.savePasted("fresh")!
sweepApp.fileAdd([kept, removed])
sweepApp.fileRemove(removed)                              // leaving the pocket starts its week
sweepApp.sweepPasted()
assert(swept.isEmpty)                                     // nothing is swept before the saved pocket has been read
sweepApp.pocketLoaded = true
sweepApp.sweepPasted()
assert(swept == [orphan.lastPathComponent])
assert(FileManager.default.fileExists(atPath: kept.path) && FileManager.default.fileExists(atPath: removed.path) && FileManager.default.fileExists(atPath: fresh.path))
sweepApp.sweepPasted(now: Date().addingTimeInterval(8 * 24 * 3600))
assert(Set(swept) == Set([orphan, removed, fresh].map { $0.lastPathComponent }) && FileManager.default.fileExists(atPath: kept.path))
sweepApp.filesClear(); sweepApp.sweepPasted(now: Date().addingTimeInterval(8 * 24 * 3600))
assert(FileManager.default.fileExists(atPath: kept.path))                                     // clearing can still be undone
try? FileManager.default.removeItem(at: sweepApp.pasteDirectory)
print("Pasted file sweep checks passed")

// A renamed or moved file is followed; one thrown away is not; a moment's absence is not a move.
let followDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ni-follow-\(getpid())")
try! FileManager.default.createDirectory(at: followDir.appendingPathComponent("sub"), withIntermediateDirectories: true)
try! FileManager.default.createDirectory(at: followDir.appendingPathComponent(".Trash"), withIntermediateDirectories: true)
let original = followDir.appendingPathComponent("보고서.pdf"), other = followDir.appendingPathComponent("other.txt")
try! "r".write(to: original, atomically: true, encoding: .utf8); try! "o".write(to: other, atomically: true, encoding: .utf8)
let followApp = makeTestApp()
followApp.fileAdd([original, other])
assert(followApp.fileBookmarks.count == 2)
followApp.selected = .file(original); followApp.pinned = true; followApp.refreshUI(); followApp.applyShape()
let moved = followDir.appendingPathComponent("sub/최종 보고서.pdf")
try! FileManager.default.moveItem(at: original, to: moved)
let start = Date()
followApp.checkFiles(now: start)
assert(followApp.files[0] == original)                                                        // not at once
followApp.checkFiles(now: start.addingTimeInterval(4))
assert(followApp.files.count == 2 && followApp.files[0].lastPathComponent == "최종 보고서.pdf")
assert(followApp.selected == .file(followApp.files[0]) && followApp.actOrder.contains(.file(followApp.files[0])) && !followApp.actOrder.contains(.file(original)))
followApp.refreshUI()
assert(followApp.c.fName.stringValue == "최종 보고서.pdf" && followApp.c.fOpenB.isEnabled)
try! FileManager.default.moveItem(at: other, to: followDir.appendingPathComponent(".Trash/other.txt"))
followApp.checkFiles(now: start.addingTimeInterval(10)); followApp.checkFiles(now: start.addingTimeInterval(20))
assert(followApp.files.count == 2 && followApp.files[1] == other)                             // stays where it was: missing
followApp.filesClear()
assert(followApp.fileBookmarks.isEmpty)
try? FileManager.default.removeItem(at: followDir)
print("File following checks passed")

// A file on a drive that stalls never holds up the main thread: it is looked at elsewhere and the answer arrives later.
let lookup = FileLookup.shared, wasSlow = lookup.isSlow, wasRead = lookup.read, wasChange = lookup.onChange
lookup.isSlow = { $0.hasPrefix("/Volumes/ni-stalled") }
lookup.read = { _ in Thread.sleep(forTimeInterval: 0.4); return FileFacts(exists: false) }
let remote = URL(fileURLWithPath: "/Volumes/ni-stalled-\(getpid())/a.pdf", isDirectory: false)
var news: [URL] = []
lookup.onChange = { news.append($0) }
let askedAt = Date()
assert(lookup.facts(remote).exists)                                          // assumed there until a look says otherwise
let slowApp = makeTestApp()
slowApp.fileAdd([remote]); slowApp.selected = .file(remote); slowApp.pinned = true; slowApp.refreshUI(); slowApp.applyShape()
assert(Date().timeIntervalSince(askedAt) < 0.3 && news.isEmpty)              // nothing waited for the drive
let answerBy = Date().addingTimeInterval(8)           // (the answer may be slow to come on a busy Mac; it only has to come)
while news.isEmpty && Date() < answerBy { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
assert(news == [remote] && !lookup.facts(remote).exists)
slowApp.fileLookedUp(remote)
assert(!slowApp.c.fOpenB.isEnabled && slowApp.c.fSub.stringValue.hasPrefix("연결을 확인하세요"))
slowApp.fileRemove(remote)
lookup.isSlow = wasSlow; lookup.read = wasRead; lookup.onChange = wasChange
assert(!FileLookup.onOtherVolume(NSTemporaryDirectory()) && FileLookup.onOtherVolume("/Volumes/Share/a"))
print("Slow drive checks passed")

// The pocket is one activity, whatever it holds, and what runs comes before it: files never push anything off.
let packDir = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ni-pack-\(getpid())")
try! FileManager.default.createDirectory(at: packDir, withIntermediateDirectories: true)
let packFiles = ["a.pdf", "b.docx", "c.zip", "d.png", "e.txt"].map { n -> URL in
    let u = packDir.appendingPathComponent(n); try! "x".write(to: u, atomically: true, encoding: .utf8); return u
}
let packApp = makeTestApp()
packApp.media = Media(title: "t", artist: "a", playing: true, duration: 100, elapsed: 1, readAt: Date(), storeID: "", bundleID: "com.apple.Music")
packApp.syncActivities()
packApp.fileAdd(packFiles); packApp.applyShape()
assert(packApp.acts.count == 2 && packApp.acts[0] == .media && packApp.acts[1] == .file(packFiles[4]))      // the newest file shows
assert((packApp.slotItem(.file(packFiles[4]))!.detail as! NSTextField).stringValue == "TXT")                 // its type; the count is the badge
assert((packApp.slotItem(.file(packFiles[4]))!.icon as! FilePreviewView).count == 5)
// a countdown about to end goes first, ahead of the music
packApp.timer.startCountdown(minutes: 1); packApp.syncActivities(); packApp.applyShape()
assert(packApp.acts[0] == .timer && packApp.acts[1] == .media)
packApp.timer.reset(); packApp.syncActivities()
// what was just looked at on an open card goes first for a while (but never ahead of something about to happen)
packApp.selected = .file(packFiles[1]); packApp.pinned = true; packApp.applyShape(); packApp.refreshUI()
assert(packApp.cardKind == .file(packFiles[1]) && packApp.body == .file)
assert(packApp.acts.count == 2 && packApp.acts[0] == .media)                  // the order holds still while the card is open
packApp.pinned = false; packApp.applyShape(); packApp.refreshUI()
assert(packApp.acts[0] == .file(packFiles[1]) && packApp.acts[1] == .media)
packApp.chosen = nil; packApp.syncActivities()
assert(packApp.acts[0] == .media && packApp.acts[1] == .file(packFiles[1]))   // the pocket keeps showing the file last chosen
// its card: a row of the files; a tap picks one, removing one moves on to the next and keeps the card open
packApp.selected = .file(packFiles[1]); packApp.pinned = true; packApp.refreshUI(); packApp.applyShape(); packApp.refreshUI()
packApp.c.cards[.file]!.needsLayout = true; packApp.c.cards[.file]!.layoutSubtreeIfNeeded(); packApp.c.pocketStrip.layoutSubtreeIfNeeded()
assert(packApp.c.pocketMany && packApp.expandedExtra == 150 && packApp.c.pocketStrip.alphaValue == 1)
assert(packApp.c.pocketStrip.shown == packFiles && packApp.c.pocketStrip.frame.minY > packApp.c.fRemoveB.frame.maxY)
assert(packApp.c.pocketStrip.file(at: NSPoint(x: 2 * 32 + 10, y: 15)) == packFiles[2] && packApp.c.pocketStrip.file(at: NSPoint(x: 31, y: 15)) == nil)
packApp.pickFile(packFiles[3])
assert(packApp.cardKind == .file(packFiles[3]) && packApp.c.fName.stringValue == "d.png" && packApp.pinned)
packApp.removeFileTapped()
assert(packApp.files.count == 4 && packApp.pinned && packApp.cardKind == .file(packFiles[4]))
// more than fit: the ones around the shown file, and "+N"
packApp.fileAdd((0..<12).map { n -> URL in let u = packDir.appendingPathComponent("more\(n).txt"); try! "x".write(to: u, atomically: true, encoding: .utf8); return u })
packApp.refreshUI(); packApp.c.pocketStrip.needsLayout = true; packApp.c.pocketStrip.layoutSubtreeIfNeeded()
assert(packApp.c.pocketStrip.shown.count < packApp.files.count && packApp.c.pocketStrip.shown.contains(packFiles[4]))
for u in packApp.files { packApp.fileRemove(u) }
assert(packApp.acts == [.media])
try? FileManager.default.removeItem(at: packDir)
print("Pocket and priority checks passed")

// Compact: always one line, the first activity left and the second right, each by what says most about it, and "+N" for the
// rest. Only a longer stay of the pointer lets them down in a row.
let lineApp = makeTestApp()
lineApp.timer.startStopwatch(); lineApp.media = Media(title: "t", artist: "a", playing: true, duration: 100, elapsed: 1, readAt: Date(), storeID: "", bundleID: "com.apple.Music")
lineApp.privacy = PrivacyState(mic: true, camera: false, micApps: ["Zoom"]); lineApp.syncActivities(); lineApp.applyShape(); lineApp.refreshUI()
assert(lineApp.shape == .activity && lineApp.acts.count == 3 && lineApp.acts.last == .privacy)
assert(lineApp.lastPlan?.row == [] && lineApp.lastPlan?.more == 1 && lineApp.compactRowHeight == 0)
assert(lineApp.frame(for: .activity).height == lineApp.compactH && lineApp.c.moreL.stringValue == "+1" && lineApp.c.moreShown)
let timerSide = lineApp.acts[0] == .timer ? lineApp.c.leftView : lineApp.c.rightView
assert(timerSide === lineApp.slotItems[.timer]!.detail)                       // the timer shows its time, not its ring
lineApp.hoverUntil = Date().addingTimeInterval(5); lineApp.hoverEnteredAt = Date(); lineApp.applyShape()
assert(lineApp.shape == .peek && !lineApp.rowRevealed)                         // a short stay: no row yet
lineApp.hoverEnteredAt = Date().addingTimeInterval(-1); lineApp.applyShape()
assert(lineApp.rowRevealed && lineApp.lastPlan?.row == [.privacy] && lineApp.lastPlan?.more == 0 && !lineApp.c.moreShown)
assert(lineApp.frame(for: .peek).height > lineApp.compactH + 40)
lineApp.hoverUntil = .distantPast; lineApp.hoverEnteredAt = nil; lineApp.applyShape()
assert(lineApp.shape == .activity && !lineApp.rowRevealed && lineApp.lastPlan?.row == [])
// two: one each side, nothing hidden
lineApp.privacy = PrivacyState(); lineApp.syncActivities(); lineApp.applyShape(); lineApp.refreshUI()
assert(lineApp.lastPlan?.more == 0 && !lineApp.c.moreShown && lineApp.lastPlan?.row == [])
print("One-line compact checks passed")

// The dial: one to one with the fingers, still while they rest, a flick coasts onto an activity, a rubber band at the ends,
// the island stays tall while it turns, and a click jumps.
func swipe(_ app: App, _ dx: CGFloat, phase: Int64 = 0, momentum: Int64 = 0) {
    let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: Int32(dx), wheel3: 0)!
    cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    cg.setDoubleValueField(.scrollWheelEventPointDeltaAxis2, value: Double(dx))
    cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
    cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
    cg.location = CGPoint(x: 200, y: NSScreen.screens[0].frame.height - 30)       // low in the view: over the dial
    app.handleScroll(NSEvent(cgEvent: cg)!)
}
let turnApp = makeTestApp()
turnApp.media = Media(title: "t", artist: "a", playing: true, duration: 100, elapsed: 1, readAt: Date(), storeID: "", bundleID: "com.apple.Music")
turnApp.timer.startStopwatch(); turnApp.privacy = PrivacyState(mic: true, camera: false, micApps: []); turnApp.syncActivities()
turnApp.selected = turnApp.acts[0]; turnApp.pinned = true; turnApp.applyShape(); turnApp.refreshUI()
assert(turnApp.dialShown && turnApp.acts.count == 3 && turnApp.view.dial.position == 0)
turnApp.view.dial.isHidden = true             // no screen to animate on here: the wheel arrives at once
let step66 = App.dialStep
// the sign that moves towards the next activity
swipe(turnApp, 0, phase: 1); swipe(turnApp, 11, phase: 2)
let onwards: CGFloat = turnApp.view.dial.position > 0.01 ? 1 : -1
swipe(turnApp, -11, phase: 2)                                                   // back to the start
assert(turnApp.dialTracking)
for _ in 0..<3 { swipe(turnApp, 11 * onwards, phase: 2) }
assert(abs(turnApp.view.dial.position - 33 / step66) < 0.01)                     // one to one
turnApp.applyShape()                                                            // (the app's loop does this: `wake`)
assert(turnApp.holdH == turnApp.tallestCard && turnApp.mainP.h.tgt >= turnApp.tallestCard - 0.5 && turnApp.scrollHolding)
RunLoop.main.run(until: Date().addingTimeInterval(0.3)); turnApp.refreshUI()
assert(abs(turnApp.view.dial.position - 33 / step66) < 0.01 && turnApp.dialTracking)   // nothing moves under resting fingers
for _ in 0..<3 { swipe(turnApp, 11 * onwards, phase: 2) }                        // exactly one step further than the first...
RunLoop.main.run(until: Date().addingTimeInterval(0.1))                         // ... and let go with the fingers still
swipe(turnApp, 0, phase: 4)
assert(!turnApp.dialTracking && turnApp.view.dial.position == 1 && turnApp.cardKind == turnApp.acts[1])
swipe(turnApp, 40 * onwards, momentum: 1); swipe(turnApp, 0, momentum: 3)       // the system's momentum is not used
assert(turnApp.view.dial.position == 1)
// a flick carries on; the end gives like a rubber band
swipe(turnApp, 0, phase: 1)
for _ in 0..<4 { swipe(turnApp, 12 * onwards, phase: 2); RunLoop.main.run(until: Date().addingTimeInterval(0.008)) }
swipe(turnApp, 0, phase: 4)
assert(turnApp.view.dial.position == 2 && turnApp.cardKind == turnApp.acts[2])
swipe(turnApp, 0, phase: 1)
for _ in 0..<8 { swipe(turnApp, 20 * onwards, phase: 2) }
assert(turnApp.view.dial.position > 2.2 && turnApp.view.dial.position < 2.8 && turnApp.dialIndex == 2)
RunLoop.main.run(until: Date().addingTimeInterval(0.1))
swipe(turnApp, 0, phase: 4)
assert(turnApp.view.dial.position == 2)
assert(abs(App.rubberBand(-5, 2) + App.rubberBand(7, 2) - 2) < 0.001 && App.rubberBand(1.3, 2) == 1.3)
// a click on the wheel turns there; a drag with the pointer is one to one too
turnApp.dialTapped(-2)
assert(turnApp.view.dial.position == 0 && turnApp.cardKind == turnApp.acts[0])
turnApp.dialDragged(0, 0); turnApp.dialDragged(-step66 / 2, 1)
assert(abs(turnApp.view.dial.position - 0.5) < 0.01)
RunLoop.main.run(until: Date().addingTimeInterval(0.1))
turnApp.dialDragged(0, 2)
turnApp.lastScrollAt = .distantPast; turnApp.applyShape()
assert(!turnApp.scrollHolding && turnApp.holdH == 0)                              // then the island takes the card's size
print("Dial feel checks passed")

// More Space / Larger Text: the same design layout, shown scaled about the notch.
do {
    let plain = makeTestApp(), scaled = makeTestApp()
    scaled.scaleProbe = { _ in 1.25 }
    let k: CGFloat = 1.25, mid = scaled.screen.frame.midX, top = scaled.screen.frame.maxY
    assert(abs(scaled.notchW * k - plain.notchW) < 0.01)                         // the same hardware notch
    let shown = scaled.toScreen(scaled.frame(for: .expanded))
    assert(abs(shown.width - scaled.expandedSize().w * k) < 0.01 && abs(shown.midX - mid) < 0.6 && abs(shown.maxY - top) < 0.01)
    let p = NSPoint(x: mid + 100, y: top - 40)
    assert(abs(scaled.toDesign(p).x - (mid + 80)) < 0.01 && abs(scaled.toDesign(p).y - (top - 32)) < 0.01)
    scaled.pointer = { NSPoint(x: mid + scaled.notchW * k / 2 - 1, y: top - 1) }  // just inside the notch on screen
    scaled.notchPointerProbe = nil
    assert(scaled.overRealNotch)
    scaled.makeIsland()
    let canvas = scaled.view.superview!
    assert(canvas is CanvasView && abs(canvas.frame.width / canvas.bounds.width - k) < 0.01)
    let inWindow = scaled.view.convert(scaled.view.bounds, to: nil)
    assert(abs(inWindow.width - scaled.view.frame.width * k) < 0.5)
    scaled.link?.invalidate(); scaled.panel.orderOut(nil)
    print("Display scaling checks passed")
}


// Icon buttons show the whole glyph on a scaled display too. There AppKit sizes a self-drawing button's glyph layer to the
// symbol's alignment rect, cutting the top and bottom off, unless the image may be scaled down.
func glyphLayerHeight(scale k: CGFloat, swapping: Bool) -> CGFloat {
    let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 50 * k, height: 40 * k), styleMask: .borderless,
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let root = NSView(frame: NSRect(x: 0, y: 0, width: 50 * k, height: 40 * k))
    root.wantsLayer = true; root.setBoundsSize(NSSize(width: 50, height: 40)); window.contentView = root
    let button = makeSymbolButton(swapping ? "pause.fill" : "play.fill", 30, .white)
    button.frame = NSRect(x: 0, y: 0, width: 50, height: 40)
    root.addSubview(button); window.orderFrontRegardless()
    RunLoop.main.run(until: Date().addingTimeInterval(0.3))
    if swapping { setSymbol(button, "play.fill", 30); RunLoop.main.run(until: Date().addingTimeInterval(0.3)) }
    let height = button.layer?.sublayers?.map(\.frame.height).max() ?? button.bounds.height
    window.orderOut(nil)
    return height
}
for swapping in [false, true] {
    let height = glyphLayerHeight(scale: 1.163, swapping: swapping)
    assert(height >= 31, "play.fill is clipped on a scaled display: \(height)pt")
}
print("Symbol button checks passed")

// Hidden islands crawl, and with the sensor off a resting loop sleeps; anything moving still runs flat out.
assert(StepRatePolicy.rate(needsFull: false, restingCollapsed: false, sinceSensorActivity: 0, suppressed: true) == .hidden)
assert(StepRatePolicy.rate(needsFull: false, restingCollapsed: true, sinceSensorActivity: 60, canSleep: true) == .sensorless)
assert(StepRatePolicy.rate(needsFull: true, restingCollapsed: false, sinceSensorActivity: 0, canSleep: true) == .full)
// Mission Control takes input to enter: an idle user needs no close watch
assert(!MissionControlPolling.shouldCheck(islandVisible: true, missionControlUp: false, sinceLast: 0.5, forced: false, inputIdle: 10))
assert(MissionControlPolling.shouldCheck(islandVisible: true, missionControlUp: false, sinceLast: 0.2, forced: false, inputIdle: 0.1))
assert(MissionControlPolling.shouldCheck(islandVisible: true, missionControlUp: false, sinceLast: 1, forced: false, inputIdle: 10))
// a cover is kept no larger than it is shown
let bigCover = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1200, pixelsHigh: 1200, bitsPerSample: 8, samplesPerPixel: 4,
                                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
assert(coverImage(bigCover.representation(using: .png, properties: [:])!)!.size.width == CGFloat(coverPixels))
print("Optimization checks passed")

// Two players at once: each is an activity of its own, with its own cover and bars beside the notch.
func playerTrack(_ app: String, playing: Bool = true, title: String = "t") -> Media {
    Media(title: title + app, artist: "a", playing: playing, duration: 100, elapsed: 10, readAt: Date(), storeID: "", bundleID: app)
}
let duoApp = makeTestApp()
duoApp.artworkSource = { _, done in done(nil) }
var duoCommands: [Double] = []
duoApp.sendSeek = { duoCommands.append($0) }
duoApp.applyPlayers([playerTrack("com.apple.Music"), playerTrack("web.browser")])
assert(duoApp.media?.bundleID == "com.apple.Music" && duoApp.others.map(\.media.bundleID) == ["web.browser"])
assert(Set(duoApp.acts) == [.media, .otherMedia("web.browser")])
duoApp.applyShape(); duoApp.refreshUI()
let duoPlan = duoApp.makePlan()
assert(duoPlan.left != duoPlan.right && App.isMedia(duoPlan.left) && App.isMedia(duoPlan.right))
assert(duoApp.slotView(duoPlan.left!).view is MediaPairView && duoApp.slotView(duoPlan.right!).view is MediaPairView)
assert(duoApp.slotView(duoPlan.left!).view !== duoApp.slotView(duoPlan.right!).view)
assert((duoApp.slotView(.media).view as! MediaPairView).eq.source == "com.apple.Music")
assert((duoApp.slotView(.otherMedia("web.browser")).view as! MediaPairView).eq.source == "web.browser")
// the card of each shows its own track and controls only it
duoApp.pinned = true; duoApp.selected = .otherMedia("web.browser"); duoApp.applyShape(); duoApp.refreshUI()
assert(duoApp.body == .media && duoApp.c.titleL.stringValue == "tweb.browser" && !duoApp.supportsLyrics)
duoApp.seek(to: 50)
assert(duoApp.other("web.browser")?.media.elapsed == 50 && duoApp.media?.elapsed == 10 && duoCommands == [50])
duoApp.selected = .media; duoApp.seekHoldUntil = .distantPast; duoApp.refreshUI()
assert(duoApp.c.titleL.stringValue == "tcom.apple.Music" && duoApp.supportsLyrics && duoApp.shownMedia?.bundleID == "com.apple.Music")
// the first one going away leaves the second in its place
duoApp.missingPlayers["com.apple.Music"] = Date().addingTimeInterval(-10)
duoApp.applyPlayers([playerTrack("web.browser")])
assert(duoApp.media?.bundleID == "web.browser" && duoApp.others.isEmpty && duoApp.acts == [.media])
assert(duoApp.slotItems[.otherMedia("web.browser")] == nil)
// a player missing for a moment (a track change) is kept
duoApp.applyPlayers([])
assert(duoApp.media?.bundleID == "web.browser")
// a paused newcomer starts nothing; a paused one is let go a moment after the island is closed
duoApp.applyPlayers([playerTrack("web.browser"), playerTrack("com.apple.Music", playing: false)])
assert(duoApp.others.isEmpty)
duoApp.applyPlayers([playerTrack("web.browser"), playerTrack("com.apple.Music")])
assert(duoApp.others.count == 1)
duoApp.pinned = false; duoApp.applyShape()
duoApp.dropPausedPlayers(now: Date().addingTimeInterval(10)); assert(duoApp.others.count == 1)     // it plays: it stays
duoApp.others[0].media.playing = false; duoApp.dropPausedPlayers(now: Date().addingTimeInterval(10))
assert(duoApp.others.isEmpty)
// an app's sound may come from helpers with other names
assert(AudioLevels.belongs(bundle: "company.thebrowser.browser.helper", path: "/Applications/Dia.app/Contents/x/Helper",
                           responsibleBundle: nil, appPath: "/Applications/Dia.app", to: "company.thebrowser.dia"))
assert(AudioLevels.belongs(bundle: "com.apple.WebKit.GPU", path: "/System/x", responsibleBundle: "com.apple.Safari",
                           appPath: "/Applications/Safari.app", to: "com.apple.Safari"))
assert(!AudioLevels.belongs(bundle: "com.apple.Music", path: "/System/Applications/Music.app/x", responsibleBundle: nil,
                            appPath: "/Applications/Dia.app", to: "company.thebrowser.dia"))
duoApp.media = nil; duoApp.refreshUI()
print("Two player checks passed")
