import Foundation

// MARK: - Lyrics for Spotify (LRCLIB)
//
// Spotify keeps its lyrics to itself: there is no cache to read and no public API. Its songs get their lyrics from
// LRCLIB (https://lrclib.net), a free, open lyrics database that needs no account or key. Only the song's title,
// artist, album and length are sent; nothing about the user.

/// LRC text ("[mm:ss.xx] line") into the same document Music's lyrics become, so the pane treats both alike.
enum LRCLibParser {
    /// "mm:ss", "mm:ss.xx" or "mm:ss:xx". Anything else (metadata tags such as [ar:Artist]) is not a time.
    static func time(_ tag: Substring) -> TimeInterval? {
        let parts = tag.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3,
              let minutes = Int(parts[0]), minutes >= 0,
              parts[1].allSatisfy({ $0.isASCII && ($0.isNumber || $0 == "." || $0 == ",") }),
              let seconds = Double(parts[1].replacingOccurrences(of: ",", with: ".")), seconds >= 0, seconds < 60
        else { return nil }
        var fraction = 0.0
        if parts.count == 3 {
            guard let hundredths = Int(parts[2]), hundredths >= 0, hundredths < 1000 else { return nil }
            fraction = Double(hundredths) / pow(10, Double(parts[2].count))
        }
        return Double(minutes) * 60 + seconds + fraction
    }

