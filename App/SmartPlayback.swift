#if !os(tvOS)
import SwiftUI
import AVFoundation
import TVCore

/// Smart source in the player (Docs/smart-source.md): feeds what playback measures into `SmartSourceStore`, keeps a
/// standby copy of the title on another source, and moves to it when this one fails, stalls or can't keep up, from the
/// same moment (`SegmentAlignment`, `ResumeMapping`). The viewer can undo a move for 8 seconds, lock a quality for the
/// title, and turn it all off in Settings › Playback › Smart Source. Every step is written to the diagnostics log
/// under "smart", and everything it declines to do names why (`SmartNoOp`).
@MainActor @Observable final class SmartPlaybackCenter {
    static let shared = SmartPlaybackCenter()

    struct Notice: Equatable, Identifiable {
        let id = UUID()
        let text: String
        let canUndo: Bool
    }

    /// Copies matched by name only, offered when nothing matched surely at a moment the viewer needed one.
    struct Choices: Equatable, Sendable {
        let prompt: String
        let candidates: [SourceTitleMatch.Candidate]
    }

    private(set) var engine: SmartPlayback?
    var notice: Notice?
    var choices: Choices?
    /// A move under way: the copy it goes to carries on the same episode's state, and shows `text` with Undo once it
    /// plays. Only that copy takes it over (`siteKey`, `videoID`), so an abandoned move never leaks into another play.
    struct Handoff { let root: String; let siteKey: String; let videoID: String; let text: String; let at: Date }
    @ObservationIgnored private(set) var handoff: Handoff?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// The episode's state by its root (the copy it was first played from): switch count, sources left, the way back.
    @ObservationIgnored var episodes: [String: SmartPlayback.EpisodeState] = [:]
    /// The other sources' copies of a title, by title, for a while: every episode of a show doesn't search again.
    /// `wide`: found by a search the viewer asked for (a quality lock), which asks more sources.
    struct CandidateList: Sendable { let at: Date; let list: [SourceTitleMatch.Candidate]; let wide: Bool }
    @ObservationIgnored var candidates: [String: CandidateList] = [:]
    static let candidateLifetime: TimeInterval = 30 * 60
    /// The next episode's source, chosen near the end of this one (`SmartPlayback.prepareNext`).
    struct NextPick: Sendable {
        let scope: String
        /// The episode it was chosen during: playing that one again (a reload, Try Again) doesn't take it.
        let fromEpisode: String
        let candidate: SourceTitleMatch.Candidate
        let reason: String
        let at: Date
    }
    @ObservationIgnored var nextPick: NextPick?
    /// Moves and hand-picked plays per title: no move back to a copy just left, nor to one the viewer turned away from.
    @ObservationIgnored var recentMoves = SmartRecentMoves()
    /// Copies whose details didn't come lately: not asked again on every ranking.
    @ObservationIgnored private var unreadableDetails: [String: Date] = [:]

    func detailUnreadable(_ id: String) -> Bool {
        guard let at = unreadableDetails[id] else { return false }
        return Date().timeIntervalSince(at) < 600
    }

    func markDetailUnreadable(_ id: String) {
        if unreadableDetails.count > 300 { unreadableDetails = [:] }
        unreadableDetails[id] = Date()
    }

    func log(_ text: String) { Diagnostics.shared.record(.info, "smart", text) }

    /// `resuming`: the player view came back to a playback that went on (Picture in Picture); anything else is a new
    /// play, even of the same channel (reopened, Try Again).
    func attach(store: Store, session: PlaybackSession, channel: Channel, resuming: Bool = false) {
        #if canImport(Network)
        SmartNetworkWatch.shared.start()
        #endif
        if resuming, let engine, engine.channel == channel { engine.resume(session: session); return }
        engine?.detach()
        engine = nil
        choices = nil
        guard SmartSourceSettings.enabled() else { handoff = nil; clearNotice(); return }
        guard let context = channel.historyContext, store.catalog(for: channel) != nil else {
            log("attach skipped: not a source's video")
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
            // Going straight back to the copy a move left turns that move down (`SmartRecentMoves`).
            if let title = Self.titleKey(channel) {
                recentMoves.playedByHand(title: title, source: context.sourceKey, at: Date())
            }
        }
        handoff = nil
        if episodes.count > 100 { episodes = episodes.filter { $0.key == root } }
        let next = SmartPlayback(store: store, session: session, channel: channel, root: root)
        engine = next
        log("attach source=\(context.sourceKey) episode=\(context.episodeName) handoff=\(landed != nil)")
        next.start(landed: landed != nil)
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

    /// A smart move is loading the other copy: a failure of the item still showing is that move's to finish, not the
    /// source's other lines' to start (`SmartFailureOwner`).
    var moveInFlight: Bool { engine?.moveInFlight ?? false }

    func show(_ text: String, undo: Bool) {
        notice = Notice(text: text, canUndo: undo)
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self else { return }
            self.notice = nil
        }
    }

    func offer(_ list: [SourceTitleMatch.Candidate], prompt: String) {
        let shown = Array(list.prefix(5))
        guard !shown.isEmpty else { return }
        log("offer uncertain=\(shown.count)")
        choices = Choices(prompt: prompt, candidates: shown)
    }

    /// Smart quality choices in the player's Quality menu, for a source's video.
    static func offered(_ channel: Channel) -> Bool { SmartSourceSettings.enabled() && channel.historyContext != nil }

    /// The key a quality lock is kept under: the title, whichever source plays it.
    static func titleKey(_ channel: Channel) -> String? {
        guard let name = channel.historyContext?.videoName else { return nil }
        return SmartQualityLock.scope(forTitle: name)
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
        var tier: SmartQuality.Tier { (pick.variant ?? pick.candidate.best)?.tier ?? .unknown }
    }

    /// What the test overlay shows (Settings › Smart Source › Test Mode).
    struct Snapshot {
        var source: String
        var tier: SmartQuality.Tier
        var basis: SmartTierGuess.Basis
        var standby: String?
        var standbyTier: SmartQuality.Tier
        var standbyAge: Int?
        var lock: QualityChoice
        var switches: Int
        var stableSeconds: Int
        var ranking: Bool
    }

