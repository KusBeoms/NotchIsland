import AppKit

// MARK: - More than one player: `media` is the first, `others` the rest; each is an activity of its own.

/// A player besides the first, with what its card and its icon show.
struct OtherPlayer {
    var media: Media
    var artwork: NSImage? = nil
    var color: NSColor = accent
    var lastPlayingAt = Date()
    var artworkFor = ""
}

extension App {
    static let maxOthers = 2
    /// A player that dropped out of the list may only be changing tracks: it is given this long to come back.
    static let absenceGrace: TimeInterval = 1.5

    func other(_ app: String) -> OtherPlayer? { others.first { $0.media.bundleID == app } }
    var anyPlaying: Bool { media?.playing == true || others.contains { $0.media.playing } }

    static func isMedia(_ k: ActKind?) -> Bool {
        switch k {
        case .media?, .otherMedia?: return true
        default: return false
        }
    }

    /// The player the media card shows and the transport controls act on: the one of the card, and with no media card up,
    /// whichever plays (the first before the others). nil: the first.
    var controlledOther: String? {
        guard !others.isEmpty else { return nil }
        switch cardKind {
        case .otherMedia(let app)? where other(app) != nil: return app
        case .media?: return nil
        default: return media?.playing == true ? nil : others.first { $0.media.playing }?.media.bundleID
        }
    }

    var shownMedia: Media? {
        get { controlledOther.flatMap { other($0)?.media } ?? media }
        set {
            if let app = controlledOther, let i = others.firstIndex(where: { $0.media.bundleID == app }), let newValue { others[i].media = newValue }
            else { media = newValue }
        }
    }
    var shownArtwork: NSImage? { controlledOther.map { other($0)?.artwork } ?? artwork }
    var shownArtColor: NSColor { controlledOther.flatMap { other($0)?.color } ?? artColor }

    /// The activity of the player of `app`.
    func mediaKind(of app: String?) -> ActKind { app.flatMap { other($0) != nil ? .otherMedia($0) : nil } ?? .media }

    /// A paused player is only KEPT while it is already showing, so that it can be resumed from the island.
    private func keeps(_ m: Media, lastPlayingAt: Date) -> Bool {
        m.playing || shape == .expanded || Date().timeIntervalSince(lastPlayingAt) < 4
    }

    /// Right after a play / pause tap or a seek, a report may still show the old state of that player.
    private func holds(_ new: Media, over old: Media) -> Bool {
        guard new.trackID == old.trackID, holdApp == nil || holdApp == new.bundleID else { return false }
        return (Date() < playHoldUntil && new.playing != old.playing) || Date() < seekHoldUntil
    }

    /// Every player there is, as the helper reports it.
    func applyPlayers(_ list: [Media]) {
        guard !demoMedia, demoActsN == nil else { return }
        latestPlayers = list
        mediaBaseline = true
        let now = Date()
        let byApp = Dictionary(list.map { ($0.bundleID, $0) }, uniquingKeysWith: { a, b in a.playing ? a : b })
        let known = (media.map { [$0] } ?? []) + others.map(\.media)

        // who has really gone: absent for a moment, or paused when last seen (nothing was changing there)
        var gone = Set<String>()
        for m in known {
            if byApp[m.bundleID] != nil { missingPlayers[m.bundleID] = nil; continue }
            let since = missingPlayers[m.bundleID] ?? now
            if !m.playing || now.timeIntervalSince(since) >= Self.absenceGrace { gone.insert(m.bundleID); missingPlayers[m.bundleID] = nil }
            else if missingPlayers[m.bundleID] == nil {
                missingPlayers[m.bundleID] = since
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.absenceGrace + 0.05) { [weak self] in
                    guard let self else { return }
                    self.applyPlayers(self.latestPlayers)
                }
            }
        }

        // the ones already shown
        for i in others.indices.reversed() {
            let app = others[i].media.bundleID
            if gone.contains(app) { others.remove(at: i); continue }
            guard let n = byApp[app] else { continue }
            if n.playing { others[i].lastPlayingAt = now }
            if holds(n, over: others[i].media) { continue }
            if keeps(n, lastPlayingAt: others[i].lastPlayingAt) { others[i].media = n } else { others.remove(at: i) }
        }
        if let m = media {
            if gone.contains(m.bundleID) { media = nil }
            else if let n = byApp[m.bundleID] {
                if n.playing { lastPlayingAt = now }
                if !holds(n, over: m) { media = keeps(n, lastPlayingAt: lastPlayingAt) ? n : nil }
            }
        }

