#if !os(tvOS)
import SwiftUI
import AVFoundation
import TVCore

/// Smart source in the player (Docs/smart-source.md): feeds what playback measures into `SmartSourceStore`, keeps a
/// standby copy of the title on another source, and moves to it when this one fails, stalls or can't keep up, from the
/// same moment (`SegmentAlignment`, `ResumeMapping`). The viewer can undo a move for 8 seconds, lock a quality for the
/// title, and turn it all off in Settings › Playback › Smart Source.
@MainActor @Observable final class SmartPlaybackCenter {
    static let shared = SmartPlaybackCenter()

    struct Notice: Equatable, Identifiable {
        let id = UUID()
        let text: String
        let canUndo: Bool
    }

    private(set) var engine: SmartPlayback?
    var notice: Notice?
    /// A move under way: the copy it goes to carries on the same episode's state, and shows `text` with Undo once it
    /// plays. Only that copy takes it over (`siteKey`, `videoID`), so an abandoned move never leaks into another play.
    struct Handoff { let root: String; let siteKey: String; let videoID: String; let text: String; let at: Date }
    @ObservationIgnored private(set) var handoff: Handoff?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// The episode's state by its root (the copy it was first played from): switch count, sources left, the way back.
    @ObservationIgnored var episodes: [String: SmartPlayback.EpisodeState] = [:]
    /// The other sources' copies of a title, by title, for a while: every episode of a show doesn't search again.
    @ObservationIgnored var candidates: [String: (at: Date, list: [SourceTitleMatch.Candidate])] = [:]
    static let candidateLifetime: TimeInterval = 30 * 60

    /// `resuming`: the player view came back to a playback that went on (Picture in Picture); anything else is a new
    /// play, even of the same channel (reopened, Try Again).
    func attach(store: Store, session: PlaybackSession, channel: Channel, resuming: Bool = false) {
        #if canImport(Network)
        SmartNetworkWatch.shared.start()
        #endif
        if resuming, let engine, engine.channel == channel { engine.resume(session: session); return }
        engine?.detach()
        engine = nil
        guard SmartSourceSettings.enabled(), let context = channel.historyContext, store.catalog(for: channel) != nil else {
            handoff = nil; clearNotice(); return
        }
        let root: String
        var landed: String?
        if let handoff, Date().timeIntervalSince(handoff.at) < 120,
           handoff.siteKey == context.sourceKey, handoff.videoID == context.videoID {
            root = handoff.root
            landed = handoff.text
        } else {
            root = context.id + "#" + context.episodeID
            // Played anew by the viewer: the episode's switches start over.
            episodes[root] = nil
        }
        handoff = nil
        if episodes.count > 100 { episodes = episodes.filter { $0.key == root } }
        let next = SmartPlayback(store: store, session: session, channel: channel, root: root)
        engine = next
        next.start()
        // The move landed: what happened, now with Undo. Anything else showing belonged to the last play.
        if let landed { show(landed, undo: true) } else { clearNotice() }
    }

    func clearNotice() { noticeTask?.cancel(); notice = nil }

    /// The player stopped its item: nothing runs for it until it plays again.
    func suspend() { engine?.suspend() }

    func beginHandoff(root: String, to target: SourceTitleMatch.Candidate, text: String) {
        handoff = Handoff(root: root, siteKey: target.site.key, videoID: target.video.id, text: text, at: Date())
    }
    /// The move failed: nothing waits for it, and its notice goes.
    func cancelHandoff() { handoff = nil; clearNotice() }

    func show(_ text: String, undo: Bool) {
        notice = Notice(text: text, canUndo: undo)
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }

    /// Smart quality choices in the player's Quality menu, for a source's video.
    static func offered(_ channel: Channel) -> Bool { SmartSourceSettings.enabled() && channel.historyContext != nil }

    /// The key a quality lock is kept under: the title, whichever source plays it.
    static func titleKey(_ channel: Channel) -> String? {
        guard let name = channel.historyContext?.videoName else { return nil }
        let key = SmartTitleMatch.normalize(name)
        return "title:" + (key.isEmpty ? name : key) + "#" + String(SmartTitleMatch.season(in: name) ?? 1)
    }
}

