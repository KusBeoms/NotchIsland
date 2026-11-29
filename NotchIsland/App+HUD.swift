import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

// MARK: - Volume / brightness HUD, media keys, banners and alerts.

extension App {
    // MARK: volume / brightness HUD

    func showHUD(_ kind: LevelKind, _ value: Float, muted: Bool = false, seconds: TimeInterval = 1.8) {
        hudKind = kind; hudValue = value; hudMuted = muted
        hudUntil = Date().addingTimeInterval(seconds)
        refreshUI()
        wake()
    }

    /// Volume changed by something else (menu bar slider, headphones, another app): show it too.
    func pollVolume() {
        guard let v = SystemLevels.volume() else { return }
        let muted = SystemLevels.muted() ?? false
        lastVol = v; lastMute = muted
        // Core Audio reports a value change, not whether a human or adaptive audio caused it.
        // Only refresh an existing HUD; new HUDs require an intercepted key or our slider.
        if hudActive && hudKind == .volume { hudValue = v; hudMuted = muted || v < 0.001 }
    }

    /// Media keys, once the Accessibility permission has been granted. Returns true when the key was handled.
    func handleMediaKey(_ code: Int, _ down: Bool, _ fine: Bool) -> Bool {
        guard !islandSuppressed else { return false }                          // nobody could see our HUD: the system shows its own
        let step: Float = fine ? 1.0 / 64 : 1.0 / 16
        func snap(_ v: Float) -> Float { (v / step).rounded() * step }
        switch code {
        case 0, 1, 7:                                                          // volume up / down, mute
            guard SystemLevels.volumeControllable else { return false }         // e.g. HDMI output: leave it to the system
            guard down else { return true }
            let wasMuted = SystemLevels.muted() ?? false
            let cur = SystemLevels.volume() ?? 0
            if code == 7 {
                let now = !wasMuted
                if SystemLevels.setMuted(now) {
                    showHUD(.volume, cur, muted: now || cur < 0.001)
                } else {
                    if cur > 0.001 { lastAudibleVolume = cur }
                    let value: Float = cur > 0.001 ? 0 : lastAudibleVolume
                    guard SystemLevels.setVolume(value) else { return false }
                    showHUD(.volume, value, muted: value < 0.001)
                }
                return true
            }
            if wasMuted { SystemLevels.setMuted(false) }
            let nv = min(1, max(0, snap(cur) + (code == 0 ? step : -step)))
            guard SystemLevels.setVolume(nv) else { return false }
            showHUD(.volume, nv, muted: nv < 0.001)
            return true
        case 2, 3:                                                             // brightness up / down
            guard SystemLevels.brightnessControllable else { return false }
            guard down else { return true }
            let cur = brightTarget ?? SystemLevels.brightness() ?? 0     // chain presses from where the glide is heading
            let nb = min(1, max(0, snap(cur) + (code == 2 ? step : -step)))
            rampBrightness(to: nb)
            showHUD(.brightness, nb)
            return true
        default:
            return false                                                       // keyboard backlight etc.: untouched
        }
    }

    /// Eases the real brightness to `t` (~0.25s) instead of jumping a whole step at once.
    func rampBrightness(to t: Float) {
        brightTarget = t
        guard brightTimer == nil else { return }
        brightCur = SystemLevels.brightness() ?? t
        var last = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] tm in
            guard let s = self, let target = s.brightTarget else { tm.invalidate(); self?.brightTimer = nil; return }
            let now = CACurrentMediaTime(), dt = min(0.1, now - last); last = now
            let d = target - s.brightCur
            if abs(d) < 0.004 {
                s.brightCur = target; SystemLevels.setBrightness(target)
                s.brightTarget = nil; tm.invalidate(); s.brightTimer = nil
                return
            }
            s.brightCur += d * Float(1 - pow(0.78, dt * 60))                   // ease-out, by the clock: a late tick catches up
            SystemLevels.setBrightness(s.brightCur)
        }
        RunLoop.main.add(timer, forMode: .common); brightTimer = timer
    }

    /// The pointer set the level on the HUD bar.
    func hudDragged(_ v: Float) {
        let demo = demoVolume || demoBrightness                                 // demos never touch the real levels
        switch hudKind {
        case .volume:
            if !demo { if SystemLevels.muted() == true { SystemLevels.setMuted(false) }; SystemLevels.setVolume(v) }
            showHUD(.volume, v, muted: v < 0.001, seconds: 1.8)
        case .brightness:
            brightTarget = nil                                                  // cancel any glide: follow the pointer directly
            if !demo { SystemLevels.setBrightness(v) }
            showHUD(.brightness, v, seconds: 1.8)
        }
    }

    func setupKeyTap() {
        guard ProcessInfo.processInfo.environment["NI_NOKEYTAP"] == nil else { return }     // test hook
        func tryInstall() {
            if !keyTap.isActive, AXIsProcessTrusted(), keyTap.install(),
               ProcessInfo.processInfo.environment["NI_DEBUG"] != nil {
                FileHandle.standardError.write("media key tap installed\n".data(using: .utf8)!)
            }
        }
        tryInstall()
        // The system announces every change of the Accessibility list: install the moment the permission is granted. The slow
        // timer is only a safety net (the notification can be missed, and a tap the system switched off is installed again).
        var installScheduled = false                       // one pending attempt is enough: a burst of notices does not queue more
        DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name("com.apple.accessibility.api"), object: nil, queue: .main) { _ in
            guard !installScheduled else { return }
            installScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { installScheduled = false; tryInstall() }       // the trust flag settles a moment after the notice
        }
        let kt = Timer(timeInterval: 10, repeats: true) { _ in tryInstall() }       // also puts back a tap the system switched off
        kt.tolerance = 3
        RunLoop.main.add(kt, forMode: .common); keyTapTimer = kt
    }

    func showBanner(_ k: BannerKind, autoHide: TimeInterval? = nil, feedback: Bool = true) {
        guard !islandSuppressed else { return }
        banner = k
        bannerHideAt = Date().addingTimeInterval(autoHide ?? 4)
        pinned = true
        if feedback { haptic(.levelChange) }
        wake()
    }

    /// `symbol` / `tint`: the icon beside the words (what the alert is about). Merged alerts get the plain bell.
    func showAlert(_ text: String, seconds: TimeInterval = 3.5, symbol: String = "bell.fill", tint: NSColor = accent) {
        guard !islandSuppressed else { return }      // nobody sees the island while the screen is mirrored or locked; sounds are unaffected
        if let cur = alertText, Date() < alertUntil, cur != text {            // merge simultaneous alerts
            alertText = cur + "  ·  " + text; alertSymbol = "bell.fill"; alertTint = accent
        } else { alertText = text; alertSymbol = symbol; alertTint = tint }
        alertUntil = Date().addingTimeInterval(seconds)
        pinned = true                                // alerts open it and it stays until an outside click
        haptic(.levelChange)
        wake()
    }
}
