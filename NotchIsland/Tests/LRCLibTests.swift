import Foundation

/// Answers LRCLIB requests from fixtures and records what was asked (no network).
private final class FakeLRCLib {
    var answers: [String: (Data?, Int?)] = [:]        // endpoint ("get" / "search") -> answer
    var asked: [URLRequest] = []
    func fetch(_ request: URLRequest) -> (data: Data?, status: Int?) {
        asked.append(request)
        let answer = answers[request.url!.lastPathComponent] ?? (nil, nil)
        return (answer.0, answer.1)
    }
}

private struct Fixed: LyricsProviding {
    let answer: LyricsState
    func lookup(_ track: LyricsTrack) -> LyricsState { answer }
    func stamp() -> Date? { Date(timeIntervalSince1970: 42) }
}

private func json(_ object: Any) -> Data { try! JSONSerialization.data(withJSONObject: object) }
private func query(_ request: URLRequest) -> [String: String] {
    let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
    return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
}

@main
struct LRCLibTests {
    static func main() {
        // Times: minutes and seconds with or without a fraction; metadata tags are not times.
        assert(LRCLibParser.time("01:02.50") == 62.5)
        assert(LRCLibParser.time("00:07") == 7)
        assert(LRCLibParser.time("00:03:25") == 3.25)
        assert(LRCLibParser.time("ar:Someone") == nil && LRCLibParser.time("00:75.00") == nil && LRCLibParser.time("") == nil)

        // Synced lyrics: sorted, repeated stamps share a text, word stamps and metadata are dropped, an empty line is a rest.
        let synced = """
        [ar:Artist]
        [00:12.00]First line
        [00:20.00][00:40.00]Chorus <00:20.50>with <00:21.00>words
        [00:30.00]
        [00:31.50]After the rest
        """
        let document = LRCLibParser.parse(synced: synced, plain: "ignored")!
        assert(document.lines.map(\.text) == ["First line", "Chorus with words", "After the rest", "Chorus with words"])
        assert(document.lines.map(\.start) == [12, 20, 31.5, 40])
        assert(document.lines[1].end == 30 && document.lines[0].end == nil)        // the rest ends the line before it
        assert(document.followsPlayback && document.plainText.components(separatedBy: "\n").count == 4)

        // Plain lyrics only: a list to read, not one that follows the song.
        let plain = LRCLibParser.parse(synced: nil, plain: "  One\r\nTwo  \n")!
        assert(plain.lines.isEmpty && plain.plainText == "One\nTwo" && plain.hasUntimedLines && !plain.followsPlayback)
        assert(LRCLibParser.parse(synced: "", plain: "  ") == nil)
        assert(LRCLibParser.state(from: ["instrumental": true, "plainLyrics": "la"]) == .noLyrics)
        assert(LRCLibParser.state(from: ["syncedLyrics": NSNull(), "plainLyrics": NSNull()]) == .noLyrics)

        // Search results: same song and artist (case and accents aside), length within 3 s, timed before untimed.
        let song = LyricsTrack(title: "Café Song", artist: "The Band", album: "Single", duration: 200, catalogID: "", player: LyricsTrack.spotify)
        let results: [[String: Any]] = [
            ["trackName": "Cafe song", "artistName": "the band", "duration": 260, "syncedLyrics": "[00:01.00]far"],
            ["trackName": "Café Song", "artistName": "The Band", "duration": 201, "plainLyrics": "untimed"],
            ["trackName": "Café Song", "artistName": "Other", "duration": 200, "syncedLyrics": "[00:01.00]other"],
            ["trackName": "CAFÉ SONG", "artistName": "The Band", "duration": 202.5, "syncedLyrics": "[00:01.00]timed"],
        ]
        assert(LRCLibParser.best(results, for: song)?["syncedLyrics"] as? String == "[00:01.00]timed")
        assert(LRCLibParser.best([results[0], results[2]], for: song) == nil)

        // Credits are named differently on Spotify and LRCLIB: the bare title and any shared artist are enough.
        assert(LRCLibParser.coreTitle("CREDIT (Feat. 염따, 기리보이, Zion.T)") == "CREDIT")
        assert(LRCLibParser.coreTitle("Credit (feat. YUMDDA, GIRIBOY & Zion.T)") == "Credit")
        assert(LRCLibParser.coreTitle("Song [with Someone] (Remix)") == "Song (Remix)")
        assert(LRCLibParser.coreTitle("Song feat. Someone") == "Song" && LRCLibParser.coreTitle("Stay With Me") == "Stay With Me")
        assert(LRCLibParser.artists("릴보이, 염따 & Zion.T") == ["릴보이", "염따", "zion.t"])
        let credit = LyricsTrack(title: "CREDIT (Feat. 염따, 기리보이, Zion.T)", artist: "릴보이", album: "Show Me The Money 9 Final",
                                 duration: 246, catalogID: "", player: LyricsTrack.spotify)
        let creditResults: [[String: Any]] = [["trackName": "Credit (feat. YUMDDA, GIRIBOY & Zion.T)", "artistName": "릴보이",
                                               "albumName": "쇼미더머니 9 Final", "duration": 247.0, "syncedLyrics": "[00:10.00]credit"]]
        assert(LRCLibParser.best(creditResults, for: credit) != nil)
        let creditFake = FakeLRCLib()
        creditFake.answers["get"] = (nil, 404)
        creditFake.answers["search"] = (json(creditResults), 200)
        guard case .document = LRCLibLyricsProvider(fetch: creditFake.fetch).lookup(credit) else { fatalError("expected lyrics") }
        assert(query(creditFake.asked[1]) == ["track_name": "CREDIT", "artist_name": "릴보이"])

        // The exact signature is tried first, with every field.
        let fake = FakeLRCLib()
        fake.answers["get"] = (json(["syncedLyrics": "[00:05.00]Hello"]), 200)
        let provider = LRCLibLyricsProvider(fetch: fake.fetch)
        guard case .document(let found) = provider.lookup(song) else { fatalError("expected lyrics") }
        assert(found.lines.map(\.text) == ["Hello"] && fake.asked.count == 1)
        assert(query(fake.asked[0]) == ["track_name": "Café Song", "artist_name": "The Band", "album_name": "Single", "duration": "200"])
        assert(fake.asked[0].value(forHTTPHeaderField: "User-Agent")?.hasPrefix("NotchIsland/") == true)
        _ = provider.lookup(song)
        assert(fake.asked.count == 1)                 // an answer is kept: the same song is not asked about again

        // Not found by signature: search by title and artist.
        let searching = FakeLRCLib()
        searching.answers["get"] = (json(["message": "not found"]), 404)
        searching.answers["search"] = (json(results), 200)
        guard case .document(let searched) = LRCLibLyricsProvider(fetch: searching.fetch).lookup(song) else { fatalError("expected lyrics") }
        assert(searched.lines.map(\.text) == ["timed"] && searching.asked.map { $0.url!.lastPathComponent } == ["get", "search"])
        assert(query(searching.asked[1]) == ["track_name": "Café Song", "artist_name": "The Band"])

        // Nothing matching: no lyrics, and that answer is kept too.
        let nothing = FakeLRCLib()
        nothing.answers["get"] = (nil, 404)
        nothing.answers["search"] = (json([] as [Any]), 200)
        let empty = LRCLibLyricsProvider(fetch: nothing.fetch)
        assert(empty.lookup(song) == .noLyrics && empty.lookup(song) == .noLyrics && nothing.asked.count == 3)
        assert(query(nothing.asked[2]) == ["q": "Café Song The Band"])     // the free-text search is the last try

        // Offline or busy: failed, and asked again next time (the controller backs off between tries).
        let offline = FakeLRCLib()
        let down = LRCLibLyricsProvider(fetch: offline.fetch)
        assert(down.lookup(song) == .failed && down.lookup(song) == .failed && offline.asked.count == 2)
        offline.answers["get"] = (nil, 429)
        assert(down.lookup(song) == .failed && offline.asked.count == 3)

        // Without an album the signature cannot be used: straight to the search.
        let noAlbum = FakeLRCLib()
        noAlbum.answers["search"] = (json(results), 200)
        var albumless = song; albumless.album = ""
        _ = LRCLibLyricsProvider(fetch: noAlbum.fetch).lookup(albumless)
        assert(noAlbum.asked.map { $0.url!.lastPathComponent } == ["search"])

        // A song that changed while the signature was asked about stops before searching.
        let cancelled = FakeLRCLib()
        cancelled.answers["get"] = (nil, 404)
        assert(LRCLibLyricsProvider(fetch: cancelled.fetch).lookup(song, isCancelled: { true }) == .failed && cancelled.asked.count == 1)

        // Routing: Spotify's songs go to LRCLIB, everything else to Music's cache; the cache stamp is Music's.
        let doc = LyricsDocument(lines: [], plainText: "lrclib")
        let router = PlayerLyricsProvider(music: Fixed(answer: .notFetched), spotify: Fixed(answer: .document(doc)))
        assert(router.lookup(song) == .document(doc))
        var musicSong = song; musicSong.player = LyricsTrack.music
        assert(router.lookup(musicSong) == .notFetched && router.lookup(musicSong, isCancelled: { false }) == .notFetched)
        assert(router.stamp() == Date(timeIntervalSince1970: 42))
        assert(LyricsTrack.lyricsPlayers == ["com.apple.Music", "com.spotify.client"])

        print("LRCLIB lyrics checks passed")
    }
}
