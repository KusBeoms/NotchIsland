import Foundation

// MARK: - The long-lived helper that tells every player (see NowPlayingHelper.m).

/// Owns the helper process. Main thread only. While it answers, nothing else asks what is playing; if it cannot be run
/// (or keeps dying) the app goes on asking through osascript, which knows of one player only.
final class NowPlayingHelper {
    var onPlayers: (([Media]) -> Void)?
    /// It gave up: what it said about other players no longer holds.
    var onLost: (() -> Void)?
    /// True once it has answered, until it dies.
    private(set) var alive = false
    /// Started and not yet answered: no need to ask elsewhere meanwhile.
    var starting: Bool { process != nil && !alive && Date().timeIntervalSince(startedAt) < 3 }

    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var startedAt = Date.distantPast
    private var deaths: [Date] = []
    private var interval = 1.0
    private var covers: [String: [(title: String, done: (Data?) -> Void)]] = [:]     // asked for, per app
    private var unanswered: Date?

    /// The script and the library inside the app bundle; nil in tests and unpackaged builds.
    private static var files: (script: String, library: String)? {
        guard let script = Bundle.main.path(forResource: "now-playing", ofType: "pl"),
              let library = Bundle.main.privateFrameworksPath.map({ $0 + "/libnowplaying.dylib" }),
              FileManager.default.fileExists(atPath: library) else { return nil }
        return (script, library)
    }

    func start() {
        guard process == nil, let files = Self.files else { return }
        signal(SIGPIPE, SIG_IGN)                  // writing to a helper that just died must not end the app
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = [files.script, files.library]
        let toHelper = Pipe(), fromHelper = Pipe()
        p.standardInput = toHelper
        p.standardOutput = fromHelper
        p.standardError = FileHandle.nullDevice
        fromHelper.fileHandleForReading.readabilityHandler = { [weak self, weak p] handle in
            let data = handle.availableData
            guard !data.isEmpty else { handle.readabilityHandler = nil; return }
            DispatchQueue.main.async { if let self, self.process === p { self.received(data) } }
        }
        p.terminationHandler = { [weak self] dead in
            DispatchQueue.main.async { self?.died(dead) }
        }
        do { try p.run() } catch { return }
        process = p; input = toHelper.fileHandleForWriting
        buffer = Data(); startedAt = Date(); unanswered = nil
        send("interval \(interval)")
    }

    private func died(_ dead: Process) {
        guard process === dead else { return }
        process = nil; input = nil; alive = false
        covers.values.joined().forEach { $0.done(nil) }
        covers = [:]
        let now = Date()
        deaths = deaths.filter { now.timeIntervalSince($0) < 60 } + [now]
        if deaths.count < 3 { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.start() } }
        else { onLost?() }
    }

    private func received(_ data: Data) {
        buffer.append(data)
        while let end = buffer.firstIndex(of: 10) {
            let line = String(data: buffer[buffer.startIndex..<end], encoding: .utf8) ?? ""
            buffer.removeSubrange(buffer.startIndex...end)
            switch parseHelperLine(line, receivedAt: Date()) {
            case .players(let players)?:
                alive = true; unanswered = nil
                onPlayers?(players)
            case .art(let app, let title, let data)?:
                let waiting = covers.removeValue(forKey: app) ?? []
                waiting.forEach { $0.done($0.title == title && !data.isEmpty ? data : nil) }     // the song may have moved on
            case nil: break
            }
        }
    }

    private func send(_ line: String) {
        try? input?.write(contentsOf: Data((line + "\n").utf8))
    }

    /// Say what there is now, changed or not. A helper that stopped answering is replaced.
    func refresh() {
        if let since = unanswered, Date().timeIntervalSince(since) > 10 { process?.terminate(); return }
        if unanswered == nil { unanswered = Date() }
        send("refresh")
    }

    /// How often it looks by itself (notices make it look at once).
    func setInterval(_ seconds: Double) {
        guard seconds != interval else { return }
        interval = seconds
        send("interval \(seconds)")
    }

    func command(_ app: String, _ number: Int) { send("cmd \(app) \(number)") }
    func seek(_ app: String, to position: Double) { send("seek \(app) \(position)") }

    /// The picture `app` shows for `title`; nil when it has none (or does not say in time).
    func cover(of app: String, title: String, completion: @escaping (Data?) -> Void) {
        let first = covers[app] == nil
        covers[app, default: []].append((title, completion))
        guard first else { return }
        send("art \(app)")
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.covers.removeValue(forKey: app)?.forEach { $0.done(nil) }
        }
    }
}