        // newcomers: only playing starts an activity
        for n in list where n.playing && n.bundleID != media?.bundleID && other(n.bundleID) == nil {
            if media == nil { media = n; lastPlayingAt = now; artwork = nil; artColor = accent; artworkFor = "" }
            else if others.count < Self.maxOthers { others.append(OtherPlayer(media: n)) }
        }
        if media == nil { promoteOther() }

        if let m = media { loadArtwork(for: m) }
        for o in others { loadOtherArtwork(o.media.bundleID) }
        refreshUI(); applyShape()
    }

    /// The first player went: the next one takes its place, keeping its picture.
    func promoteOther() {
        guard media == nil, !others.isEmpty else { return }
        let next = others.removeFirst()
        let was = ActKind.otherMedia(next.media.bundleID)
        media = next.media
        artwork = next.artwork; artColor = next.color; lastPlayingAt = next.lastPlayingAt
        artworkFor = next.artworkFor; artworkWanted = next.artworkFor
        if selected == was { selected = .media }
        if let chosen, chosen.kind == was { self.chosen = (.media, chosen.at) }
    }

    /// A player that paused while the island was closed is let go after a moment.
    func dropPausedPlayers(now: Date) {
        guard !demoMedia, demoActsN == nil, shape != .expanded else { return }
        let count = others.count
        others.removeAll { !$0.media.playing && now.timeIntervalSince($0.lastPlayingAt) > 4 }
        if others.count != count { needsRefresh = true }
        if let m = media, !m.playing, now.timeIntervalSince(lastPlayingAt) > 4 { media = nil; needsRefresh = true; promoteOther() }
    }

    /// The helper gave up: only what osascript says holds from here on.
    func playersLost() {
        others = []; latestPlayers = []; missingPlayers = [:]
        tMusic = 0
        refreshUI(); applyShape()
    }

    func loadOtherArtwork(_ app: String) {
        guard let i = others.firstIndex(where: { $0.media.bundleID == app }) else { return }
        let m = others[i].media, id = artworkKey(m)
        guard id != others[i].artworkFor else { return }
        others[i].artworkFor = id
        if let hit = artCache[id] { others[i].artwork = hit.0; others[i].color = hit.1; return }
        others[i].artwork = nil; others[i].color = accent
        artworkSource(m) { [weak self] image in
            let color = image.map(playbackColor)
            DispatchQueue.main.async {
                guard let self else { return }
                if let image, let color { self.remember(image, color, for: id) }
                let j = self.others.firstIndex { $0.media.bundleID == app && $0.artworkFor == id }
                if let j {
                    if let image, let color { self.others[j].artwork = image; self.others[j].color = color; self.setNeedsRefresh() }
                    else {                              // not there yet: ask again in a while
                        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                            guard let self, let k = self.others.firstIndex(where: { $0.media.bundleID == app && $0.artworkFor == id }),
                                  self.others[k].artwork == nil else { return }
                            self.others[k].artworkFor = ""
                        }
                    }
                } else if let image, let color, self.artworkWanted == id {          // it became the first player meanwhile
                    self.artwork = image; self.artColor = color; self.setNeedsRefresh()
                }
            }
        }
    }

    func remember(_ image: NSImage, _ color: NSColor, for id: String) {
        artCache[id] = (image, color)
        if artCache.count > 12, let old = artCache.keys.first(where: { $0 != id }) { artCache.removeValue(forKey: old) }
    }

    // MARK: transport

    /// MediaRemote command ids: 0 play, 1 pause, 4 next, 5 previous.
    func sendPlayerCommand(_ command: Int, completion: (() -> Void)? = nil) {
        if helper.alive, let app = shownMedia?.bundleID, !app.isEmpty {
            helper.command(app, command)
            if let completion { DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: completion) }
        } else { sendMediaCommand(command, completion: completion) }
    }

    func startHelper() {
        guard ProcessInfo.processInfo.environment["NI_NOMEDIA"] == nil, !demoMedia, demoActsN == nil else { return }
        helper.onPlayers = { [weak self] in self?.applyPlayers($0) }
        helper.onLost = { [weak self] in self?.playersLost() }
        sendSeek = { [weak self] position in
            guard let self else { return }
            if self.helper.alive, let app = self.shownMedia?.bundleID { self.helper.seek(app, to: position) } else { sendMediaSeek(position) }
        }
        artworkSource = { [weak self] m, completion in
            guard let self, self.helper.alive else { loadCover(for: m, completion: completion); return }
            self.helper.cover(of: m.bundleID, title: m.title) { data in
                DispatchQueue.global(qos: .utility).async {
                    if let image = data.flatMap(coverImage) { completion(image) }
                    else if !m.storeID.isEmpty { fetchArtwork(storeID: m.storeID, completion: completion) }
                    else { completion(nil) }
                }
            }
        }
        helper.start()
    }
}