@MainActor final class SmartPlayback {
    struct EpisodeState {
        var policy = SmartSwitchPolicy()
        /// Sources already left this episode (`SourceTitleMatch.Candidate.id`): not gone back to automatically.
        var left: Set<String> = []
        /// The copy left by the last move, for Undo.
        var previous: SourceTitleMatch.Candidate?
        var upgraded = false
    }

    struct Standby {
        let candidate: SourceTitleMatch.Candidate
        let pick: SmartPick
        let probe: SmartProbe.Result?
        let at: Date
    }

    let store: Store
    weak var session: PlaybackSession?
    let channel: Channel
    let root: String
    let sourceKey: String?
    private var standby: Standby?
    private var currentProbe: SmartProbe.Result?
    /// One search-and-rank at a time; callers wait for the one running.
    private var ranking: Task<Void, Never>?
    private var rankingID = UUID()
    private var upgradeCheck: Task<Void, Never>?
    private var started = false
    private var stalled = false
    private var suspended = false
    private var lastSpeed: Double?
    private var lastPosition: Double?
    /// Waits right after a seek are the seek's, not the source's.
    private var seekGraceUntil = Date.distantPast
    /// Seconds played and speed samples not yet written (once every 30 s).
    private var pendingSeconds = 0.0
    private var pendingRatios: [Double] = []

    init(store: Store, session: PlaybackSession, channel: Channel, root: String) {
        self.store = store; self.session = session; self.channel = channel; self.root = root
        sourceKey = store.catalog(for: channel).map { SmartSourceStore.key($0.client.site, origin: $0.client.origin) }
    }

    var center: SmartPlaybackCenter { .shared }
    var state: EpisodeState {
        get { center.episodes[root] ?? EpisodeState() }
        set { center.episodes[root] = newValue }
    }
    var lock: QualityChoice { SmartPlaybackCenter.titleKey(channel).map { SmartQualityLock.choice(for: $0) } ?? .automatic }
    /// Whether the session still plays this engine's channel.
    /// The store's playing channel, not the session's: the session clears it while it loads (`open`) and renews its
    /// link, which is exactly when a failure needs the engine.
    private var isCurrent: Bool { !suspended && center.engine === self && store.playing == channel }
    /// Quality tiers already filed for this play: each is reported once.
    private var reportedTiers: Set<SmartQuality.Tier> = []
    /// The sharpest picture the player has shown on this copy.
    private var shownTier: SmartQuality.Tier = .unknown

    func start() {
        var episode = state
        episode.policy.started(at: Date())
        state = episode
        applyLock(lock)
        // The playing copy's playlist: its real picture, its ads, and its segments for an exact resume elsewhere.
        // Its playlist only: no segment is downloaded, so a one-time address isn't used up.
        let url = channel.url, headers = channel.headers, key = sourceKey
        // A plain file or the local proxy's address has no playlist to read, and reading it would race the player.
        let file = ["mp4", "mkv", "mov", "avi", "flv", "ts", "webm", "m4v", "rmvb", "wmv"].contains(url.pathExtension.lowercased())
        guard !file, !["127.0.0.1", "localhost", "::1"].contains(url.host() ?? "") else { return }
        Task { [weak self] in
            guard let result = await SmartProbe.shared.probe(url, headers: headers, measureSpeed: false) else { return }
            guard let self, self.isCurrent else { return }
            self.currentProbe = result
            if let key {
                if let best = result.best { self.report(best, key: key) }
                if result.media != nil { SmartSourceStore.shared.playlist(key: key, adBreaks: result.adBreaks) }
            }
            self.applyLock(self.lock)
        }
    }

    func resume(session: PlaybackSession) {
        self.session = session
        suspended = false
        applyLock(lock)
    }

    func suspend() {
        flush()
        suspended = true
        ranking?.cancel(); ranking = nil; rankingID = UUID()
        upgradeCheck?.cancel(); upgradeCheck = nil
    }

    func detach() { suspend(); SmartStitch.shared.clear() }

    private func report(_ quality: SmartQuality, key: String) {
        guard reportedTiers.insert(quality.tier).inserted else { return }
        SmartSourceStore.shared.measured(key: key, quality: quality)
    }