    let store: Store
    weak var session: PlaybackSession?
    let channel: Channel
    let root: String
    let sourceKey: String?
    /// Every copy that answered its probe in the last ranking, best first: a move takes the first one it is allowed to
    /// (`SmartMoveGuard`), so a lower tier ranked first doesn't stop a stall's move to an equal one behind it.
    private var standbys: [Standby] = []
    private var standby: Standby? {
        get { standbys.first }
        set { standbys = newValue.map { [$0] } ?? [] }
    }
    private var currentProbe: SmartProbe.Result?
    /// One move decision at a time, a few seconds apart (a burst of stalls, or the test buttons pressed fast).
    private var moveGate = SmartMoveGate()
    /// When this copy began: a remux report made after it is this copy's picture (`SmartDecodedPicture`).
    private let attachedAt = Date()
    /// One search-and-rank at a time; callers wait for the one running.
    private var ranking: Task<Void, Never>?
    private var rankingID = UUID()
    /// The lock and breadth the last ranking ran with: a run under another lock, or narrower than asked, runs again.
    private var rankedLock: QualityChoice?
    private var rankedWide = false
    /// Copies matched by name only in the last ranking, for the chooser.
    private var uncertain: [SourceTitleMatch.Candidate] = []
    private var started = false
    private var stalled = false
    private var suspended = false
    private var lastSpeed: Double?
    private var lastPosition: Double?
    /// Seconds played without a stall since the picture showed: the background standby waits for 30 (Docs).
    private var stableSeconds = 0
    private var backgroundStarted = false
    private var stallsThisPlay = 0
    private var nextPrepared = false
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
    /// A move of this engine is loading its copy.
    var moveInFlight: Bool { center.handoff?.root == root && store.switchingSource != nil && center.engine === self }
    /// Quality tiers already filed for this play: each is reported once.
    private var reportedTiers: Set<SmartQuality.Tier> = []
    /// The sharpest picture the player has shown on this copy (`AVPlayerItem.presentationSize`, read each second).
    private var shownTier: SmartQuality.Tier = .unknown

    private func log(_ text: String) { center.log(text) }

    /// The names this copy goes by: its line, its quality, the episode and the title, for a tier when nothing is measured.
    private var nameHints: [String] {
        var names: [String] = []
        if let context = channel.historyContext {
            names.append(context.episodeFlag)
            names.append(context.episodeName)
            names.append(context.videoName)
        }
        if let quality = channel.quality { names.append(quality) }
        names.append(channel.name)
        if let video = store.catalog(for: channel)?.video { names.append(video.remarks) }
        return names
    }

    /// The tier playing now: what the player shows, else the playlist's RESOLUTION, else the names (`SmartTierGuess`).
    var currentGuess: SmartTierGuess.Guess {
        if shownTier != .unknown { return SmartTierGuess.Guess(tier: shownTier, basis: .measured) }
        // What this line of this source showed for the title before beats its name and its playlist.
        if let remembered = rememberedTier { return SmartTierGuess.Guess(tier: remembered, basis: .measured) }
        let probed: SmartQuality.Tier = currentProbe?.best?.tier ?? .unknown
        if probed != .unknown { return SmartTierGuess.Guess(tier: probed, basis: .playlist) }
        return SmartTierGuess.resolve(names: nameHints)
    }

    /// The picture this source's line showed for the title on an earlier play (`SmartMeasuredTiers`).
    private var rememberedTier: SmartQuality.Tier? {
        guard let sourceKey, let scope = SmartPlaybackCenter.titleKey(channel) else { return nil }
        return SmartMeasuredTiers.shared.tier(source: sourceKey, title: scope, line: channel.historyContext?.episodeFlag, exactLine: true)
    }

    /// Files the picture measured now for this source, title and line, for the next play and every list that shows it.
    private func remember(width: Int, height: Int) {
        guard let sourceKey, let scope = SmartPlaybackCenter.titleKey(channel) else { return }
        SmartMeasuredTiers.shared.record(source: sourceKey, title: scope, line: channel.historyContext?.episodeFlag,
                                         width: width, height: height)
    }

    func start(landed: Bool) {
        var episode = state
        episode.policy.started(at: Date())
        state = episode
        applyLock(lock)
        let guess = currentGuess
        log("start tier=\(guess.tier.label.isEmpty ? "unknown" : guess.tier.label) basis=\(guess.basis) lock=\(lock.rawValue)")
        if !landed { takeNextPick() }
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
            let tier: SmartQuality.Tier = result.best?.tier ?? .unknown
            self.log("playlist variants=\(result.variants.count) tier=\(tier.label) ads=\(result.adBreaks)")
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
        // The picture this copy really played, filed when its playback ends (the player read it, not a name).
        if let sourceKey, shownTier != .unknown, !suspended {
            report(SmartQuality(tier: shownTier), key: sourceKey)
            log("played tier=\(shownTier.label) source=\(sourceKey)")
        }
        suspended = true
        ranking?.cancel(); ranking = nil; rankingID = UUID()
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
        log("picture after=\(seconds.isFinite ? Int(seconds * 1000) : -1)ms")
        // A quality locked for the title that this copy plainly isn't in: looked for now, not after 30 s.
        let playing = currentGuess.tier
        if let wanted = lock.tier, playing != .unknown, playing != wanted, SmartSourceSettings.autoSwitch() {
            log("lock \(lock.rawValue) unmet by \(playing.label): looking now")
            Task { [weak self] in
                guard let self else { return }
                await self.rank(wide: true)
                self.considerUpgrade(asked: false)
            }
        }
    }

