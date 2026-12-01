import Foundation
import SQLite3

private final class FixtureProvider: LyricsProviding {
    private let lock = NSLock()
    private var calls = 0
    private var answer = LyricsState.notFetched
    var written: Date?                       // what `stamp()` says (main thread only)
    var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
    func set(_ state: LyricsState) { lock.lock(); answer = state; lock.unlock() }
    func lookup(_ track: LyricsTrack) -> LyricsState {
        lock.lock(); defer { lock.unlock() }
        calls += 1
        return answer
    }
    func stamp() -> Date? { written }
}

@main
struct LyricsTests {
    static func main() throws {
        let ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml"><head><metadata>Not a lyric</metadata></head><body><div>
        <p begin="00:01.000" end="3s"><span begin="1s" end="2s">First </span><span begin="2s" end="3s">line</span></p>
        <p begin="5s" dur="2s">Second &amp; final<br/>line</p>
        </div></body></tt>
        """
        let document = AppleLyricsParser.parse(ttml)!
        assert(document.lines.map { $0.text } == ["First line", "Second & final line"])
        assert(document.lines[0].start == 1 && document.lines[0].end == 3)
        assert(document.lines[1].start == 5 && document.lines[1].end == 7)
        assert(document.lines[0].words == [LyricsWord(start: 1, end: 2, range: NSRange(location: 0, length: 5)),
                                            LyricsWord(start: 2, end: 3, range: NSRange(location: 6, length: 4))])
        assert(document.lines[0].words[0].progress(at: 1.5) == 0.5)
        assert(document.lines[0].words[1].progress(at: 1.5) == 0)
        assert(document.lines[0].words[1].progress(at: 4) == 1)
        let liftedWord = document.lines[0].words[0]
        assert(liftedWord.lift(at: 1, emphasis: 1, reduceMotion: false) == 0)
        let risingLift = liftedWord.lift(at: 1.03, emphasis: 1, reduceMotion: false)
        let peakLift = liftedWord.lift(at: 1.9, emphasis: 1, reduceMotion: false)   // rise follows span length (1s -> 0.9s cap)
        assert(risingLift > 0 && risingLift < peakLift)
        assert(abs(peakLift - LyricsWord.liftPeak) < 0.00001)
        let sinking = liftedWord.lift(at: 3.0, emphasis: 1, reduceMotion: false)
        assert(sinking > 0 && sinking < peakLift)                                     // slowly falls back
        assert(liftedWord.lift(at: 1 + LyricsWord.maximumLiftSpan + 0.1, emphasis: 1, reduceMotion: false) == 0)
        let shortWord = LyricsWord(start: 0, end: 0.1, range: NSRange(location: 0, length: 1))
        assert(shortWord.lift(at: 0.4, emphasis: 1, reduceMotion: false) < LyricsWord.liftPeak * 0.3)   // quick syllables barely rise
assert(shortWord.scale(at: 0.4, emphasis: 1, reduceMotion: false) == 1)
assert(abs(liftedWord.scale(at: 1.9 + LyricsWord.swellDelay, emphasis: 1, reduceMotion: false) - (1 + LyricsWord.swellPeak)) < 0.00001)         // slow ones swell...
assert(liftedWord.scale(at: 3.0, emphasis: 1, reduceMotion: false) < 1 + LyricsWord.swellPeak)                         // ...and shrink back slowly
assert(liftedWord.scale(at: 6, emphasis: 1, reduceMotion: false) == 1)
        assert(liftedWord.lift(at: 1.5, emphasis: 0, reduceMotion: false) == 0)
        assert(liftedWord.lift(at: 1.5, emphasis: 1, reduceMotion: true) == 0)
        let composedText = "가😀e\u{301}"
        let composedLine = LyricsLine(start: 0, end: 0.9, text: composedText,
                                     words: [LyricsWord(start: 0, end: 0.9, range: NSRange(location: 0, length: (composedText as NSString).length))])
        let characters = composedLine.characterTimings
        assert(characters.count == 3)
        assert(characters.map(\.range) == [NSRange(location: 0, length: 1), NSRange(location: 1, length: 2), NSRange(location: 3, length: 2)])
        assert(characters[0].start < characters[1].start && characters[1].start < characters[2].start)
        assert(characters[0].lift(at: 0.15, emphasis: 1, reduceMotion: false, minimumRiseDuration: 0.1) > 0)
        assert(characters[1].lift(at: 0.15, emphasis: 1, reduceMotion: false, minimumRiseDuration: 0.1) == 0)
        let quickCharacter = LyricsWord(start: 0, end: 0.08, range: NSRange(location: 0, length: 1))
        let gentleRise = quickCharacter.lift(at: 0.08, emphasis: 1, reduceMotion: false, minimumRiseDuration: 0.24)
        assert(gentleRise > 0 && gentleRise < 0.3) // Short syllables still rise gradually after their timestamp ends.
        assert(quickCharacter.lift(at: 0.24, emphasis: 1, reduceMotion: false, minimumRiseDuration: 0.24) > 0)
        let softStart = quickCharacter.lift(at: 0.032, emphasis: 1, reduceMotion: false, minimumRiseDuration: 0.32) / quickCharacter.lift(at: 0.32, emphasis: 1, reduceMotion: false, minimumRiseDuration: 0.32)
        let softEnd = quickCharacter.lift(at: 0.288, emphasis: 1, reduceMotion: false, minimumRiseDuration: 0.32) / quickCharacter.lift(at: 0.32, emphasis: 1, reduceMotion: false, minimumRiseDuration: 0.32)
        assert(softStart < 0.005 && softEnd > 0.995)
        // Motion curves are continuous: no step larger than a small bound between 1ms samples.
        var previousLift = 0.0
        for step in 0...5000 {
            let value = liftedWord.lift(at: 1 + Double(step) * 0.001, emphasis: 1, reduceMotion: false)
            assert(abs(value - previousLift) < 0.01); previousLift = value
        }
        assert(abs(softStart + softEnd - 1) < 0.00001)


        assert(document.window(at: 0).current == "First line")
        assert(document.window(at: 1).current == "First line")
        assert(document.window(at: 4) == LyricsWindow(current: "First line", next: "Second & final line"))
        // The list glides over the pause and arrives `scrollLead` before the next line is sung.
        assert(LyricsTimeline.scrollLead == 0.1)
        assert(document.position(at: 3) == 0 && abs(document.position(at: 3.95) - 0.5) < 0.00001 && document.position(at: 4.9) == 1)
        assert(document.position(at: 3.5) < document.position(at: 4.5))
        assert(document.window(at: 5).current == "Second & final line")
        assert(document.window(at: 8).current == "Second & final line")
        assert(document.window(at: 2).current == "First line") // Backward seek.
        assert(AppleLyricsParser.time("1500ms") == 1.5)
        assert(AppleLyricsParser.time("01:02:03.5") == 3723.5)
        for invalid in ["-1s", "nan", "inf", "bad", "1::2"] { assert(AppleLyricsParser.time(invalid) == nil) }
        assert(AppleLyricsParser.parse("<tt><body><p>broken") == nil)
        assert(AppleLyricsParser.parse("<other><body><p>wrong root</p></body></other>") == nil)
        assert(AppleLyricsParser.parse("<tt><body><p>Untimed lyric</p></body></tt>")?.lines.isEmpty == true)
        let spansOnly = AppleLyricsParser.parse("<tt><body><p><span begin='2s' end='4s'>Timed</span></p></body></tt>")!
        assert(spansOnly.lines.first?.start == 2)
        let nested = AppleLyricsParser.parse("<tt><body><p><span begin='1s' end='3s'><span begin='1s' end='2s'>한 </span><span begin='2s' end='3s'>😀글</span></span></p></body></tt>")!
        assert(nested.lines[0].text == "한 😀글" && nested.lines[0].words.count == 2)
        assert(nested.lines[0].words[1].range == NSRange(location: 2, length: 3))
        let partial = AppleLyricsParser.parse("<tt><body><p begin='0s' end='4s'><span begin='0s' end='4s'>First <span begin='2s' end='4s'>second</span> last</span></p></body></tt>")!
        let partialWords = partial.lines[0].words
        assert(partialWords.map { (partial.lines[0].text as NSString).substring(with: $0.range) } == ["First", "second", "last"])
        assert(partialWords[1].start == 2 && partialWords[1].end == 4) // Preserve the explicit child timing.
        let mixed = AppleLyricsParser.parse("<tt><body><p begin='0s' end='2s'>Timed</p><p>Untimed</p></body></tt>")!
        assert(mixed.hasUntimedLines && mixed.plainText == "Timed\nUntimed")
        assert(!document.hasUntimedLines)
        let cdata = AppleLyricsParser.parse("<tt><body><p begin='1s'><![CDATA[한 줄]]></p></body></tt>")!
        assert(cdata.lines[0].text == "한 줄")
        let sameStart = AppleLyricsParser.parse("<tt><body><p begin='1s'>Voice A</p><p begin='1s'>Voice B</p><p begin='3s'>Next</p></body></tt>")!
        assert(sameStart.lines.map(\.text) == ["Voice A", "Voice B", "Next"])     // voices stay separate lines, in order
        assert(sameStart.lines[0].end == 3 && sameStart.lines[1].end == 3)
        assert(LyricsTimeline(document: sameStart).focus(at: 1.5) == 0...1)
        let external = "<!DOCTYPE tt [<!ENTITY external SYSTEM 'file:///nonexistent/lyrics-secret'>]><tt><body><p>&external;</p></body></tt>"
        assert(AppleLyricsParser.parse(external) == nil)

        let writers = AppleLyricsParser.parse("<tt><head><metadata><songwriters><songwriter>Choi Yu Ree</songwriter><songwriter>Choi Yu Ree</songwriter></songwriters></metadata></head><body><p begin='0s' end='1s'>A</p></body></tt>")!
        assert(writers.songwriters == ["Choi Yu Ree"])
        let noGap = LyricsDocument(lines: [LyricsLine(start: 0, end: 1, text: "A"), LyricsLine(start: 1, end: 2, text: "B")], plainText: "A B")
        let noGapTimeline = LyricsTimeline(document: noGap)
        assert(noGapTimeline.position(at: 0.85) == 0 && noGapTimeline.position(at: 0.91) == 1)     // moves on early...
        assert(noGapTimeline.emphasis(of: 0, at: 0.95, position: 1) == 1)                           // ...while still lit as it is sung
        var follower = LyricsScrollFollower()
        follower.reset(to: 0)
        for _ in 0..<60 {
            let before = follower.position
            follower.advance(toward: 1, deltaTime: 1.0 / 60)
            assert(follower.position > before && follower.position - before <= follower.maximumSpeed / 60 + 0.00001)
        }
        assert(follower.position > 0.999 && follower.position < 1)
        // Variable row heights: 1, 2 and 5 wrapped lines stacked by cumulative height (line 20, gap 20).
        func near(_ a: Double, _ b: Double) -> Bool { abs(a - b) < 1e-9 }
        let stack = LyricsRowLayout.centers(lines: [1, 2, 5, 1], lineHeight: 20, gap: 20)
        assert(stack.count == 4 && stack[0] == 0)
        assert(near(stack[1], 30 + 20) && near(stack[2], stack[1] + 70 + 20) && near(stack[3], stack[2] + 60 + 20))
        let uniform = LyricsRowLayout.centers(lines: [1, 1, 1], lineHeight: 20, gap: 20)
        assert(uniform == [0, 40, 80])                                   // one-line rows keep the old fixed pitch
        assert(LyricsRowLayout.centers(lines: [], lineHeight: 20, gap: 20).isEmpty)
        assert(LyricsRowLayout.centers(lines: [0], lineHeight: 20, gap: 20) == [0])
        // Fractional positions interpolate linearly between neighbouring centres and are continuous at the integers.
        assert(near(LyricsRowLayout.center(at: 1, centers: stack, pitch: 40), stack[1]))
        assert(near(LyricsRowLayout.center(at: 1.5, centers: stack, pitch: 40), (stack[1] + stack[2]) / 2))
        assert(near(LyricsRowLayout.center(at: 0.25, centers: stack, pitch: 40), stack[1] * 0.25))
        var previous = LyricsRowLayout.center(at: 0, centers: stack, pitch: 40)
        for step in 1...300 {                                            // monotonic, bounded steps: no jump when rows change height
            let value = LyricsRowLayout.center(at: Double(step) / 100, centers: stack, pitch: 40)
            assert(value >= previous && value - previous <= (stack[2] - stack[1]) / 100 + 1e-9)
            previous = value
        }
        // Boundary indices: clamped to the ends, extended by the edge pitch beyond them.
        assert(near(LyricsRowLayout.center(at: 3, centers: stack, pitch: 40), stack[3]))
        assert(near(LyricsRowLayout.center(at: 4, centers: stack, pitch: 40), stack[3] + (stack[3] - stack[2])))
        assert(near(LyricsRowLayout.center(at: -1, centers: stack, pitch: 40), -stack[1]))
        assert(LyricsRowLayout.center(at: 2.5, centers: [7], pitch: 40) == 7 + 2.5 * 40)
        assert(LyricsRowLayout.center(at: 1, centers: [], pitch: 40) == 0)
        // A width change re-wraps the same lyric: the same positions simply map onto the new heights.
        let wide = LyricsRowLayout.centers(lines: [2, 1], lineHeight: 20, gap: 20)
        let narrow = LyricsRowLayout.centers(lines: [4, 1], lineHeight: 20, gap: 20)
        assert(near(narrow[1] - wide[1], 20) && near(LyricsRowLayout.center(at: 0, centers: narrow, pitch: 40), 0))
        // Capacity: lines that fit the band; always at least one.
        assert(LyricsRowLayout.capacity(viewportHeight: 88, lineHeight: 19, margin: 4) == 4)
        assert(LyricsRowLayout.capacity(viewportHeight: 10, lineHeight: 19, margin: 4) == 1)
        assert(LyricsRowLayout.capacity(viewportHeight: 100, lineHeight: 0, margin: 4) == 1)
        let longGap = LyricsDocument(lines: [LyricsLine(start: 0, end: 1, text: "A"), LyricsLine(start: 10, end: 11, text: "B")], plainText: "A B", songwriters: ["Writer"])
        let longTimeline = LyricsTimeline(document: longGap)
        assert(longTimeline.slots[1].kind == .waiting)
        assert(longTimeline.position(at: 2) == 1 && longTimeline.position(at: 9) == 1)
        assert(longTimeline.slots.last?.kind == .credits && longTimeline.position(at: 12) == 3)
        let dotsEarly = LyricsTimeline.dotBrightness(at: 2.5, start: 1, end: 10)
        let dotsMiddle = LyricsTimeline.dotBrightness(at: 5.5, start: 1, end: 10)
        assert(dotsEarly[0] > dotsEarly[1] && dotsEarly[1] == dotsEarly[2])
        assert(dotsMiddle[0] > dotsMiddle[1] && dotsMiddle[1] > dotsMiddle[2])
        let intro = LyricsTimeline(document: LyricsDocument(lines: [LyricsLine(start: 10, end: 12, text: "Intro")], plainText: "Intro"))
        assert(intro.slots.first?.kind == .waiting && intro.position(at: 9) == 0)

        // Duets: every second person who sings is on the right, in the declared order; groups and others stay left.
        func voiced(_ body: String) -> LyricsDocument {
            AppleLyricsParser.parse("<tt xmlns='http://www.w3.org/ns/ttml' xmlns:ttm='http://www.w3.org/ns/ttml#metadata'><head><metadata>"
                + "<ttm:agent type='person' xml:id='v1'/><ttm:agent type='other' xml:id='v2000'/><ttm:agent type='person' xml:id='v2'/>"
                + "<ttm:agent type='person' xml:id='v3'/><ttm:agent type='group' xml:id='v1000'/></metadata></head><body><div>"
                + body + "</div></body></tt>")!
        }
        func sung(_ agent: String, _ begin: Int, _ text: String) -> String {
            "<p begin='\(begin)s' end='\(begin + 1)s' ttm:agent='\(agent)'>\(text)</p>"
        }
        let trio = voiced(sung("v2000", 0, "Hey") + sung("v2", 1, "B") + sung("v1", 2, "A") + sung("v3", 3, "C") + sung("v1000", 4, "All"))
        assert(trio.lines.map(\.trailing) == [false, true, false, false, false])     // v1 left although v2 sings first
        assert(trio.trailingPlainLines == [1] && trio.isTwoSided && trio.followsPlayback)
        let pair = voiced(sung("v1", 0, "A") + sung("v3", 1, "C"))                  // a voice that does not sing takes no side
        assert(pair.lines.map(\.trailing) == [false, true])
        let solo = voiced(sung("v1", 0, "A") + sung("v1", 1, "A again"))
        assert(!solo.isTwoSided && !document.isTwoSided)
        // Partly or wholly untimed lyrics are a list to read, every line with its side.
        let list = voiced("<p ttm:agent='v1'>One</p><p ttm:agent='v2'>Two</p>")
        assert(!list.followsPlayback && list.readingLines.map(\.text) == ["One", "Two"])
        assert(list.readingLines.map(\.trailing) == [false, true])
        assert(!mixed.followsPlayback && mixed.readingLines.map(\.text) == ["Timed", "Untimed"])

        // Two lines sung at once are framed together and both stay lit; the tail of a held syllable changes nothing.
        func timeline(_ spans: [(Double, Double)]) -> LyricsTimeline {
            let lines = spans.enumerated().map { LyricsLine(start: $0.element.0, end: $0.element.1, text: "\($0.offset)") }
            return LyricsTimeline(document: LyricsDocument(lines: lines, plainText: lines.map(\.text).joined(separator: "\n")))
        }
        let duet = timeline([(0, 4), (2, 5), (9, 10)])
        assert(duet.joinsPrevious(1) && !duet.joinsPrevious(0) && !duet.joinsPrevious(2))
        assert(duet.focus(at: 1.8) == 0...0 && duet.focus(at: 1.95) == 0...1)           // framed a moment before the second voice
        assert(duet.position(at: 2.5) == 0.5)
        for time in [2.5, 3.0, 3.9] {
            assert(duet.emphasis(of: 0, at: time, position: 0.5) == 1 && duet.emphasis(of: 1, at: time, position: 0.5) == 1)
        }
        assert(duet.focus(at: 4) == 1...1)                                           // the first voice is done
        assert(duet.emphasis(of: 0, at: 4.4, position: 0.5) == 0 && duet.emphasis(of: 1, at: 4.4, position: 1) == 1)
        let tail = timeline([(0, 4), (3.7, 6)])
        assert(!tail.joinsPrevious(1) && tail.focus(at: 3.8) == 1...1 && tail.position(at: 3.65) == 1)
        assert(tail.emphasis(of: 0, at: 3.9, position: 1) == 1)                       // still being sung: still lit
        assert(tail.emphasis(of: 0, at: 4.5, position: 0.7) == 0)                     // finished while the next one is sung
        // A long note outlasting two short lines: the line between them gives up its light, the note keeps its own.
        let held = timeline([(0, 7), (1, 2.5), (3, 5)])
        assert(held.joinsPrevious(1) && held.joinsPrevious(2) && held.focus(at: 3.5) == 0...2 && held.position(at: 3.5) == 1)
        assert(held.emphasis(of: 0, at: 3.5, position: 1) == 1 && held.emphasis(of: 2, at: 3.5, position: 1) == 1)
        assert(held.emphasis(of: 1, at: 3.5, position: 1) == 0)
        assert(held.focus(at: 5.5) == 0...2 && held.focus(at: 7) == 2...2)
        // Rests and credits wait for the longest note, not just for the last line to begin or end.
        let outlasting = timeline([(0, 12), (2, 3), (13, 14)])
        assert(!outlasting.slots.contains { $0.kind == .waiting })
        assert(timeline([(0, 12), (2, 3)]).slots.last!.start == 12.8)
        assert(timeline([(0, 12), (2, 3), (20, 21)]).slots.first { $0.kind == .waiting }!.start == 12)
        assert(LyricsTimeline.together((0, 1.09), (0.09, 1.09)) && !LyricsTimeline.together((0, 5.09), (4.33, 8.54)))

        // Pausing releases presentation motion without advancing the karaoke clock.
        var envelope = LyricsMotionEnvelope()
        envelope.advance(playing: true, frameTime: 0)
        envelope.advance(playing: false, frameTime: 1)
        assert(envelope.gain == 1 && !envelope.settled)
        var lastGain = envelope.gain
        for frame in 1...120 {
            envelope.advance(playing: false, frameTime: 1 + Double(frame) / 120)
            assert(envelope.gain <= lastGain && envelope.gain >= 0)
            lastGain = envelope.gain
        }
        assert(envelope.gain == 0 && envelope.settled)
        envelope.advance(playing: true, frameTime: 2.1)
        assert(envelope.gain == 0) // Resume has no instantaneous lift/swell jump.
        envelope.advance(playing: true, frameTime: 2.225)
        assert(abs(envelope.gain - 0.5) < 0.00001)
        let interruptedGain = envelope.gain
        envelope.advance(playing: false, frameTime: 2.23)
        assert(envelope.gain == interruptedGain)
        envelope.advance(playing: false, frameTime: 4)
        assert(envelope.gain == 0 && envelope.settled)
        envelope.advance(playing: true, frameTime: 5, reset: true)
        assert(envelope.gain == 1)
        envelope.advance(playing: true, frameTime: 5.1, reduceMotion: true)
        assert(envelope.gain == 0 && envelope.settled)
        for _ in 0...240 { follower.advance(toward: 1, deltaTime: 1.0 / 120) }
        assert(follower.position == 1) // Followers stop requesting frames after a finite settling time.

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = directory.appendingPathComponent("fsCachedData")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let track = LyricsTrack(title: "Fixture Song", artist: "Fixture Artist", album: "Fixture Album", duration: 120, catalogID: "123")
        let song: [String: Any] = ["id": "123", "attributes": ["name": track.title, "artistName": track.artist,
                         "albumName": track.album, "durationInMillis": 120000],
                         "relationships": ["syllable-lyrics": ["data": [["attributes": ["ttmlLocalizations": ttml]]]]]]
        let data = try JSONSerialization.data(withJSONObject: ["data": [song]])
        let provider = AppleMusicLyricsProvider(root: directory)
        assert(AppleMusicLyricsProvider(root: directory.appendingPathComponent("gone")).lookup(track) == .cacheGone)
        assert(provider.lookup(track) == .cacheGone)             // the folder is there but Music's database is not
        assert(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("Cache.db").path))
        try data.write(to: files.appendingPathComponent("fixture"))
        assert(provider.lookup(track) == .document(document)) // Directory fallback with no database.
        var malformedSong = song
        malformedSong["relationships"] = ["syllable-lyrics": ["data": [["attributes": ["ttmlLocalizations": "<tt>broken"]]]]]
        try JSONSerialization.data(withJSONObject: ["data": [malformedSong]]).write(to: files.appendingPathComponent("fixture"))
        assert(provider.lookup(track) == .failed)
        try data.write(to: files.appendingPathComponent("fixture"))
        var other = track; other.catalogID = "999"
        assert(provider.lookup(other) == .cacheGone)             // (no database: nothing else to say)
        // An empty but healthy database from here on.
        var db: OpaquePointer?
        let schema = "CREATE TABLE cfurl_cache_response(entry_ID INTEGER,request_key TEXT,time_stamp REAL); CREATE TABLE cfurl_cache_receiver_data(entry_ID INTEGER,isDataOnFS INTEGER,receiver_data BLOB);"
        assert(sqlite3_open(directory.appendingPathComponent("Cache.db").path, &db) == SQLITE_OK)
        assert(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        assert(provider.lookup(other) == .notFetched)
        // Music asks with filter[equivalents]: the entry standing for the playing song can carry another id.
        var standIn = song
        standIn["id"] = "456"
        let mapped: [String: Any] = ["data": [standIn], "meta": ["filters": ["equivalents": ["123": [["id": "456", "type": "songs"]]]]]]
        try JSONSerialization.data(withJSONObject: mapped).write(to: files.appendingPathComponent("fixture"))
        assert(provider.lookup(track) == .document(document))
        assert(provider.lookup(other) == .notFetched)            // the mapping speaks for the asked id only
        // The catalog says whether a song has lyrics at all.
        func catalogOnly(hasLyrics: Bool) throws {
            let entry: [String: Any] = ["id": "123", "attributes": ["name": track.title, "artistName": track.artist, "durationInMillis": 120000,
                                                                    "hasLyrics": hasLyrics]]
            try JSONSerialization.data(withJSONObject: ["data": [entry]]).write(to: files.appendingPathComponent("fixture"))
        }
        try catalogOnly(hasLyrics: false)
        assert(provider.lookup(track) == .noLyrics)
        assert(provider.lookup(other) == .notFetched)            // another song's answer says nothing
        try catalogOnly(hasLyrics: true)
        assert(provider.lookup(track) == .notFetched)            // it has lyrics, they are just not here
        let written = provider.stamp()
        assert(written != nil && AppleMusicLyricsProvider(root: directory.appendingPathComponent("gone")).stamp() == nil)
        try FileManager.default.setAttributes([.modificationDate: written!.addingTimeInterval(5)], ofItemAtPath: directory.appendingPathComponent("Cache.db").path)
        assert(provider.stamp() != written)                      // a write to the cache shows
        try data.write(to: files.appendingPathComponent("fixture"))
        try FileManager.default.removeItem(at: directory.appendingPathComponent("Cache.db"))
        other = track; other.catalogID = ""; other.duration = 122
        assert(provider.lookup(other) == .document(document))
        other.duration = 123
        assert(provider.lookup(other) == .cacheGone)
        other = track; other.catalogID = ""; other.album = "Fixture Album (Deluxe)"
        assert(provider.lookup(other) == .document(document)) // Album suffixes and localisations do not block a match.
        other.duration = 150
        assert(provider.lookup(other) == .cacheGone)
        try Data("invalid database".utf8).write(to: directory.appendingPathComponent("Cache.db"))
        assert(provider.lookup(track) == .document(document)) // Schema failure still reads cached files.
        try FileManager.default.removeItem(at: directory.appendingPathComponent("Cache.db"))

        assert(sqlite3_open(directory.appendingPathComponent("Cache.db").path, &db) == SQLITE_OK)
        assert(sqlite3_exec(db, schema + "INSERT INTO cfurl_cache_response VALUES(1,'fixture/syllable-lyrics?filter[equivalents]=123',1);", nil, nil, nil) == SQLITE_OK)
        var statement: OpaquePointer?
        assert(sqlite3_prepare_v2(db, "INSERT INTO cfurl_cache_receiver_data VALUES(1,0,?)", -1, &statement, nil) == SQLITE_OK)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, 1, $0.baseAddress, Int32($0.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        assert(sqlite3_step(statement) == SQLITE_DONE)
        sqlite3_finalize(statement); sqlite3_close(db)
        try FileManager.default.removeItem(at: files.appendingPathComponent("fixture"))
        assert(provider.lookup(track) == .document(document)) // Inline cache body.

        // The playing song's own request is found even when 160 newer lyrics requests have piled up on top of it.
        assert(sqlite3_open(directory.appendingPathComponent("Cache.db").path, &db) == SQLITE_OK)
        for i in 2...170 {
            assert(sqlite3_exec(db, "INSERT INTO cfurl_cache_response VALUES(\(i),'fixture/syllable-lyrics?filter[equivalents]=9\(i)',\(i)); INSERT INTO cfurl_cache_receiver_data VALUES(\(i),0,'{}');", nil, nil, nil) == SQLITE_OK)
        }
        sqlite3_close(db)
        assert(provider.lookup(track) == .document(document))
        other = track; other.catalogID = ""                   // without an id only the latest ones are searched
        assert(provider.lookup(other) == .notFetched)

        // An older catalog answer that only names the song (not a lyrics request) can still say it has no lyrics.
        assert(sqlite3_open(directory.appendingPathComponent("Cache.db").path, &db) == SQLITE_OK)
        assert(sqlite3_exec(db, "DELETE FROM cfurl_cache_response WHERE entry_ID=1; DELETE FROM cfurl_cache_receiver_data WHERE entry_ID=1; INSERT INTO cfurl_cache_response VALUES(500,'fixture/catalog?ids[songs]=123,7',0); INSERT INTO cfurl_cache_receiver_data VALUES(500,0,'{\"data\":[{\"id\":\"123\",\"attributes\":{\"hasLyrics\":false}}]}');", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        assert(provider.lookup(track) == .noLyrics)

        let fixture = FixtureProvider()
        let controller = LyricsController(provider: fixture)
        other = track; other.title = "Another"
        controller.select(track)
        let oldRequest = controller.requestID
        controller.select(other)
        controller.accept(.document(document), for: track, request: oldRequest)
        assert(controller.state == .idle) // Late result must not leak to the new song.
        controller.select(track)
        let now = Date()
        func scan(_ seconds: TimeInterval) { controller.refreshIfNeeded(now: now.addingTimeInterval(seconds)); waitUntil { !controller.loading } }
        func idleAt(_ seconds: TimeInterval) -> Bool { controller.refreshIfNeeded(now: now.addingTimeInterval(seconds)); return !controller.loading }
        controller.refreshIfNeeded(now: now)
        controller.refreshIfNeeded(now: now.addingTimeInterval(0.5))
        waitUntil { !controller.loading }
        assert(controller.state == .loading && fixture.count == 1) // A new song: Music may still be bringing them in...
        assert(idleAt(0.5))
        scan(1); scan(2); scan(3)
        assert(controller.state == .loading && fixture.count == 4) // ...so it is looked up every second for a while.
        scan(4)
        assert(controller.state == .notFetched && fixture.count == 5)
        assert(idleAt(13) && fixture.count == 5)                  // Negative results back off.
        controller.suspend()
        assert(idleAt(13) && fixture.count == 5)                  // Closing and reopening does not defeat the back-off.
        scan(14)
        assert(fixture.count == 6)
        assert(idleAt(30) && fixture.count == 6)                  // The second miss waits 30s.
        fixture.written = now.addingTimeInterval(30)
        scan(31)
        assert(fixture.count == 7)                                // Music wrote to its cache: no waiting.
        fixture.written = now.addingTimeInterval(31.5)
        assert(idleAt(32) && fixture.count == 7)                  // ...but not more often than every other second,
        scan(33.5)
        assert(fixture.count == 8)
        assert(idleAt(40) && fixture.count == 8)                  // and not again for a write already looked at.
        controller.requestNow()
        scan(41)
        assert(fixture.count == 9 && controller.state == .notFetched) // no flicker back to "preparing" on a repeat look
        controller.requestNow(force: true)
        scan(42)
        assert(fixture.count == 10 && controller.state == .loading)   // the reload button starts over

        // Asking Music to fetch: "preparing" until they land, or until the wait is over.
        controller.expect(now: now.addingTimeInterval(50))
        assert(controller.state == .loading)
        scan(50); scan(55); scan(64)
        assert(controller.state == .loading)
        scan(66)
        assert(controller.state == .notFetched)
        controller.expect(now: now.addingTimeInterval(70))
        scan(70)
        controller.stopExpecting()
        scan(70.5)
        assert(controller.state == .notFetched)                      // asking failed: said at once
        controller.expect(now: now.addingTimeInterval(80))
        fixture.set(.noLyrics)
        scan(80)
        assert(controller.state == .noLyrics)                        // a definite answer is never held back
        fixture.set(.cacheGone)
        controller.requestNow(force: true)
        scan(90)
        assert(controller.state == .loading)                         // a just restarted Music has no cache for a moment
        scan(95)
        assert(controller.state == .cacheGone)

        fixture.set(.notFetched)
        controller.accept(.document(document), for: track, request: controller.requestID)
        controller.select(other); controller.select(track)
        assert(controller.state == .document(document)) // Reopening a cached song needs no new I/O.
        let seen = fixture.count
        assert(idleAt(100) && fixture.count == seen)
        controller.expect(now: now.addingTimeInterval(100))
        assert(controller.state == .document(document)) // nothing to ask for
        controller.requestNow(force: true)
        scan(101)
        assert(fixture.count == seen + 1 && controller.state == .notFetched) // Explicit reload bypasses a successful cached document.
        controller.select(other)
        controller.refreshIfNeeded(now: now.addingTimeInterval(200))
        let closedRequest = controller.requestID
        controller.suspend()
        controller.accept(.document(document), for: other, request: closedRequest)
        assert(controller.state == .idle)
        print("Lyrics TTML, timing, cache matching, SQLite fallback and request lifecycle checks passed")
    }
    static func waitUntil(_ condition: () -> Bool) {
        let end = Date().addingTimeInterval(2)
        while !condition(), Date() < end { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        assert(condition())
    }
}