    private func flush() {
        guard let sourceKey, pendingSeconds > 0 || !pendingRatios.isEmpty else { return }
        let ratio = pendingRatios.isEmpty ? nil : pendingRatios.reduce(0, +) / Double(pendingRatios.count)
        SmartSourceStore.shared.played(key: sourceKey, seconds: pendingSeconds, speedRatio: ratio)
        pendingSeconds = 0; pendingRatios = []
    }

    // MARK: What playback reports

    func pictureShown(after seconds: Double) {
        guard isCurrent, !started else { return }
        started = true
        if let sourceKey { SmartSourceStore.shared.started(key: sourceKey, seconds: seconds, failed: false) }
        // 先播后升, or a locked quality: once the picture has played a while with a healthy buffer, look for a better copy.
        guard SmartSourceSettings.upgrades() || lock != .automatic else { return }
        upgradeCheck = Task { [weak self] in
            for _ in 0..<60 {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled, self.isCurrent else { return }
                // Not on cellular unless a quality was locked: the search and probes cost data.
                if self.lock == .automatic, SmartSourceStore.shared.network == .cellular { return }
                if (self.session?.position ?? 0) > 20, !self.stalled {
                    await self.rank()
                    self.considerUpgrade()
                    return
                }
            }
        }
    }

    /// Once a second from the player: whether it waits for data (seeks and restores already left out), where it is,
    /// how many seconds are buffered ahead, and bytes per second arriving and needed.
    func tick(waiting: Bool, playing: Bool, position: Double, ahead: Double?, received: Double?, required: Double?, presentation: CGSize?) {
        guard isCurrent, let sourceKey else { return }
        let now = Date()
        // A jump of more than a few seconds is a seek: its wait isn't a stall.
        if let last = lastPosition, position.isFinite, abs(position - last) > 4 { seekGraceUntil = now.addingTimeInterval(6) }
        if position.isFinite { lastPosition = position }
        // Download speed only says something while the buffer is filling: a full one stops downloading.
        let filling = (ahead ?? 0) < 20
        let measuring = filling && (received ?? 0) > 0 && (required ?? 0) > 0
        if measuring, let received { lastSpeed = received * 8 }
        if playing {
            pendingSeconds += 1
            if measuring, let received, let required { pendingRatios.append(received / required) }
            if pendingSeconds >= 30 { flush() }
        }
        if let size = presentation, size.height > 0, playing {
            let tier = SmartQuality.Tier(width: Int(size.width), height: Int(size.height))
            if tier > shownTier { shownTier = tier }
            if tier != .unknown, tier > (currentProbe?.best?.tier ?? .unknown) {
                report(SmartQuality(tier: tier, bitrate: required.map { $0 * 8 }), key: sourceKey)
            }
        }
        var episode = state
        var decision: SmartSwitchPolicy.Decision = .stay
        let counts = waiting && started && now > seekGraceUntil
        if counts && !stalled {
            stalled = true
            SmartSourceStore.shared.stalled(key: sourceKey, now: now)
            decision = episode.policy.stallBegan(at: now)
        } else if !counts && stalled {
            stalled = false
            episode.policy.stallEnded(at: now)
        }
        if decision == .stay, started {
            decision = episode.policy.tick(at: now, throughput: measuring ? received.map { $0 * 8 } : nil,
                                           bitrate: measuring ? required.map { $0 * 8 } : nil)
        }
        // Switching off: stalls are still filed, but nothing is spent on a move that won't happen.
        if !SmartSourceSettings.autoSwitch() {
            if case .switchNow = decision { episode.policy.notSwitched(at: now) }
            decision = .stay
        }
        state = episode
        switch decision {
        case .stay: break
        case .prepareStandby: Task { [weak self] in await self?.rank() }
        case .switchNow(let reason): move(for: reason)
        case .askUser: center.show(L10n.text("This source keeps stalling. Try Change Source."), undo: false)
        }
    }