    /// Word stamps of "enhanced" LRC (<mm:ss.xx>) are dropped: the line keeps its plain text.
    private static func stripWordStamps(_ text: String) -> String {
        text.replacingOccurrences(of: #"<\d+:\d+(?:[.:]\d+)?>"#, with: "", options: .regularExpression)
            .split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
    }

    static func parse(synced: String?, plain: String?) -> LyricsDocument? {
        var timed: [LyricsLine] = []
        for raw in (synced ?? "").components(separatedBy: .newlines) {
            var rest = Substring(raw.trimmingCharacters(in: .whitespaces))
            var stamps: [TimeInterval] = []
            // One text can carry several stamps ("[00:12.00][01:30.00]chorus").
            while rest.hasPrefix("["), let close = rest.firstIndex(of: "]"),
                  let start = time(rest[rest.index(after: rest.startIndex)..<close]) {
                stamps.append(start)
                rest = rest[rest.index(after: close)...]
            }
            let text = stripWordStamps(String(rest))
            for start in stamps { timed.append(LyricsLine(start: start, end: nil, text: text)) }
        }
        timed.sort { $0.start < $1.start }
        // An empty timed line is a rest: it ends the line before it rather than becoming a blank row.
        var lines: [LyricsLine] = []
        for line in timed {
            if line.text.isEmpty {
                if let last = lines.indices.last, lines[last].end == nil, line.start > lines[last].start { lines[last].end = line.start }
            } else {
                lines.append(line)
            }
        }
        if !lines.isEmpty {
            return LyricsDocument(lines: lines, plainText: lines.map(\.text).joined(separator: "\n"))
        }
        let text = (plain ?? "").replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return LyricsDocument(lines: [], plainText: text, hasUntimedLines: true)     // untimed: read by scrolling
    }

    /// One LRCLIB record (from /api/get or one entry of /api/search).
    static func state(from record: [String: Any]) -> LyricsState {
        if record["instrumental"] as? Bool == true { return .noLyrics }
        return parse(synced: record["syncedLyrics"] as? String, plain: record["plainLyrics"] as? String).map { .document($0) } ?? .noLyrics
    }

    private static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// The title without its featured artists or credits: Spotify and LRCLIB name these differently
    /// ("CREDIT (Feat. 염따, 기리보이, Zion.T)" against "Credit (feat. YUMDDA, GIRIBOY & Zion.T)").
    static func coreTitle(_ title: String) -> String {
        let core = title    // "(feat. …)", "[with …]", "(prod. …)" anywhere; a bare " feat. …" only at the end
            .replacingOccurrences(of: #"\s*[(\[]\s*(?:feat|ft|featuring|with|prod)\.?\s[^)\]]*[)\]]"#, with: "",
                                  options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"\s+(?:feat|ft|featuring)\.?\s.*$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespaces)
        return core.isEmpty ? title : core
    }

    /// Each artist of "A, B & C" / "A feat. B" / "A x B", for matching any one of them.
    static func artists(_ text: String) -> Set<String> {
        let parts = text.replacingOccurrences(of: #"\s+(?:feat\.?|ft\.?|featuring|with|x)\s+|\s*[,&;/]\s*"#, with: "\u{1}",
                                              options: [.regularExpression, .caseInsensitive])
        return Set(parts.split(separator: "\u{1}").map { normalized(String($0)) }.filter { !$0.isEmpty })
    }

    /// Letters and digits only: "Day Day" and "DAYDAY!", "Zion.T" and "ZION T" are the same key.
    static func key(_ text: String) -> String { String(normalized(text).filter { $0.isLetter || $0.isNumber }) }

    /// Words in brackets that make another recording, not another name for the same one.
    private static let versionWords: Set<String> = ["remix", "live", "inst", "instrumental", "ver", "version", "acoustic", "sped",
                                                    "slowed", "edit", "mix", "demo", "cover", "karaoke", "mr", "remaster", "remastered"]

    /// Every name a title goes by: the whole of it, and, when the brackets only give it in another language
    /// ("밤편지 (Through the Night)"), each part on its own. A version in brackets ("Song (Remix)") stays part of the name.
    static func titleKeys(_ title: String) -> Set<String> {
        let core = coreTitle(title)
        var keys: Set<String> = [key(core)]
        let parts = core.components(separatedBy: CharacterSet(charactersIn: "()[]"))
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let isVersion = parts.dropFirst().contains { part in
            !Set(normalized(part).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)).isDisjoint(with: versionWords)
        }
        if parts.count > 1, !isVersion { parts.forEach { keys.insert(key($0)) } }
        return keys.filter { !$0.isEmpty }
    }

    /// Every name of every artist: "아이유 (IU)" is both 아이유 and IU.
    static func artistKeys(_ text: String) -> Set<String> {
        Set(artists(text).flatMap { name in
            [name] + name.components(separatedBy: CharacterSet(charactersIn: "()[]"))
        }.map(key).filter { !$0.isEmpty })
    }

    /// The search entry that is this recording. The title has to agree (credits, spacing and punctuation aside). With an
    /// artist in common the length may differ by up to 3 s; without one (아이유 on Spotify, IU on LRCLIB) only by 1.5 s.
    /// Preferred: a shared artist, then timed lyrics, then the closest length.
    static func best(_ results: [[String: Any]], for track: LyricsTrack) -> [String: Any]? {
        let titles = titleKeys(track.title), names = artistKeys(track.artist)
        typealias Candidate = (record: [String: Any], sameArtist: Bool, timed: Bool, gap: Double)
        let candidates = results.compactMap { record -> Candidate? in
            guard let name = record["trackName"] as? String, !titleKeys(name).isDisjoint(with: titles) else { return nil }
            let sameArtist = !artistKeys(record["artistName"] as? String ?? "").isDisjoint(with: names)
            var gap = 0.0
            if track.duration > 0 {
                guard let length = (record["duration"] as? NSNumber)?.doubleValue else { return nil }
                gap = abs(length - Double(track.duration))
                guard gap <= (sameArtist ? 3 : 1.5) else { return nil }
            } else if !sameArtist {
                return nil                                    // only the title to go on: the artist has to agree
            }
            return (record, sameArtist, !((record["syncedLyrics"] as? String) ?? "").isEmpty, gap)
        }
        return candidates.min { a, b in
            if a.sameArtist != b.sameArtist { return a.sameArtist }
            if a.timed != b.timed { return a.timed }
            return a.gap < b.gap
        }?.record
    }
}

/// Spotify's songs: looked up on LRCLIB. Runs on the lyrics worker queue, so a blocking request is fine there.
final class LRCLibLyricsProvider: LyricsProviding {
    /// The answer body and its HTTP status; a nil status means no answer at all (offline, timed out).
    typealias Fetch = (URLRequest) -> (data: Data?, status: Int?)
    static let base = URL(string: "https://lrclib.net/api/")!
    private let fetch: Fetch
    private let lock = NSLock()
    private var settled: [LyricsTrack: LyricsState] = [:]    // answers LRCLIB gave: asking again would not change them
    init(fetch: @escaping Fetch = LRCLibLyricsProvider.send) { self.fetch = fetch }