    /// Once a second from the player: whether it waits for data (seeks and restores already left out), where it is,
    /// how many seconds are buffered ahead, bytes per second arriving and needed, and the item's presentation size.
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
        // A file or stream the local remux opened: its own picture, before any conversion for this device.
        if let decoded = SmartDecodedPicture.latest(since: attachedAt), decoded.tier > shownTier {
            shownTier = decoded.tier
            log("picture decoded=\(decoded.width)x\(decoded.height) tier=\(decoded.tier.label)")
            remember(width: decoded.width, height: decoded.height)
        }
        if let size = presentation, size.height > 0, size.width > 0 {
            let tier = SmartQuality.Tier(width: Int(size.width), height: Int(size.height))
            if tier > shownTier {
                shownTier = tier
                log("picture size=\(Int(size.width))x\(Int(size.height)) tier=\(tier.label)")
                remember(width: Int(size.width), height: Int(size.height))
            }
            if playing, tier != .unknown, tier > (currentProbe?.best?.tier ?? .unknown) {
                let bits: Double? = required.map { $0 * 8 }
                report(SmartQuality(tier: tier, bitrate: bits), key: sourceKey)
            }
        }
        var episode = state
        var decision: SmartSwitchPolicy.Decision = .stay
        let counts = waiting && started && now > seekGraceUntil
        if counts && !stalled {
            stalled = true
            stallsThisPlay += 1
            stableSeconds = 0
            SmartSourceStore.shared.stalled(key: sourceKey, now: now)
            decision = episode.policy.stallBegan(at: now)
            log("stall #\(stallsThisPlay) at=\(position.isFinite ? Int(position) : -1)")
        } else if !counts && stalled {
            stalled = false
            episode.policy.stallEnded(at: now)
        }
        if playing && !stalled && started { stableSeconds += 1 }
        if decision == .stay, started {
            decision = episode.policy.tick(at: now, throughput: measuring ? received.map { $0 * 8 } : nil,
                                           bitrate: measuring ? required.map { $0 * 8 } : nil)
        }
        // Switching off: stalls are still filed, but nothing is spent on a move that won't happen.
        if !SmartSourceSettings.autoSwitch() {
            if case .switchNow(let reason) = decision {
                episode.policy.notSwitched(at: now)
                log("move \(reason.rawValue) not made: \(SmartNoOp.autoSwitchOff.rawValue)")
                decision = .stay
            }
        }
        state = episode
        // 30 s of stable playback: the standby is looked for once, then refreshed by the policy every 10 minutes.
        if stableSeconds >= Int(SmartSwitchPolicy.stableBeforeStandby), !backgroundStarted {
            backgroundStarted = true
            prepareStandby(because: "stable \(stableSeconds)s")
        }
        if let duration = session?.duration, !nextPrepared, SmartNextEpisode.shouldPrepare(position: position, duration: duration) {
            nextPrepared = true
            prepareNext()
        }
        switch decision {
        case .stay: break
        case .prepareStandby:
            // The policy's 10-minute refresh (a fresh play address too); before 30 s stable it waits for the first.
            if backgroundStarted { prepareStandby(because: "refresh") }
        case .switchNow(let reason): move(for: reason)
        case .askUser(let reason):
            log("move \(reason.rawValue) not made: \(SmartNoOp.limitReached.rawValue)")
            center.show(L10n.text("This source keeps stalling. Try Change Source."), undo: false)
        }
    }

    /// Looks for a standby in the background and moves to it when the lock or 先播后升 wants it.
    private func prepareStandby(because why: String) {
        // Nothing would move to it: a lock or 先播后升 moves only with switching on, and so does a failure.
        guard SmartSourceSettings.autoSwitch() else { log("standby not prepared (\(why)): \(SmartNoOp.autoSwitchOff.rawValue)"); return }
        // Not on cellular unless a quality was locked: the search and probes cost data.
        if lock == .automatic, SmartSourceStore.shared.network == .cellular {
            log("standby not prepared (\(why)): cellular")
            return
        }
        Task { [weak self] in
            guard let self else { return }
            await self.rank(wide: false)
            self.considerUpgrade(asked: false)
        }
    }

    /// The source's own lines are used up after a failure: another source's copy, if smart switching is on. Returns the
    /// label the waiting screen shows, or nil to let the failure show. Every way this ends without a move says so to the
    /// session, so its waiting screen never spins on.
    func fallback() -> String? {
        guard isCurrent else { log("failure: \(SmartNoOp.notCurrent.rawValue)"); return nil }
        guard SmartSourceSettings.autoSwitch() else { log("failure: \(SmartNoOp.autoSwitchOff.rawValue)"); return nil }
        guard let sourceKey, let session else { return nil }
        if !started { SmartSourceStore.shared.started(key: sourceKey, seconds: nil, failed: true) }
        let captured = capturePosition()
        var episode = state
        let decision = episode.policy.failed()
        state = episode
        guard case .switchNow = decision else {
            log("failure: \(SmartNoOp.limitReached.rawValue)")
            return nil
        }
        log("failure: moving at=\(Int(captured))")
        Task { [weak self, weak session] in
            guard let self else { session?.lineSwitchFailed(L10n.text("No other source has this title.")); return }
            await self.ensureFreshStandby()
            let (target, _) = self.pickForMove(.failure)
            if let target, self.switchTo(target, reason: L10n.text("didn't play"), captured: captured, why: "failed") { return }
            self.notSwitched(.noStandby)
            session?.lineSwitchFailed(L10n.text("No other source has this title."))
            self.offerUncertain()
        }
        return L10n.text("another source")
    }

    /// The position when a move is decided (`SmartResumePoint`): the session's, else the last one ticked.
    private func capturePosition() -> Double {
        let live = session?.position ?? 0
        if live.isFinite, live > 1 { return live }
        return lastPosition ?? 0
    }

    // MARK: Standby

    /// Searches (once per title for a while) and ranks the other copies; one run at a time. A run under another lock,
    /// or narrower than `wide` asks for, runs again once the one running ends.
    private func rank(wide: Bool) async {
        if let ranking {
            await ranking.value
            if rankedLock == lock && (rankedWide || !wide) { return }
        }
        let id = UUID()
        rankingID = id
        let task = Task { [weak self] in
            guard let self else { return }
            await self.gatherAndRank(wide: wide)
        }
        ranking = task
        await task.value
        if rankingID == id { ranking = nil }
    }

    /// The standby, fetched again when its play address is older than 10 minutes (signed addresses expire).
    private func ensureFreshStandby() async {
        if let standby, SmartStandbyAge.isStale(preparedAt: standby.at, now: Date()) {
            log("standby \(standby.candidate.site.key) stale: refreshing")
            self.standby = nil
        }
        if standby == nil { await rank(wide: false) }
    }

    private func gatherAndRank(wide: Bool) async {
        guard let context = channel.historyContext, let config = store.subscription, let catalog = store.catalog(for: channel),
              let title = SmartPlaybackCenter.titleKey(channel) else { log("rank skipped: no title"); return }
        let lockNow = lock
        log("rank begin wide=\(wide) lock=\(lockNow.rawValue)")
        // By the work, not only its name: a remake or a same-named title is another entry.
        let titleKey = title + "#" + (catalog.video.doubanID?.smartNonEmpty ?? context.year ?? "")
        var list: [SourceTitleMatch.Candidate]
        if let cached = center.candidates[titleKey], Date().timeIntervalSince(cached.at) < SmartPlaybackCenter.candidateLifetime,
           cached.wide || !wide {
            list = cached.list
            log("rank candidates cached=\(list.count)")
        } else {
            let plan: SmartCandidateSearchPlan = wide ? .requested : .background
            let outcome = await SmartCandidateSearch.run(store, name: context.videoName, year: context.year,
                                                         playing: context.sourceKey, plan: plan)
            list = outcome.matches
            // A search cut short isn't kept: the next one asks the sources again.
            guard !Task.isCancelled else { log("rank cancelled during search"); return }
            center.candidates[titleKey] = SmartPlaybackCenter.CandidateList(at: Date(), list: list, wide: wide)
            if center.candidates.count > 50 { center.candidates = center.candidates.filter { $0.key == titleKey } }
        }
        let skip = state.left
        let playingEpisodes = catalog.video.episodes
        let currentEpisode = context.episode(in: playingEpisodes)
        let origin = config.origin
        let jarURL = config.spiderURL
        let myLine = playingEpisodes.filter { $0.flag == context.episodeFlag }
        let myCount: Int = myLine.filter { !SmartEpisode.isExtra($0.name) }.count
        let currentName: String = currentEpisode?.name ?? context.episodeName
        let mySeason: Int? = SmartTitleMatch.season(in: catalog.video.name) ?? SmartTitleMatch.season(in: context.videoName)
        let myDouban: String? = catalog.video.doubanID?.smartNonEmpty
        let wantedYear: String? = context.year
        let scorer = SmartSourceStore.shared
        // Whether a copy is surely this title, and the bucket it fell in when not (`SmartEligibility`).
        func eligibility(_ c: SourceTitleMatch.Candidate) -> (level: SmartMatchLevel, bucket: SmartEligibility.Bucket) {
            let year: SmartEligibility.YearFit
            switch c.year {
            case .same: year = .same
            case .unknown: year = .unknown
            case .other: year = .other
            }
            var counts: [Int]?
            var holds: Bool?
            if !c.video.episodes.isEmpty {
                var perLine: [String: Int] = [:]
                for episode in c.video.episodes where !SmartEpisode.isExtra(episode.name) { perLine[episode.flag, default: 0] += 1 }
                counts = Array(perLine.values)
                if myCount > 1 {
                    let names: [String] = c.video.episodes.map { $0.name }
                    holds = SmartEpisodeMap.holds(currentName, in: names)
                }
            }
            let theirSeason: Int? = SmartTitleMatch.season(in: c.video.name)
            let input = SmartEligibility.Input(myDouban: myDouban, theirDouban: c.video.doubanID, mySeason: mySeason,
                                               theirSeason: theirSeason, laterSeason: c.laterSeason, year: year,
                                               myEpisodeCount: myCount, theirEpisodeCounts: counts, hasCurrentEpisode: holds)
            return SmartEligibility.classify(input)
        }
        func isDrive(_ c: SourceTitleMatch.Candidate) -> Bool { SmartDrive.isDrive(key: c.site.key, name: c.site.name, api: c.site.api) }
        func usable(_ c: SourceTitleMatch.Candidate) -> Bool {
            let key = SmartSourceStore.key(c.site, origin: origin)
            return !scorer.isDead(key) && !scorer.record(key).needsLogin
        }
        // Search results rarely carry episodes or a year: the best-scored copies matched by name alone have their
        // details read (a few at a time, once per list), and their episode lists and years decide.
        var unread: [SourceTitleMatch.Candidate] = []
        for c in list where c.site.key != context.sourceKey && !skip.contains(c.id) && !isDrive(c) && usable(c) && !center.detailUnreadable(c.id) {
            if eligibility(c).bucket == .needsEpisodes { unread.append(c) }
        }
        if !unread.isEmpty {
            var scores: [String: Double] = [:]
            for c in unread { scores[c.id] = scorer.score(SmartSourceStore.key(c.site, origin: origin)).total }
            let sorted: [SourceTitleMatch.Candidate] = unread.sorted { (scores[$0.id] ?? 0) > (scores[$1.id] ?? 0) }
            let reading: [SourceTitleMatch.Candidate] = Array(sorted.prefix(Self.detailReads))
            var jobs: [DetailJob] = []
            for c in reading {
                let client = CatalogClient(site: c.site, origin: origin, jarURL: jarURL).applying(config)
                jobs.append(DetailJob(id: c.id, client: client, videoID: c.video.id))
            }
            let read: [String: Video] = await Self.readDetails(jobs)
            guard !Task.isCancelled else { log("rank cancelled during details"); return }
            var replaced = 0
            for c in reading {
                guard let video = read[c.id], !video.episodes.isEmpty else { center.markDetailUnreadable(c.id); continue }
                guard let index = list.firstIndex(where: { $0.id == c.id }) else { continue }
                let year: SourceTitleMatch.Year = c.year == .unknown ? Self.yearFit(video.year, wanted: wantedYear) : c.year
                list[index] = SourceTitleMatch.Candidate(site: c.site, video: video, laterSeason: c.laterSeason, year: year, position: c.position)
                replaced += 1
            }
            log("rank details read=\(replaced) of=\(reading.count) unread=\(unread.count)")
            if replaced > 0, let cached = center.candidates[titleKey] {
                center.candidates[titleKey] = SmartPlaybackCenter.CandidateList(at: cached.at, list: list, wide: cached.wide)
            }
        }
        var scored: [(SourceTitleMatch.Candidate, SmartCandidate)] = []
        var nameOnly: [SourceTitleMatch.Candidate] = []
        var buckets: [SmartEligibility.Bucket: Int] = [:]
        var measuredIDs = Set<String>()
        var drives = 0, sameSource = 0, leftCount = 0, unavailableCount = 0
        for c in list {
            if c.site.key == context.sourceKey { sameSource += 1; continue }
            if skip.contains(c.id) { leftCount += 1; continue }
            // Drives are chosen by hand only: a sign-in, the viewer's quota, a transcode of another size.
            if isDrive(c) { drives += 1; continue }
            let match = eligibility(c)
            buckets[match.bucket, default: 0] += 1
            guard match.level != .none else { continue }
            let key = SmartSourceStore.key(c.site, origin: origin)
            let record = scorer.record(key)
            if scorer.isDead(key) || record.needsLogin { unavailableCount += 1; continue }
            var names: [String] = [c.video.name, c.video.remarks]
            for flag in Self.flags(of: c.video) { names.append(flag) }
            // What this source really showed for the title beats every name (超级无敌4k that plays 720P).
            let measured: SmartQuality.Tier? = SmartMeasuredTiers.shared.tier(source: key, title: title)
            if measured != nil { measuredIDs.insert(c.id) }
            let guess = SmartTierGuess.resolve(measured: measured, names: names, sourceRecord: record.bestQuality?.tier)
            let hint = SmartQuality(tier: guess.tier)
            let item = SmartCandidate(id: c.id, match: match.level, score: scorer.score(key, hint: hint), hint: hint)
            if item.match.automatic { scored.append((c, item)) } else { nameOnly.append(c) }
        }
        uncertain = nameOnly
        log("rank buckets \(SmartEligibility.summary(buckets)) playing=\(sameSource) left=\(leftCount) drives=\(drives) unavailable=\(unavailableCount)")
        let ordered: [(SourceTitleMatch.Candidate, SmartCandidate)] = scored.sorted { $0.1.score > $1.1.score }
        var probes: [String: SmartProbe.Result] = [:]
        var headers: [String: [String: String]] = [:]
        var answered = Set<String>()
        var asked = Set<String>()
        // On cellular the playlists are read, but no segment is downloaded to time a source.
        let measure = SmartSourceStore.shared.network != .cellular
        let wantedTier: SmartQuality.Tier? = lockNow.tier
        var wave = 0
        // A few at a time, best first, until one answers (and, under a lock, one in the locked tier answers).
        while wave < Self.probeWaves {
            var jobs: [ProbeJob] = []
            for (c, _) in ordered where !asked.contains(c.id) && jobs.count < Self.probeWidth {
                asked.insert(c.id)
                let client = CatalogClient(site: c.site, origin: origin, jarURL: jarURL).applying(config)
                jobs.append(ProbeJob(id: c.id, key: c.site.key, client: client, video: c.video))
            }
            if jobs.isEmpty { break }
            wave += 1
            let reports: [ProbeReport] = await Self.probe(jobs, current: currentEpisode, playing: playingEpisodes, measure: measure)
            guard !Task.isCancelled else { log("rank cancelled during probes"); return }
            for report in reports {
                log("probe \(report.key) \(report.note)")
                if let result = report.result { probes[report.id] = result; headers[report.id] = report.headers; answered.insert(report.id) }
            }
            if answered.isEmpty { continue }
            guard let wantedTier else { break }
            var lockedAnswered = false
            for (c, item) in ordered where answered.contains(c.id) {
                let stated: SmartQuality? = measuredIDs.contains(c.id) ? item.hint : (probes[c.id]?.best ?? item.hint)
                if stated?.tier == wantedTier { lockedAnswered = true; break }
            }
            if lockedAnswered { break }
        }
        var smart: [SmartCandidate] = []
        for (c, base) in scored {
            var item = base
            if let probe = probes[c.id] {
                // A measured picture outranks what the playlist states.
                if !measuredIDs.contains(c.id) { item.variants = probe.variants }
                item.measuredSpeed = probe.speed
                let key = SmartSourceStore.key(c.site, origin: origin)
                SmartSourceStore.shared.probed(key: key)
                if let best = probe.best, measure { SmartSourceStore.shared.measured(key: key, quality: best) }
            } else if asked.contains(c.id) {
                // Asked and nothing came: not a standby now.
                item.unavailable = true
            }
            smart.append(item)
        }
        let result = SmartPicker.rank(smart, mode: SmartSourceSettings.mode(), choice: lockNow, bandwidth: lastSpeed)
        rankedLock = lockNow
        rankedWide = wide
        log("rank end candidates=\(list.count) automatic=\(scored.count) nameOnly=\(nameOnly.count) drives=\(drives) asked=\(asked.count) probed=\(answered.count) tiers=\(Self.tierSummary(smart)) lockUnavailable=\(result.lockUnavailable)")
        // Only a probed copy stands by: one that answered nothing yet may not play either.
        guard !Task.isCancelled, isCurrent else { return }
        var chosen: [Standby] = []
        let now = Date()
        for pick in result.ranked where answered.contains(pick.candidate.id) {
            guard let match = scored.first(where: { $0.0.id == pick.candidate.id }) else { continue }
            chosen.append(Standby(candidate: match.0, pick: pick, probe: probes[match.0.id], at: now))
        }
        guard let first = chosen.first else {
            let why: String
            if scored.isEmpty { why = "no automatic match" } else if answered.isEmpty { why = "no candidate answered a probe (asked \(asked.count))" } else { why = "none ranked" }
            log("standby none: \(why)")
            standbys = []; SmartStitch.shared.clear(); return
        }
        standbys = chosen
        let candidate = first.candidate
        let probe = first.probe
        log("standby \(candidate.site.key) tier=\(first.tier.label) reason=\(first.pick.reason.rawValue) score=\(Int(first.pick.candidate.score.total)) alternates=\(chosen.count - 1)")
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
            if paired > 0 { log("stitch paired=\(paired) with \(candidate.site.key)") }
        }
    }

    // MARK: Reading details and probing, off the main actor

    /// Copies matched by name only whose details are read per ranking, and how long each read may take.
    nonisolated static let detailReads = 8
    /// Probes run `probeWidth` at a time, at most `probeWaves` rounds, each stream given `probeTimeout` seconds.
    nonisolated static let probeWidth = 4
    nonisolated static let probeWaves = 3
    nonisolated static let probeTimeout: TimeInterval = 6

    struct DetailJob: Sendable {
        let id: String
        let client: CatalogClient
        let videoID: String
    }

    struct ProbeJob: Sendable {
        let id: String
        let key: String
        let client: CatalogClient
        let video: Video
    }

    struct ProbeReport: Sendable {
        let id: String
        let key: String
        let result: SmartProbe.Result?
        let headers: [String: String]
        let note: String
    }

    nonisolated private static func readDetails(_ jobs: [DetailJob]) async -> [String: Video] {
        var found: [String: Video] = [:]
        await withTaskGroup(of: (String, Video?).self) { group in
            var next = 0
            func add() {
                guard next < jobs.count else { return }
                let job = jobs[next]
                next += 1
                group.addTask {
                    let video: Video? = await SmartPlayback.withDeadline(8) {
                        try await SmartPlayback.retryingBusy { try await job.client.detail(job.videoID) }
                    }
                    return (job.id, video)
                }
            }
            for _ in 0..<min(4, jobs.count) { add() }
            while let (id, video) = await group.next() {
                if let video { found[id] = video }
                add()
            }
        }
        return found
    }

    nonisolated private static func probe(_ jobs: [ProbeJob], current: Episode?, playing: [Episode], measure: Bool) async -> [ProbeReport] {
        await withTaskGroup(of: ProbeReport.self, returning: [ProbeReport].self) { group in
            for job in jobs {
                group.addTask { await SmartPlayback.probeOne(job, current: current, playing: playing, measure: measure) }
            }
            var reports: [ProbeReport] = []
            for await report in group { reports.append(report) }
            return reports
        }
    }

    /// One candidate: its details when the search gave no episodes, the episode playing here, its play address (a
    /// plugin resolves it), then its stream. Every way it ends says what happened, for the log.
    nonisolated private static func probeOne(_ job: ProbeJob, current: Episode?, playing: [Episode], measure: Bool) async -> ProbeReport {
        func failed(_ note: String) -> ProbeReport {
            ProbeReport(id: job.id, key: job.key, result: nil, headers: [:], note: "failed: " + note)
        }
        var video = job.video
        if video.episodes.isEmpty {
            do { video = try await retryingBusy { try await job.client.detail(job.video.id) } }
            catch { return failed("detail: " + describe(error)) }
        }
        guard let episode = SourceSwitch.episodeOrCounterpart(for: current, among: playing, in: video.episodes) else {
            return failed("no matching episode among \(video.episodes.count)")
        }
        let played: Channel
        do { played = try await retryingBusy { try await job.client.playback(episode) } }
        catch { return failed("play \(episode.name): " + describe(error)) }
        let outcome: SmartProbe.Outcome = await SmartProbe.shared.outcome(played.url, headers: played.headers, measureSpeed: measure,
                                                                          timeout: probeTimeout)
        guard let result = outcome.result else {
            let why: String = outcome.failure?.description ?? "no answer"
            let host: String = played.url.host() ?? "-"
            return failed("stream: \(why) host=\(host)")
        }
        let tier: String = result.best?.tier.label ?? "?"
        let speed: String = result.speed.map { String(format: "%.1fMbps", $0 / 1_000_000) } ?? "-"
        return ProbeReport(id: job.id, key: job.key, result: result, headers: played.headers,
                           note: "ok tier=\(tier) speed=\(speed) episode=\(episode.name)")
    }

    /// A plugin runtime busy with another source's call turns this one away at once: asked again once, a moment later.
    nonisolated static func retryingBusy<T>(_ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch {
            guard PluginQueue.isBusy(error), !Task.isCancelled else { throw error }
            try await Task.sleep(for: .milliseconds(1500))
            return try await work()
        }
    }

    /// `work`'s answer, or nil when it fails or takes longer than `seconds`.
    nonisolated static func withDeadline<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () async throws -> T) async -> T? {
        await withTaskGroup(of: T?.self, returning: T?.self) { group in
            group.addTask { try? await work() }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            let first: T?? = await group.next()
            group.cancelAll()
            return first ?? nil
        }
    }

    nonisolated static func describe(_ error: Error) -> String {
        String(error.localizedDescription.prefix(100))
    }

    /// How a year read from a copy's details sits with the title's (a year off counts as the same, as in search).
    static func yearFit(_ text: String?, wanted: String?) -> SourceTitleMatch.Year {
        guard let wanted, let year = Int(wanted.prefix(4)), let text, let range = text.range(of: #"\d{4}"#, options: .regularExpression),
              let theirs = Int(text[range]) else { return .unknown }
        return abs(theirs - year) <= 1 ? .same : .other
    }

    private static func flags(of video: Video) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for episode in video.episodes where seen.insert(episode.flag).inserted { result.append(episode.flag) }
        return result
    }

    /// "4K:2,1080P:5,?:3" for the log.
    private static func tierSummary(_ items: [SmartCandidate]) -> String {
        var counts: [Int: Int] = [:]
        for item in items {
            let tier: SmartQuality.Tier = item.best?.tier ?? .unknown
            counts[tier.rawValue, default: 0] += 1
        }
        var parts: [String] = []
        for raw in counts.keys.sorted(by: >) {
            let tier = SmartQuality.Tier(rawValue: raw) ?? .unknown
            let label = tier == .unknown ? "?" : tier.label
            parts.append(label + ":" + String(counts[raw] ?? 0))
        }
        return parts.joined(separator: ",")
    }

    /// 先播后升 and the quality lock: a standby sharper than what plays (or holding the locked tier this copy lacks), that
    /// the connection carries, is moved to once. `asked`: the viewer locked a quality just now, so every outcome shows.
    private func considerUpgrade(asked: Bool) {
        guard isCurrent else { log("upgrade: \(SmartNoOp.notCurrent.rawValue)"); return }
        let wanted = lock
        let playing = currentGuess.tier
        var hasLock = false
        if let tier = wanted.tier, let variants = currentProbe?.variants {
            hasLock = variants.contains { $0.tier == tier }
        }
        // The copies an upgrade may go to: not one just left or turned down, unless the viewer asked just now.
        var allowed: [Standby] = []
        for candidate in standbys {
            if !asked, let why = block(.upgrade, to: candidate, playing: playing) {
                log("upgrade skips \(candidate.candidate.site.key): \(why.rawValue)")
                continue
            }
            allowed.append(candidate)
        }
        // Under a lock, the first copy in the locked tier; else the best one.
        var target: Standby? = allowed.first
        if let tier = wanted.tier, let locked = allowed.first(where: { $0.tier == tier }) { target = locked }
        var fits = false
        if let target { fits = SmartPicker.fits(target.pick, bandwidth: lastSpeed) }
        let decision = SmartUpgradeDecision.decide(playing: playing, playingHasLock: hasLock, standby: target?.tier, lock: wanted,
                                                   upgrades: SmartSourceSettings.upgrades(), fits: fits,
                                                   alreadyUpgraded: state.upgraded)
        switch decision {
        case .stay(let reason):
            log("upgrade stay: \(reason.rawValue) playing=\(playing.label) standby=\(target?.tier.label ?? "-") lock=\(wanted.rawValue)")
            guard asked, let tier = wanted.tier else { return }
            switch reason {
            case .lockSatisfied:
                center.show(L10n.text("This source already plays %@.", tier.label), undo: false)
            case .noStandby, .lockNotFound:
                center.show(L10n.text("No source with %@ was found.", tier.label), undo: false)
                offerUncertain()
            default:
                center.show(L10n.text("No source with %@ was found.", tier.label), undo: false)
            }
        case .switchTo(let why):
            guard let target else { return }
            guard SmartSourceSettings.autoSwitch() || asked else { log("upgrade: \(SmartNoOp.autoSwitchOff.rawValue)"); return }
            var episode = state
            episode.upgraded = true
            state = episode
            if !switchTo(target, reason: nil, captured: capturePosition(), why: why.rawValue), asked {
                center.show(L10n.text("No source with %@ was found.", target.tier.label), undo: false)
            }
        }
    }

    /// Copies matched by name only: offered when the viewer needed a copy and no sure match exists.
    private func offerUncertain() {
        guard isCurrent || center.engine === self else { return }
        guard !uncertain.isEmpty else { log("chooser: no uncertain candidates"); return }
        center.offer(uncertain, prompt: L10n.text("Not sure these are the same title. Choose one?"))
    }

    // MARK: Moving

    private func notSwitched(_ reason: SmartNoOp) {
        log("move not made: \(reason.rawValue)")
        var episode = state
        episode.policy.notSwitched(at: Date())
        state = episode
    }

    /// Whether a move of `kind` may go to `standby` (`SmartMoveGuard`): no lower tier for a stall, no ping-pong.
    private func block(_ kind: SmartMoveGuard.Kind, to standby: Standby, playing: SmartQuality.Tier) -> SmartNoOp? {
        let title = SmartPlaybackCenter.titleKey(channel) ?? ""
        let source = standby.candidate.site.key
        return SmartMoveGuard.check(kind, playing: playing, candidate: standby.tier,
                                    leftAt: center.recentMoves.leftAt(title: title, source: source),
                                    rejectedAt: center.recentMoves.rejectedAt(title: title, source: source), now: Date())
    }

    /// The first standby a move of `kind` may go to, else why none.
    private func pickForMove(_ kind: SmartMoveGuard.Kind) -> (Standby?, SmartNoOp?) {
        let playing = currentGuess.tier
        var last: SmartNoOp?
        for candidate in standbys {
            if let why = block(kind, to: candidate, playing: playing) {
                log("move skips \(candidate.candidate.site.key) tier=\(candidate.tier.label): \(why.rawValue) playing=\(playing.label)")
                last = why
                continue
            }
            return (candidate, nil)
        }
        return (nil, last ?? .noStandby)
    }

    private func move(for reason: SmartSwitchPolicy.Reason) {
        guard SmartSourceSettings.autoSwitch() else { notSwitched(.autoSwitchOff); return }
        guard session?.showsPicture == true || reason == .failed else { notSwitched(.notShowingPicture); return }
        // One owner at a time: the source's own line switch or an episode being resolved goes first.
        let lineSwitching = session?.isSwitchingLine ?? false
        let mayMove = SmartFailureOwner.smartMayMoveOnStall(lineSwitchInFlight: lineSwitching,
                                                            episodeResolving: store.resolvingEpisode != nil,
                                                            sourceSwitchInFlight: store.switchingSource != nil)
        guard mayMove else { notSwitched(.lineSwitching); return }
        // One decision at a time: a burst of stalls (or presses of the test buttons) decides once.
        guard moveGate.begin(at: Date(), failure: reason == .failed) else { notSwitched(.debounced); return }
        let captured = capturePosition()
        log("move \(reason.rawValue) decided at=\(Int(captured))")
        Task { [weak self] in
            guard let self else { return }
            defer { self.moveGate.end() }
            await self.ensureFreshStandby()
            guard self.isCurrent else { self.notSwitched(.notCurrent); return }
            let kind: SmartMoveGuard.Kind = reason == .failed ? .failure : .stall
            let (target, refusal) = self.pickForMove(kind)
            guard let standby = target else { self.notSwitched(refusal ?? .noStandby); return }
            let why: String
            switch reason {
            case .failed: why = L10n.text("didn't play")
            case .stalls, .longStall: why = L10n.text("kept stalling")
            case .slowDownload: why = L10n.text("was too slow")
            }
            if !self.switchTo(standby, reason: why, captured: captured, why: reason.rawValue) { self.notSwitched(.switching) }
        }
    }

    /// Plays the standby from the moment playing when the move was decided (`captured`, `SmartResumePoint`). False when
    /// nothing started.
    @discardableResult
    private func switchTo(_ standby: Standby, reason: String?, captured: Double?, why: String) -> Bool {
        guard let catalog = store.catalog(for: channel), let playing = store.playing, playing == channel else {
            log("switch \(why): \(SmartNoOp.notCurrent.rawValue)"); return false
        }
        guard store.switchingSource == nil else { log("switch \(why): \(SmartNoOp.switching.rawValue)"); return false }
        let reading = session?.position ?? 0
        let live: Double = reading.isFinite ? reading : 0
        let advancing: Bool = (session?.showsPicture ?? false) && !stalled && !(session?.paused ?? true)
        let position = SmartResumePoint.choose(captured: captured, live: live, advancing: advancing)
        let duration = session?.duration ?? 0
        // The player's timeline is the playlist as served when its length matches that, else the one with ads cut.
        var mine: SmartHLS.Media?
        if let probe = currentProbe, duration > 0 {
            // Ad-cut first: with no ads the two are the same, and the standby's ad-cut one is what it will play.
            if let content = probe.media, abs(content.total - duration) < 2 { mine = content }
            else if let raw = probe.raw, abs(raw.total - duration) < 2 { mine = raw }
        }
        let usesRaw = mine != nil && mine != currentProbe?.media && mine == currentProbe?.raw
        let theirs: SmartHLS.Media? = usesRaw ? standby.probe?.raw : standby.probe?.media
        var alignment: SegmentAlignment.Match = .none
        if let mine, let theirs { alignment = SegmentAlignment.map(position, from: mine, to: theirs) }
        var estimated = false
        var mapped: Double?
        let fromLength: Double? = duration > 0 ? duration : mine?.total
        switch ResumeMapping.position(position, from: fromLength, to: theirs?.total, alignment: alignment) {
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
        if let title = SmartPlaybackCenter.titleKey(channel) {
            center.recentMoves.moved(title: title, from: catalog.client.site.key, to: standby.candidate.site.key, at: Date())
        }
        let quality = standby.tier.label
        let name = standby.candidate.site.name
        var text: String
        if let reason {
            text = L10n.text("This source %@. Switched to %@ %@.", reason, name, quality)
        } else if quality.isEmpty {
            text = L10n.text("Switched to %@ %@.", name, quality)
        } else {
            text = L10n.text("Switched to %@ · %@.", name, quality)
        }
        text = text.replacingOccurrences(of: "  ", with: " ")
        if estimated { text += " " + L10n.text("The other copy differs a little: started near the same moment.") }
        let mappedLog: Int = mapped.map { Int($0) } ?? -1
        let capturedLog: Int = captured.map { Int($0) } ?? -1
        let exact: Bool = alignment != .none
        log("switch \(why) \(catalog.client.site.key) -> \(standby.candidate.site.key) at=\(Int(position)) captured=\(capturedLog) live=\(Int(live)) mapped=\(mappedLog) exact=\(exact)")
        flush()
        center.beginHandoff(root: root, to: standby.candidate, text: text)
        self.standby = nil
        SmartStitch.shared.clear()
        store.switchSource(to: standby.candidate, from: channel, position: mapped, failed: { [weak session = self.session] message in
            SmartPlaybackCenter.shared.log("switch failed: \(message)")
            SmartPlaybackCenter.shared.cancelHandoff()
            session?.lineSwitchFailed(message)
        })
        // Undo comes with the notice again once the other copy plays (`attach`).
        center.show(L10n.text("Switching to %@…", name), undo: false)
        return true
    }

    /// A copy the viewer chose in the chooser: played from here.
    func choose(_ candidate: SourceTitleMatch.Candidate) {
        center.choices = nil
        guard let catalog = store.catalog(for: channel), store.playing == channel, store.switchingSource == nil else {
            log("chooser pick ignored: \(SmartNoOp.switching.rawValue)"); return
        }
        let position = capturePosition()
        var episode = state
        let leaving = SourceTitleMatch.Candidate(site: catalog.client.site, video: catalog.video)
        episode.left.insert(leaving.id)
        episode.previous = leaving
        episode.upgraded = true
        state = episode
        log("chooser pick \(candidate.site.key) at=\(Int(position))")
        center.beginHandoff(root: root, to: candidate, text: L10n.text("Switched to %@ %@.", candidate.site.name, ""))
        store.switchSource(to: candidate, from: channel, position: position > 1 ? max(0, position - 3) : nil, failed: { [weak session = self.session] message in
            SmartPlaybackCenter.shared.cancelHandoff()
            session?.lineSwitchFailed(message)
        })
        center.show(L10n.text("Switching to %@…", candidate.site.name), undo: false)
    }

    /// Undo in the notice: back to the copy left, from where this one is now.
    func undo() {
        guard let previous = state.previous, let session, let playing = store.playing, playing == channel, store.switchingSource == nil else {
            log("undo: \(SmartNoOp.switching.rawValue)"); return
        }
        var episode = state
        episode.policy.undone()
        episode.previous = nil
        episode.left.remove(previous.id)
        // The viewer chose this copy: no upgrade away from it again this episode.
        episode.upgraded = true
        state = episode
        center.clearNotice()
        // Undone: the copy moved to is turned down, and the one gone back to isn't "just left".
        if let title = SmartPlaybackCenter.titleKey(channel) {
            center.recentMoves.playedByHand(title: title, source: previous.site.key, at: Date())
        }
        log("undo -> \(previous.site.key)")
        center.beginHandoff(root: root, to: previous, text: L10n.text("Back to %@.", previous.site.name))
        store.switchSource(to: previous, from: channel, position: session.position > 1 ? session.position : nil, failed: { _ in
            SmartPlaybackCenter.shared.cancelHandoff()
        })
    }

    /// Whether Undo can act now: a move landed here and nothing else is switching.
    var canUndo: Bool { state.previous != nil && store.switchingSource == nil && isCurrent }

    // MARK: Next episode

    /// Near the end of the episode: when the next one would play better elsewhere (the lock unmet here, this source
    /// stalling, or a sharper standby), that source is checked for the next episode and remembered, so the next
    /// episode starts there (`takeNextPick`).
    private func prepareNext() {
        guard SmartSourceSettings.autoSwitch(), let scope = SmartPlaybackCenter.titleKey(channel) else { return }
        guard let next = store.nextEpisode(after: channel), let catalog = store.catalog(for: channel), let config = store.subscription else {
            log("next: no next episode"); return
        }
        let playingEpisodes = catalog.video.episodes
        let origin = config.origin
        let jarURL = config.spiderURL
        let episodeID = channel.historyContext?.episodeID ?? ""
        Task { [weak self] in
            guard let self else { return }
            let unhappy = self.stallsThisPlay >= 2
            if self.standby == nil, unhappy || self.lock != .automatic { await self.rank(wide: false) }
            guard let standby = self.standby else { self.log("next: none (no standby)"); return }
            let wanted = self.lock
            let decision = SmartUpgradeDecision.decide(playing: self.currentGuess.tier, playingHasLock: false, standby: standby.tier,
                                                       lock: wanted, upgrades: SmartSourceSettings.upgrades(),
                                                       fits: SmartPicker.fits(standby.pick, bandwidth: self.lastSpeed), alreadyUpgraded: false)
            var reason: String?
            if case .switchTo(let why) = decision { reason = why.rawValue }
            if reason == nil, unhappy { reason = "stalls" }
            guard let reason else { self.log("next: stay on this source"); return }
            let client = CatalogClient(site: standby.candidate.site, origin: origin, jarURL: jarURL).applying(config)
            var video = standby.candidate.video
            if video.episodes.isEmpty { video = (try? await client.detail(video.id)) ?? video }
            guard SourceSwitch.episodeOrCounterpart(for: next, among: playingEpisodes, in: video.episodes) != nil else {
                self.log("next: \(standby.candidate.site.key) lacks the next episode"); return
            }
            let candidate = SourceTitleMatch.Candidate(site: standby.candidate.site, video: video)
            self.center.nextPick = SmartPlaybackCenter.NextPick(scope: scope, fromEpisode: episodeID, candidate: candidate,
                                                                reason: reason, at: Date())
            self.log("next: \(standby.candidate.site.key) chosen (\(reason))")
        }
    }

    /// The next episode just started on the old source: when one was chosen for it, it moves there from the start.
    private func takeNextPick() {
        guard let pick = center.nextPick, let context = channel.historyContext else { return }
        // The same episode again (a reload, Try Again): the pick waits for the next one.
        guard context.episodeID != pick.fromEpisode else { return }
        center.nextPick = nil
        guard let scope = SmartPlaybackCenter.titleKey(channel), pick.scope == scope, Date().timeIntervalSince(pick.at) < 1800,
              pick.candidate.site.key != context.sourceKey else { return }
        guard SmartSourceSettings.autoSwitch() else { log("next pick: \(SmartNoOp.autoSwitchOff.rawValue)"); return }
        Task { [weak self] in
            // After the store has settled on this channel.
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, self.isCurrent, self.store.switchingSource == nil else { return }
            self.log("next pick -> \(pick.candidate.site.key) (\(pick.reason))")
            let text = L10n.text("Switched to %@ %@.", pick.candidate.site.name, "").replacingOccurrences(of: "  ", with: " ")
            self.center.beginHandoff(root: self.root, to: pick.candidate, text: text)
            self.store.switchSource(to: pick.candidate, from: self.channel, position: nil, failed: { [weak session = self.session] message in
                SmartPlaybackCenter.shared.log("next pick failed: \(message)")
                SmartPlaybackCenter.shared.cancelHandoff()
                session?.lineSwitchFailed(message)
            })
        }
    }

    // MARK: Quality lock

    func lockQuality(_ choice: QualityChoice) {
        log("lock requested \(choice.rawValue) playing=\(currentGuess.tier.label)")
        applyLock(choice)
        guard let tier = choice.tier else { log("lock cleared"); return }
        guard isCurrent else { log("lock: \(SmartNoOp.notCurrent.rawValue)"); return }
        let here = currentProbe?.variants.contains { $0.tier == tier } ?? false
        if here || currentGuess.tier == tier {
            log("lock: \(SmartNoOp.lockSatisfied.rawValue)")
            center.show(L10n.text("This source already plays %@.", tier.label), undo: false)
            return
        }
        center.show(L10n.text("Looking for %@ on other sources…", tier.label), undo: false)
        var episode = state
        episode.upgraded = false
        state = episode
        standby = nil
        Task { [weak self] in
            guard let self else { return }
            await self.rank(wide: true)
            self.considerUpgrade(asked: true)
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

    // MARK: Test mode

    enum Simulation { case stall, failure }

    /// Settings › Smart Source › Test Mode: acts out a long stall or a failure through the same move as a real one.
    func simulate(_ kind: Simulation) {
        // Acted out: only this episode's in-memory policy and the move itself. Nothing is written to the source's
        // record, its health or its search cooldown (a real stall files `SmartSourceStore.stalled` in `tick`).
        log("simulate \(kind == .stall ? "stall" : "failure") (nothing filed)")
        var episode = state
        var decision = SmartSwitchPolicy.Decision.stay
        switch kind {
        case .stall: decision = episode.policy.simulate(.longStall)
        case .failure: decision = episode.policy.failed()
        }
        state = episode
        switch decision {
        case .switchNow(let reason):
            if standby == nil { center.show(L10n.text("No standby source yet. Looking for one…"), undo: false) }
            move(for: reason)
        case .askUser(let reason):
            log("simulate \(reason.rawValue): \(SmartNoOp.limitReached.rawValue)")
            center.show(L10n.text("This source keeps stalling. Try Change Source."), undo: false)
        default: break
        }
    }

    var snapshot: Snapshot {
        let guess = currentGuess
        let age: Int? = standby.map { Int(Date().timeIntervalSince($0.at)) }
        return Snapshot(source: channel.historyContext?.sourceName ?? "-", tier: guess.tier, basis: guess.basis,
                        standby: standby?.candidate.site.name, standbyTier: standby?.tier ?? .unknown, standbyAge: age,
                        lock: lock, switches: state.policy.switches, stableSeconds: stableSeconds, ranking: ranking != nil)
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
                if let engine = SmartPlaybackCenter.shared.engine {
                    engine.lockQuality(value)
                } else {
                    SmartPlaybackCenter.shared.log("lock requested \(value.rawValue): no engine")
                    if value != .automatic {
                        SmartPlaybackCenter.shared.show(L10n.text("Smart source isn't active for this video."), undo: false)
                    }
                }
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