    /// The source's own lines are used up after a failure: another source's copy, if smart switching is on. Returns the
    /// label the waiting screen shows, or nil to let the failure show. Every way this ends without a move says so to the
    /// session, so its waiting screen never spins on.
    func fallback() -> String? {
        guard isCurrent, SmartSourceSettings.autoSwitch(), let sourceKey, let session else { return nil }
        if !started { SmartSourceStore.shared.started(key: sourceKey, seconds: nil, failed: true) }
        var episode = state
        let decision = episode.policy.failed()
        state = episode
        guard case .switchNow = decision else { return nil }
        Task { [weak self, weak session] in
            guard let self else { session?.lineSwitchFailed(L10n.text("No other source has this title.")); return }
            if self.standby == nil { await self.rank() }
            if let standby = self.standby, self.switchTo(standby, reason: L10n.text("didn't play")) { return }
            self.notSwitched()
            session?.lineSwitchFailed(L10n.text("No other source has this title."))
        }
        return L10n.text("another source")
    }

    // MARK: Standby

    /// Searches (once per title for a while) and ranks the other copies; one run at a time.
    private func rank() async {
        if let ranking { await ranking.value; return }
        let id = UUID()
        rankingID = id
        let task = Task { [weak self] in
            guard let self else { return }
            await self.gatherAndRank()
        }
        ranking = task
        await task.value
        if rankingID == id { ranking = nil }
    }

