import AppKit
import Accelerate
import AudioToolbox
import CoreAudio
import IOKit.ps

/// Real-time spectrum of whatever the Mac is playing (or of one app alone, while two play): a Core Audio process tap (macOS 14.2+; needs the
/// "system audio recording" permission, NOT screen recording) feeds a 1024-point FFT, folded into four bands.
final class AudioLevels {
    static let shared = AudioLevels(app: nil)
    /// The app whose sound this hears; nil: everything.
    let app: String?
    private var tapped = Set<AudioObjectID>()      // that app's audio processes, as the tap was built
    private static var perApp: [String: AudioLevels] = [:]      // main thread only
    static func of(_ app: String?) -> AudioLevels {
        guard let app else { return shared }
        if let known = perApp[app] { return known }
        let made = AudioLevels(app: app)
        perApp[app] = made
        return made
    }
    private init(app: String?) { self.app = app }

    /// Is the audio process `bundle` / `path` part of `app`? Its helpers go by other names (Chromium's audio comes from
    /// "company.thebrowser.browser.helper" for Dia), but their programs sit inside the app, and macOS holds the app
    /// responsible for them (WebKit's GPU process speaks for Safari).
    static func belongs(bundle: String, path: String, responsibleBundle: String?, appPath: String?, to app: String) -> Bool {
        if bundle == app || bundle.hasPrefix(app + ".") || responsibleBundle == app { return true }
        guard let appPath, !path.isEmpty else { return false }
        return path.hasPrefix(appPath + "/")
    }

    private typealias Responsible = @convention(c) (pid_t) -> pid_t
    private static let responsiblePID: Responsible? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        .map { unsafeBitCast($0, to: Responsible.self) }

