import CoreAudio
import Foundation

// MARK: - Is another app making a sound?

/// Whether another process is running sound output, from CoreAudio's process objects (macOS 14.2+). While none is, what is
/// playing hardly ever changes, and asking costs a process each time (see `App.musicPollInterval`).
///
/// A change of `kAudioProcessPropertyIsRunningOutput` itself is never announced (seen on macOS 27.3), but other notices of
/// the same process are (it runs, its devices). So every notice of a process has its output flag read again: only that
/// process', as reading everyone's takes some 10ms.
final class SoundMonitor {
    /// Called on the main thread when the answer changes; nil: cannot tell (older macOS, or the list cannot be read).
    var onChange: ((Bool?) -> Void)?
    /// Whose sound counts: everyone's but our own (the equalizer's audio tap runs output too). Probes replace it.
    var counts: (pid_t) -> Bool = { $0 != getpid() }

    private let queue = DispatchQueue(label: "ni.sound", qos: .utility)
    private var watched = Set<AudioObjectID>()      // queue only, like the two below
    private var sounding = Set<AudioObjectID>()
    private var reported: Bool?

    /// Watches for as long as the app runs.
    func start() {
        queue.async { [self] in
            var list = PrivacyMonitor.audioAddress(kAudioHardwarePropertyProcessObjectList)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &list, queue) { [weak self] _, _ in self?.readList() }
            readList()
        }
    }

    private func readList() {
        let processes = PrivacyMonitor.audioIDs(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList)
        watched.formIntersection(processes); sounding.formIntersection(processes)      // gone with the process (its listener too)
        for id in processes where !watched.contains(id) {
            var any = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertySelectorWildcard, mScope: kAudioObjectPropertyScopeWildcard,
                                                 mElement: kAudioObjectPropertyElementWildcard)
            if AudioObjectAddPropertyListenerBlock(id, &any, queue, { [weak self] _, _ in self?.read(id); self?.report() }) == noErr { watched.insert(id) }
            read(id)                                  // (after listening: a change in between is not missed)
        }
        report(readable: !processes.isEmpty)
    }

    private func read(_ id: AudioObjectID) {
        let pid = pid_t(PrivacyMonitor.audioUInt32(id, kAudioProcessPropertyPID) ?? 0)
        if PrivacyMonitor.audioUInt32(id, kAudioProcessPropertyIsRunningOutput) == 1 && counts(pid) { sounding.insert(id) }
        else { sounding.remove(id) }
    }

    private func report(readable: Bool = true) {
        let value: Bool? = readable ? !sounding.isEmpty : nil
        guard value != reported else { return }
        reported = value
        DispatchQueue.main.async { [weak self] in self?.onChange?(value) }
    }
}