    private func gatherAndRank() async {
        guard let context = channel.historyContext, let config = store.subscription, let catalog = store.catalog(for: channel),
              let title = SmartPlaybackCenter.titleKey(channel) else { return }
        // By the work, not only its name: a remake or a same-named title is another entry.
        let titleKey = title + "#" + (catalog.video.doubanID?.smartNonEmpty ?? context.year ?? "")
        var list: [SourceTitleMatch.Candidate]
        if let cached = center.candidates[titleKey], Date().timeIntervalSince(cached.at) < SmartPlaybackCenter.candidateLifetime {
            list = cached.list
        } else {
            let sources = PlayerSources()
            sources.start(store, name: context.videoName, year: context.year, playing: "")
            let deadline = Date().addingTimeInterval(25)
            while !sources.finished, Date() < deadline, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                // Enough decisive matches: no need to wait for the slowest sources.
                if sources.matches.filter(\.decisive).count >= 6 { break }
            }
            sources.stop()
            list = sources.matches
            // A search cut short isn't kept: the next one asks every source again.
            guard !Task.isCancelled else { return }
            center.candidates[titleKey] = (Date(), list)
            if center.candidates.count > 50 { center.candidates = center.candidates.filter { $0.key == titleKey } }
        }
        let skip = state.left
        let playingEpisodes = catalog.video.episodes
        let currentEpisode = context.episode(in: playingEpisodes)
        let origin = config.origin
        let myCount = playingEpisodes.filter { $0.flag == context.episodeFlag }.count
        func level(_ c: SourceTitleMatch.Candidate) -> SmartMatchLevel {
            if let mine = catalog.video.doubanID?.smartNonEmpty, let theirs = c.video.doubanID?.smartNonEmpty { return mine == theirs ? .identity : .none }
            guard c.laterSeason == nil || c.laterSeason == SmartTitleMatch.season(in: catalog.video.name) else { return .none }
            // "X" is season 1: playing "X 第二季" never takes it, whatever the search wanted.
            guard (SmartTitleMatch.season(in: c.video.name) ?? 1) == (SmartTitleMatch.season(in: catalog.video.name) ?? 1) else { return .none }
            switch c.year {
            case .same: return .nameYear
            case .unknown:
                // No year on one side: one line's episode count has to agree instead.
                guard let flag = c.video.episodes.first?.flag else { return .nameOnly }
                let theirs = c.video.episodes.filter { $0.flag == flag }.count
                return abs(theirs - myCount) <= 1 ? .nameYear : .nameOnly
            case .other: return .none
            }
        }
        let scorer = SmartSourceStore.shared
        let scored = list.filter { !skip.contains($0.id) && $0.site.key != context.sourceKey }.map { c -> (SourceTitleMatch.Candidate, SmartCandidate) in
            let key = SmartSourceStore.key(c.site, origin: origin)
            let hint = SmartQuality(tier: .init(hintRank: VideoQualityHint.rank(c.video.name + " " + c.video.remarks)))
            let record = scorer.record(key)
            return (c, SmartCandidate(id: c.id, match: level(c), score: scorer.score(key, hint: hint), hint: record.bestQuality ?? hint,
                                      unavailable: scorer.isDead(key) || record.needsLogin))
        }.filter { $0.1.match.automatic && !$0.1.unavailable }
        let top = Array(scored.sorted { $0.1.score > $1.1.score }.prefix(4))
        var probes: [String: SmartProbe.Result] = [:]
        var headers: [String: [String: String]] = [:]
        var answered = Set<String>()
        // On cellular the playlists are read, but no segment is downloaded to time a source.
        let measure = SmartSourceStore.shared.network != .cellular
        await withTaskGroup(of: (String, SmartProbe.Result?, [String: String]).self) { group in
            for (c, _) in top {
                let client = CatalogClient(site: c.site, origin: origin, jarURL: config.spiderURL).applying(config)
                group.addTask {
                    do {
                        var video = c.video
                        if video.episodes.isEmpty { video = try await client.detail(c.video.id) }
                        guard let episode = SourceSwitch.episode(for: currentEpisode, among: playingEpisodes, in: video.episodes) else { return (c.id, nil, [:]) }
                        let played = try await client.playback(episode)
                        return (c.id, await SmartProbe.shared.probe(played.url, headers: played.headers, measureSpeed: measure), played.headers)
                    } catch { return (c.id, nil, [:]) }
                }
            }
            for await (id, result, sent) in group {
                if let result { probes[id] = result; headers[id] = sent; answered.insert(id) }
            }
        }
        guard !Task.isCancelled else { return }
        var smart: [SmartCandidate] = []
        for (c, base) in scored {
            var item = base
            if let probe = probes[c.id] {
                item.variants = probe.variants
                item.measuredSpeed = probe.speed
                let key = SmartSourceStore.key(c.site, origin: origin)
                SmartSourceStore.shared.probed(key: key)
                if let best = probe.best, measure { SmartSourceStore.shared.measured(key: key, quality: best) }
            } else if top.contains(where: { $0.0.id == c.id }) {
                // Asked and nothing came: not a standby now.
                item.unavailable = true
            }
            smart.append(item)
        }
        let result = SmartPicker.rank(smart, mode: SmartSourceSettings.mode(), choice: lock, bandwidth: lastSpeed)
        // Only a probed copy stands by: one that answered nothing yet may not play either.
        guard !Task.isCancelled, isCurrent else { return }
        guard let pick = result.ranked.first(where: { answered.contains($0.candidate.id) }),
              let candidate = scored.first(where: { $0.0.id == pick.candidate.id })?.0 else {
            standby = nil; SmartStitch.shared.clear(); return
        }
        let probe = probes[candidate.id]
        standby = Standby(candidate: candidate, pick: pick, probe: probe, at: Date())
        // Phase 4: the same encode lets the local proxy fill a failed segment from the standby (`SmartStitch`). Only a
        // single-rendition stream is paired: a master's other variants are other segments.
        SmartStitch.shared.clear()
        if let mine = currentProbe, mine.variants.count <= 1, let theirs = probe, theirs.variants.count <= 1,
           let from = mine.raw, let to = theirs.raw {
            let sent = headers[candidate.id] ?? [:]
            let base = mine.mediaBase, toBase = theirs.mediaBase
            let paired = await Task.detached(priority: .utility) {
                SmartStitch.shared.register(from: from, base: base, to: to, toBase: toBase, headers: sent)
            }.value
            // A move or a stop while pairing: what was paired belongs to nothing now.
            guard !Task.isCancelled, isCurrent else { SmartStitch.shared.clear(); return }
            if paired > 0 { Diagnostics.shared.record(.info, "smart", "stitch paired=\(paired) with \(candidate.site.key)") }
        }
    }

    /// 先播后升 and the quality lock: a standby sharper than what plays (or holding the locked tier this copy lacks), that
    /// the connection carries, is moved to once.
    private func considerUpgrade() {
        guard let standby, isCurrent, SmartSourceSettings.autoSwitch(), !state.upgraded else { return }
        let mine = currentProbe?.variants ?? []
        // A master's first variant, else the picture the player shows (most sources have one rendition).
        let playingTier = max(mine.first?.tier ?? currentProbe?.best?.tier ?? .unknown, shownTier)
        let theirs = (standby.pick.variant ?? standby.pick.candidate.best)?.tier ?? .unknown
        let wantsLock = lock.tier.map { tier in !mine.contains { $0.tier == tier } && theirs == tier } ?? false
        let sharper = SmartSourceSettings.upgrades() && theirs > playingTier && playingTier != .unknown && SmartPicker.fits(standby.pick, bandwidth: lastSpeed)
        guard wantsLock || sharper else { return }
        var episode = state
        episode.upgraded = true
        state = episode
        _ = switchTo(standby, reason: nil)
    }

    // MARK: Moving

    private func notSwitched() {
        var episode = state
        episode.policy.notSwitched(at: Date())
        state = episode
    }

    private func move(for reason: SmartSwitchPolicy.Reason) {
        guard SmartSourceSettings.autoSwitch(), session?.showsPicture == true || reason == .failed else { notSwitched(); return }
        Task { [weak self] in
            guard let self else { return }
            if self.standby == nil { await self.rank() }
            guard let standby = self.standby, self.isCurrent else { self.notSwitched(); return }
            let why = switch reason {
            case .failed: L10n.text("didn't play")
            case .stalls, .longStall: L10n.text("kept stalling")
            case .slowDownload: L10n.text("was too slow")
            }
            if !self.switchTo(standby, reason: why) { self.notSwitched() }
        }
    }

    /// Plays the standby from the moment playing now. False when nothing started.
    @discardableResult
    private func switchTo(_ standby: Standby, reason: String?) -> Bool {
        guard let catalog = store.catalog(for: channel), let playing = store.playing, playing == channel, store.switchingSource == nil else { return false }
        let position = session?.position ?? 0
        let duration = session?.duration ?? 0
        // The player's timeline is the playlist as served when its length matches that, else the one with ads cut.
        let mine: SmartHLS.Media? = {
            guard let probe = currentProbe else { return nil }
            // Ad-cut first: with no ads the two are the same, and the standby's ad-cut one is what it will play.
            if let content = probe.media, duration > 0, abs(content.total - duration) < 2 { return content }
            if let raw = probe.raw, duration > 0, abs(raw.total - duration) < 2 { return raw }
            return nil
        }()
        let usesRaw = mine != nil && mine != currentProbe?.media && mine == currentProbe?.raw
        let theirs = usesRaw ? standby.probe?.raw : standby.probe?.media
        let alignment: SegmentAlignment.Match = {
            guard let mine, let theirs else { return .none }
            return SegmentAlignment.map(position, from: mine, to: theirs)
        }()
        var estimated = false
        var mapped: Double?
        switch ResumeMapping.position(position, from: duration > 0 ? duration : mine?.total, to: theirs?.total, alignment: alignment) {
        case .seek(let seconds, let guess): mapped = seconds; estimated = guess
        case .ask:
            // Too different to map: near the same share of the episode, and the viewer is told so.
            if let total = theirs?.total, duration > 0 { mapped = max(0, position / duration * total - 8) } else { mapped = max(0, position - 8) }
            estimated = true
        }
        if position < 1 { mapped = nil }
        var episode = state
        let leaving = SourceTitleMatch.Candidate(site: catalog.client.site, video: catalog.video)
        episode.left.insert(leaving.id)
        episode.previous = leaving
        state = episode
        let quality = (standby.pick.variant ?? standby.pick.candidate.best)?.label ?? ""
        let name = standby.candidate.site.name
        var text = (reason.map { L10n.text("This source %@. Switched to %@ %@.", $0, name, quality) }
            ?? L10n.text("Switched to %@ %@.", name, quality)).replacingOccurrences(of: "  ", with: " ")
        if estimated { text += " " + L10n.text("The other copy differs a little: started near the same moment.") }
        Diagnostics.shared.record(.info, "smart", "switch \(catalog.client.site.key) -> \(standby.candidate.site.key) at=\(Int(position)) mapped=\(mapped.map { Int($0) } ?? -1) exact=\(alignment != .none)")
        flush()
        center.beginHandoff(root: root, to: standby.candidate, text: text)
        self.standby = nil
        SmartStitch.shared.clear()
        store.switchSource(to: standby.candidate, from: channel, position: mapped, failed: { [weak session = self.session] message in
            SmartPlaybackCenter.shared.cancelHandoff()
            session?.lineSwitchFailed(message)
        })
        // Undo comes with the notice again once the other copy plays (`attach`).
        center.show(L10n.text("Switching to %@…", name), undo: false)
        return true
    }

    /// Undo in the notice: back to the copy left, from where this one is now.
    func undo() {
        guard let previous = state.previous, let session, let playing = store.playing, playing == channel, store.switchingSource == nil else { return }
        var episode = state
        episode.policy.undone()
        episode.previous = nil
        episode.left.remove(previous.id)
        // The viewer chose this copy: no upgrade away from it again this episode.
        episode.upgraded = true
        state = episode
        center.clearNotice()
        center.beginHandoff(root: root, to: previous, text: L10n.text("Back to %@.", previous.site.name))
        store.switchSource(to: previous, from: channel, position: session.position > 1 ? session.position : nil, failed: { _ in
            SmartPlaybackCenter.shared.cancelHandoff()
        })
    }

    /// Whether Undo can act now: a move landed here and nothing else is switching.
    var canUndo: Bool { state.previous != nil && store.switchingSource == nil && isCurrent }

    // MARK: Quality lock

    func lockQuality(_ choice: QualityChoice) {
        applyLock(choice)
        guard let tier = choice.tier else { return }
        let here = currentProbe?.variants.contains { $0.tier == tier } ?? false
        guard !here else { return }
        center.show(L10n.text("Looking for %@ on other sources…", tier.label), undo: false)
        var episode = state
        episode.upgraded = false
        state = episode
        standby = nil
        Task { [weak self] in
            await self?.rank()
            self?.considerUpgrade()
        }
    }

    private func applyLock(_ choice: QualityChoice) {
        guard let session, isCurrent else { return }
        switch choice {
        case .automatic, .uhd4k: session.capPicture(height: nil)
        case .fhd1080: session.capPicture(height: 1080)
        case .hd720: session.capPicture(height: 720)
        }
    }
}