    static func processes(of app: String) -> Set<AudioObjectID> {
        let appPath = NSWorkspace.shared.urlForApplication(withBundleIdentifier: app)?.path
        var found = Set<AudioObjectID>()
        for id in PrivacyMonitor.audioIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
            let pid = pid_t(PrivacyMonitor.audioUInt32(id, kAudioProcessPropertyPID) ?? 0)
            var a = PrivacyMonitor.audioAddress(kAudioProcessPropertyBundleID)
            var name: Unmanaged<CFString>?; var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            let bundle = AudioObjectGetPropertyData(id, &a, 0, nil, &size, &name) == noErr ? (name?.takeRetainedValue() as String? ?? "") : ""
            var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            let path = proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
            let owner = responsiblePID.map { $0(pid) }.flatMap { $0 > 0 && $0 != pid ? NSRunningApplication(processIdentifier: $0)?.bundleIdentifier : nil }
            if belongs(bundle: bundle, path: path, responsibleBundle: owner, appPath: appPath, to: app) { found.insert(id) }
        }
        return found
    }
    /// Written on the audio queue, read 30 times a second on the main thread: guarded, because an unsynchronised Swift array
    /// that is replaced while another thread reads it can hand out a torn buffer (that was the crash after hours of uptime).
    private let bandLock = NSLock()
    private var _bands = [Float](repeating: 0, count: 5)
    var bands: [Float] {
        get { bandLock.lock(); defer { bandLock.unlock() }; return _bands }
        set { bandLock.lock(); _bands = newValue; bandLock.unlock() }
    }
    private(set) var failed = false               // the tap could not be set up at all (permission missing / unsupported)
    private var watchdog: DispatchSourceTimer?
    private var outputListener: AudioObjectPropertyListenerBlock?
    private(set) var live = false                 // true once audio blocks actually arrive
    private var silentRestarts = 0                // rebuilt for silence this many times without hearing anything
    /// How long silence lasts before the tap is rebuilt. Something that plays without sound (a muted video) is silent for
    /// good, so each rebuild that brings nothing waits twice as long, up to a minute.
    static func silencePatience(restarts: Int) -> Double { min(60, 6 * pow(2, Double(min(restarts, 8)))) }
    private var lastBlock = CFAbsoluteTimeGetCurrent() - 100
    private var lastSound = CFAbsoluteTimeGetCurrent()          // last block that actually carried signal
    private var tap = AudioObjectID(kAudioObjectUnknown), agg = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private let n = 1024
    private var ring = [Float](repeating: 0, count: 1024), fill = 0, ringPos = 0     // ring: circular, oldest sample at ringPos
    private var ordered = [Float](repeating: 0, count: 1024)                      // scratch: the ring in time order
    private var windowed = [Float](repeating: 0, count: 1024)                     // ... and the FFT's own, kept from one look to the next
    private var real = [Float](repeating: 0, count: 512), imaginary = [Float](repeating: 0, count: 512), magnitudes = [Float](repeating: 0, count: 512)
    private let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: 1024, isHalfWindow: false)
    private var lastAnalysis = 0.0
    private var peaks = [Float](repeating: 0.0001, count: 5)
    private lazy var fft = vDSP.FFT(log2n: 10, radix: .radix2, ofType: DSPSplitComplex.self)
    private let q = DispatchQueue(label: "ni.audio", qos: .userInteractive)
    private var nap: NSObjectProtocol?                  // keeps macOS from throttling the app (App Nap) while the island is collapsed
    private var users = 0
    private let debugAudio = ProcessInfo.processInfo.environment["NI_DEBUG"] != nil
    private var lastPrint = 0.0

    var fresh: Bool { CFAbsoluteTimeGetCurrent() - lastBlock < 1.0 }

    func retain() { q.async { self.users += 1; if self.users == 1 { self.begin() } } }
    func release() { q.async { self.users -= 1; if self.users == 0 { self.end() } } }

    /// The tap is tied to the output device it was built on: when the output changes (AirPods connect, a Bluetooth profile switch,
    /// the sample rate changes...) it goes silent. So rebuild it on every change, and whenever blocks stop arriving.
    private func begin() {
        silentRestarts = 0
        start()
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let l: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.silentRestarts = 0; self?.restart() }
        outputListener = l
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, q, l)
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 2, repeating: 1.0, leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in
            guard let s = self, s.users > 0 else { return }
            let now = CFAbsoluteTimeGetCurrent()
            if let app = s.app {
                let current = AudioLevels.processes(of: app)
                if current != s.tapped { s.restart(); return }     // the app's audio processes came or went
                if current.isEmpty { return }                      // nothing to hear yet: the bars rest
            }
            if s.failed { if now - s.startedAt > 5 { s.restart() } }                         // setup failed (e.g. right after a device change): try again
            else if now - s.startedAt > 2, now - s.lastBlock > 2 { s.restart() }              // blocks stopped arriving
            else {                                                                            // blocks arrive but only silence: perhaps a stale tap
                let patience = AudioLevels.silencePatience(restarts: s.silentRestarts)
                if now - s.startedAt > patience, now - s.lastSound > patience { s.silentRestarts += 1; s.restart() }
            }
        }
        t.resume(); watchdog = t
    }
    private func end() {
        watchdog?.cancel(); watchdog = nil
        if let l = outputListener {
            var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                               mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &a, q, l); outputListener = nil
        }
        stop()
    }
    func debugStall() { q.async { if let p = self.proc { AudioDeviceStop(self.agg, p) } } }     // test hook: the tap silently dies
    private func restart() { guard users > 0 else { return }; stop(); start() }
    private var startedAt = CFAbsoluteTimeGetCurrent()

    private func start() {
        nap = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep], reason: "audio equalizer")
        guard #available(macOS 14.2, *), ProcessInfo.processInfo.environment["NI_NOAUDIO"] == nil else { return }
        startedAt = CFAbsoluteTimeGetCurrent(); lastBlock = startedAt; lastSound = startedAt
        failed = false
        let desc: CATapDescription
        if let app {
            tapped = Self.processes(of: app)
            guard !tapped.isEmpty else { return }
            desc = CATapDescription(monoMixdownOfProcesses: Array(tapped))
        } else {
            desc = CATapDescription(monoGlobalTapButExcludeProcesses: [])
        }
        desc.uuid = UUID(); desc.muteBehavior = .unmuted; desc.isPrivate = true
        guard AudioHardwareCreateProcessTap(desc, &tap) == noErr else { failed = true; return }
        var outUID: String?
        var dev = AudioObjectID(kAudioObjectUnknown), sz = UInt32(MemoryLayout<AudioObjectID>.size)
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &a, 0, nil, &sz, &dev) == noErr {
            var uid: Unmanaged<CFString>?; var s2 = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            var b = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID,
                                               mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            if AudioObjectGetPropertyData(dev, &b, 0, nil, &s2, &uid) == noErr { outUID = uid?.takeRetainedValue() as String? }
        }
        var d: [String: Any] = [
            kAudioAggregateDeviceNameKey: "NotchIsland tap",
            kAudioAggregateDeviceUIDKey: "com.kusbeoms.notchisland.tap.\(desc.uuid.uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]]]
        if let u = outUID { d[kAudioAggregateDeviceMainSubDeviceKey] = u; d[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: u]] }
        guard AudioHardwareCreateAggregateDevice(d as CFDictionary, &agg) == noErr else { stop(); failed = true; return }
        let st = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, q) { [weak self] _, inData, _, _, _ in
            self?.consume(inData)
        }
        guard st == noErr, let p = proc, AudioDeviceStart(agg, p) == noErr else { stop(); failed = true; return }
    }

    private func stop() {
        if let n = nap { ProcessInfo.processInfo.endActivity(n); nap = nil }
        if let p = proc { AudioDeviceStop(agg, p); AudioDeviceDestroyIOProcID(agg, p); proc = nil }
        if agg != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(agg); agg = AudioObjectID(kAudioObjectUnknown) }
        if tap != kAudioObjectUnknown, #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tap); tap = AudioObjectID(kAudioObjectUnknown) }
        bands = [0, 0, 0, 0, 0]; live = false; fill = 0; ringPos = 0
    }

    private func consume(_ list: UnsafePointer<AudioBufferList>) {
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard let b = abl.first, let raw = b.mData else { return }
        let ch = max(1, Int(b.mNumberChannels)), frames = Int(b.mDataByteSize) / (4 * ch)
        let x = raw.assumingMemoryBound(to: Float.self)
        var peak: Float = 0
        for i in 0..<frames {
            var v: Float = 0
            for c in 0..<ch { v += x[i * ch + c] }
            ring[ringPos] = v / Float(ch); ringPos = (ringPos + 1) % n
            peak = max(peak, abs(v))
        }
        fill = min(n, fill + frames)
        let now = CFAbsoluteTimeGetCurrent()
        lastBlock = now; live = true
        if peak > 1e-5 { lastSound = now; silentRestarts = 0 }
        guard now - lastAnalysis >= 1.0 / 30 else { return }       // the bars only redraw at 30Hz: no need for a FFT per audio block
        lastAnalysis = now
        analyse()
    }

    private func analyse() {
        guard let fft else { return }
        ordered.replaceSubrange(0..<(n - ringPos), with: ring[ringPos...])
        ordered.replaceSubrange((n - ringPos)..<n, with: ring[..<ringPos])
        vDSP.multiply(ordered, window, result: &windowed)
        real.withUnsafeMutableBufferPointer { rp in imaginary.withUnsafeMutableBufferPointer { ip in
            var sp = DSPSplitComplex(realp: rp.baseAddress!, imagp: ip.baseAddress!)
            windowed.withUnsafeBufferPointer { w in
                w.baseAddress!.withMemoryRebound(to: DSPComplex.self, capacity: n / 2) { vDSP_ctoz($0, 2, &sp, 1, vDSP_Length(n / 2)) }
            }
            fft.forward(input: sp, output: &sp)
            vDSP.absolute(sp, result: &magnitudes)
        } }
        let hz = Float(48000) / Float(n)                       // good enough: 44.1k/48k differ by under 9%
        let edges: [Float] = [40, 150, 500, 1600, 5000, 13000]
        var out = [Float](repeating: 0, count: 5)
        for k in 0..<5 {
            let lo = max(1, Int(edges[k] / hz)), hi = min(n / 2 - 1, Int(edges[k + 1] / hz))
            guard hi > lo else { continue }
            let e = magnitudes.withUnsafeBufferPointer { vDSP.mean(UnsafeBufferPointer(rebasing: $0[lo...hi])) }
            peaks[k] = max(e, peaks[k] * 0.995)                // slow auto-gain: lively at any volume
            out[k] = peaks[k] > 0.001 ? min(1, pow(e / peaks[k], 0.8)) : 0
        }
        bands = out
        if debugAudio, CFAbsoluteTimeGetCurrent() - lastPrint > 0.5 { lastPrint = CFAbsoluteTimeGetCurrent(); FileHandle.standardError.write("bands \(out)\n".data(using: .utf8)!) }
    }
}

/// Five bars that dance to the real audio (falls back to a canned loop when no audio can be tapped).