    func lookup(_ track: LyricsTrack) -> LyricsState { lookup(track, isCancelled: { false }) }
    func lookup(_ track: LyricsTrack, isCancelled: () -> Bool) -> LyricsState {
        guard !track.title.isEmpty, !track.artist.isEmpty else { return .noLyrics }
        lock.lock(); let known = settled[track]; lock.unlock()
        if let known { return known }
        // The exact signature first: it needs every field, and finds the very recording.
        if !track.album.isEmpty, track.duration > 0 {
            let answer = fetch(Self.request("get", [("track_name", track.title), ("artist_name", track.artist),
                                                    ("album_name", track.album), ("duration", String(track.duration))]))
            if answer.status == 200, let data = answer.data,
               let record = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                return remember(track, LRCLibParser.state(from: record))
            }
            if answer.status != 404 { return .failed }       // offline or busy: the controller tries again later
        }
        if isCancelled() { return .failed }                   // the song changed: this answer is thrown away anyway
        // Albums and credits are often named differently on Spotify: search by the bare title and the first artist, then
        // by a free-text query, then by the title alone, and pick the matching length.
        let title = LRCLibParser.coreTitle(track.title)
        let first = track.artist.components(separatedBy: CharacterSet(charactersIn: ",&")).first?.trimmingCharacters(in: .whitespaces) ?? ""
        let artist = first.isEmpty ? track.artist : first
        // The last try leaves the artist out: LRCLIB may name them in another script (아이유 / IU).
        for query in [[("track_name", title), ("artist_name", artist)], [("q", title + " " + artist)], [("track_name", title)]] {
            if isCancelled() { return .failed }
            let answer = fetch(Self.request("search", query))
            guard answer.status == 200, let data = answer.data,
                  let results = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return .failed }
            if let record = LRCLibParser.best(results, for: track) { return remember(track, LRCLibParser.state(from: record)) }
        }
        return remember(track, .noLyrics)
    }

    private func remember(_ track: LyricsTrack, _ state: LyricsState) -> LyricsState {
        lock.lock(); defer { lock.unlock() }
        if settled.count >= 80 { settled.removeAll(keepingCapacity: true) }
        settled[track] = state
        return state
    }

    static func request(_ endpoint: String, _ query: [(String, String)]) -> URLRequest {
        var components = URLComponents(url: base.appendingPathComponent(endpoint), resolvingAgainstBaseURL: false)!
        components.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) }
        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 10
        // LRCLIB asks clients to name themselves.
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        request.setValue("NotchIsland/\(version) (https://github.com/KusBeoms/NotchIsland)", forHTTPHeaderField: "User-Agent")
        return request
    }

    static func send(_ request: URLRequest) -> (data: Data?, status: Int?) {
        final class Box: @unchecked Sendable {             // written once by the session, read after the semaphore
            var data: Data?, status: Int?
        }
        let box = Box(), done = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: request) { data, response, _ in
            box.data = data; box.status = (response as? HTTPURLResponse)?.statusCode
            done.signal()
        }
        task.resume()
        guard done.wait(timeout: .now() + request.timeoutInterval + 2) == .success else { task.cancel(); return (nil, nil) }
        return (box.data, box.status)
    }
}

/// Where a song's lyrics come from: Music's own cache for Music, LRCLIB for Spotify.
final class PlayerLyricsProvider: LyricsProviding {
    private let music: LyricsProviding
    private let spotify: LyricsProviding
    init(music: LyricsProviding = AppleMusicLyricsProvider(), spotify: LyricsProviding = LRCLibLyricsProvider()) {
        self.music = music; self.spotify = spotify
    }
    private func source(for track: LyricsTrack) -> LyricsProviding { track.player == LyricsTrack.spotify ? spotify : music }
    func lookup(_ track: LyricsTrack) -> LyricsState { source(for: track).lookup(track) }
    func lookup(_ track: LyricsTrack, isCancelled: () -> Bool) -> LyricsState { source(for: track).lookup(track, isCancelled: isCancelled) }
    /// Only Music writes a cache that can change under a song; LRCLIB answers when asked.
    func stamp() -> Date? { music.stamp() }
}