extension String {
    fileprivate var smartNonEmpty: String? { trimmingCharacters(in: .whitespaces).isEmpty ? nil : self }
}

/// The move just made, with Undo (8 seconds), over the picture.
struct SmartSwitchNoticeView: View {
    let session: PlaybackSession
    private var center: SmartPlaybackCenter { .shared }

    var body: some View {
        if let notice = center.notice {
            HStack(spacing: 12) {
                Image(systemName: "sparkles")
                Text(notice.text).lineLimit(2)
                if notice.canUndo, center.engine?.canUndo == true {
                    Button(L10n.text("Undo")) { center.engine?.undo() }
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("player.smartNotice.undo")
                }
            }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.plain)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .playerSurface(.regular.interactive(), in: Capsule(), backed: true)
            .foregroundStyle(.white)
            .padding(.leading, 20).padding(.top, 60)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .transition(.opacity)
            .accessibilityIdentifier("player.smartNotice")
        }
    }
}

/// The player's Quality menu: one tier for the title across every source (Automatic lets smart source choose).
struct SmartQualityItems: View {
    let channel: Channel
    @State private var choice: QualityChoice = .automatic

    var body: some View {
        if SmartPlaybackCenter.offered(channel) {
            Picker(L10n.text("Quality on Every Source"), selection: Binding(get: { choice }, set: { value in
                choice = value
                // Kept for the title even when nothing is playing smartly right now.
                if let key = SmartPlaybackCenter.titleKey(channel) { SmartQualityLock.set(value, for: key) }
                SmartPlaybackCenter.shared.engine?.lockQuality(value)
            })) {
                Text(L10n.text("Automatic")).tag(QualityChoice.automatic)
                Text("4K").tag(QualityChoice.uhd4k)
                Text("1080P").tag(QualityChoice.fhd1080)
                Text("720P").tag(QualityChoice.hd720)
            }
            .pickerStyle(.inline)
            .accessibilityIdentifier("player.smartQuality")
            .onAppear { choice = SmartPlaybackCenter.titleKey(channel).map { SmartQualityLock.choice(for: $0) } ?? .automatic }
        }
    }
}
#endif
