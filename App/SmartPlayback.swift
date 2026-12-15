import SwiftUI
import AVFoundation
import TVCore

/// Another source's copy ready to play: its details, the episode playing here, and its resolved play address (a
/// probe's work, kept by the hot standby so a move makes no plugin call).
struct SmartPreparedCopy: Sendable {
    let video: Video
    let episode: Episode
    let channel: Channel
    let at: Date
}

#if !os(tvOS)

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
        /// A move that landed: shown as "Switched to [badge] name · tier" (the tier only once measured).
        var switched: Switched? = nil
    }

    /// The copy a move went to, for its notice and for the waiting card while it loads.
    struct Switched: Equatable, Sendable {
        let name: String
        let badge: String?
        /// The tier, only when measured (the player's picture, a probe of the stream's bytes or its master playlist);
        /// nil while the picture is still being checked.
        var tier: String?

        init(siteName: String, tier: String?) {
            let parts = SmartSourceLabel.split(siteName)
            name = parts.name; badge = parts.badge
            self.tier = tier.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    /// A move loading its copy: the waiting card says where it goes, instead of a second notice over the picture.
    var switching: Switching?
    struct Switching: Equatable { let target: Switched; let resume: Double? }
    /// Phase timings of the last move or ranking, for the test panel ("search 4.1s · probe 2.3s · open 1.2s").
    var timings: String?

    /// Copies matched by name only, offered when nothing matched surely at a moment the viewer needed one.
    struct Choices: Equatable, Sendable {
        let prompt: String
        let candidates: [SourceTitleMatch.Candidate]
        /// Per candidate id: what is known of it ("实测 4K · 2023"), shown under its name.
        var notes: [String: String] = [:]
    }

    /// The title's story for the test sheet (`SmartSourceSheet`): its start, then each move.
    struct TimelineEvent: Identifiable, Equatable {
        enum Kind: Equatable { case start, move }
        let id = UUID()
        let kind: Kind
        let at: Date
        let title: String
        let detail: String
    }
    var timeline: [TimelineEvent] = []
    @ObservationIgnored var timelineScope: String?
    /// The move under way, for its timeline entry once the picture shows: from, to, and what set it off.
    @ObservationIgnored var pendingMove: (from: String, to: String, trigger: String)?
    /// The last ranking: copies found, and how many were sure enough to move to by themselves.
    var lastCounts: (candidates: Int, automatic: Int)?
    /// Why there is no standby, in words, when there is none.
    var standbyNote: String?

    func beginTimeline(scope: String) {
        guard timelineScope != scope else { return }
        timelineScope = scope
        timeline = []; lastCounts = nil; standbyNote = nil
    }

    private(set) var engine: SmartPlayback?
    var notice: Notice?
    var choices: Choices?
    /// A move under way: the copy it goes to carries on the same episode's state, and shows `text` with Undo once it
    /// plays. Only that copy takes it over (`siteKey`, `videoID`), so an abandoned move never leaks into another play.
    struct Handoff { let root: String; let siteKey: String; let videoID: String; let text: String; let at: Date; var switched: Switched? = nil; var decided: Date? = nil }
    @ObservationIgnored private(set) var handoff: Handoff?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// The episode's state by its root (the copy it was first played from): switch count, sources left, the way back.
    @ObservationIgnored var episodes: [String: SmartPlayback.EpisodeState] = [:]
    /// The other sources' copies of a title, by title, for a while: every episode of a show doesn't search again.
    /// `wide`: found by a search the viewer asked for (a quality lock), which asks more sources.
    struct CandidateList: Sendable { let at: Date; let list: [SourceTitleMatch.Candidate]; let wide: Bool }
    @ObservationIgnored var candidates: [String: CandidateList] = [:]
    /// Titles whose search was widened once after a ranking found no standby (not widened again for a while).
    @ObservationIgnored var widenedTitles: Set<String> = []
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
        let landedSwitch = landed != nil ? handoff?.switched : nil
        let decided = landed != nil ? handoff?.decided : nil
        handoff = nil
        if landed == nil { switching = nil }
        if episodes.count > 100 { episodes = episodes.filter { $0.key == root } }
        let next = SmartPlayback(store: store, session: session, channel: channel, root: root)
        next.landing = landed.map { SmartPlayback.Landing(text: $0, switched: landedSwitch, decided: decided) }
        engine = next
        log("attach source=\(context.sourceKey) episode=\(context.episodeName) handoff=\(landed != nil)")
        next.start(landed: landed != nil)
        // A move landing shows its notice (with Undo) once the picture shows (`pictureShown`); until then the waiting
        // card says where it goes. Anything else showing belonged to the last play.
        clearNotice()
    }

    func clearNotice() { noticeTask?.cancel(); notice = nil }

    /// The player stopped its item: nothing runs for it until it plays again.
    func suspend() { engine?.suspend() }

    func beginHandoff(root: String, to target: SourceTitleMatch.Candidate, text: String, tier: String? = nil, resume: Double? = nil,
                      decided: Date? = nil) {
        let switched = Switched(siteName: target.site.name, tier: tier)
        handoff = Handoff(root: root, siteKey: target.site.key, videoID: target.video.id, text: text, at: Date(), switched: switched,
                          decided: decided)
        clearNotice()
        switching = Switching(target: switched, resume: resume)
    }
    /// The move failed: nothing waits for it, and its notice goes.
    func cancelHandoff() { handoff = nil; switching = nil; clearNotice() }

    /// The landed copy's picture was measured: the notice states (or corrects) its tier.
    func confirmTier(_ label: String) {
        guard var shown = notice, var switched = shown.switched, switched.tier != label, !label.isEmpty else { return }
        switched.tier = label
        shown.switched = switched
        notice = shown
    }

    /// A smart move is loading the other copy: a failure of the item still showing is that move's to finish, not the
    /// source's other lines' to start (`SmartFailureOwner`).
    var moveInFlight: Bool { engine?.moveInFlight ?? false }

    func show(_ text: String, undo: Bool, switched: Switched? = nil, seconds: Double = 8) {
        notice = Notice(text: text, canUndo: undo, switched: switched)
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            self.notice = nil
        }
    }

    func offer(_ list: [SourceTitleMatch.Candidate], prompt: String, notes: [String: String] = [:]) {
        let shown = Array(list.prefix(5))
        guard !shown.isEmpty else { return }
        log("offer uncertain=\(shown.count)")
        choices = Choices(prompt: prompt, candidates: shown, notes: notes)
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
        /// The episode its probe resolved (`SmartEpisodeMatch`): the move plays exactly this one.
        var episode: Episode? = nil
        /// Its details and its resolved play address, ready: a move plays it at once, with no plugin call (热备).
        var prepared: SmartPreparedCopy? = nil
        /// Where its tier came from (`SmartTierGuess.Evidence`).
        var basis: SmartTierGuess.Basis = .none
        var tier: SmartQuality.Tier { (pick.variant ?? pick.candidate.best)?.tier ?? .unknown }
        /// Its tier only when measured rather than named, for what the viewer is told.
        var measuredLabel: String? {
            [.measured, .probed, .playlist].contains(basis) && tier != .unknown ? tier.label : nil
        }
    }

    /// A move that landed on this copy: its notice waits for the picture.
    struct Landing {
        let text: String
        let switched: SmartPlaybackCenter.Switched?
        let decided: Date?
    }
    var landing: Landing?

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
        var timings: String? = nil
        /// The standby's play address is resolved and fresh: a move plays it at once (热备已预连).
        var standbyReady = false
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
    /// A ranking found nothing: the same list isn't ranked again for a while (`SmartNoStandbyBackoff`).
    private var noStandbyBackoff = SmartNoStandbyBackoff()
    /// What is known of each name-only copy, for the list the viewer may pick from ("实测 4K · 2023").
    private var lastNotes: [String: String] = [:]
    /// Moves to the hot standby before the buffer runs out (`SmartPreStall`).
    private var preStall = SmartPreStall()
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
        // The file's own name, then the line's name unless that line already showed less (on any title).
        var evidence = SmartTierGuess.Evidence()
        evidence.episodeName = channel.historyContext?.episodeName
        let line = channel.historyContext?.episodeFlag
        evidence.lineName = line
        if let sourceKey { evidence.lineHistory = SmartMeasuredTiers.shared.lineTier(source: sourceKey, line: line) }
        let resolved = SmartTierGuess.resolve(evidence)
        if resolved.tier != .unknown { return resolved }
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
        if let scope = SmartPlaybackCenter.titleKey(channel) { center.beginTimeline(scope: scope + "\u{1F}" + (channel.historyContext?.episodeID ?? "")) }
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
        if let landing {
            // The move's one notice, now that its picture shows: the tier only once measured.
            var switched = landing.switched
            if shownTier != .unknown { switched?.tier = shownTier.label }
            center.switching = nil
            // "已切换到 夸克 · 4K", two seconds, then gone: nothing else stays over the picture.
            center.show(landing.text, undo: false, switched: switched, seconds: 2)
            let pause: Double? = landing.decided.map { Date().timeIntervalSince($0) }
            if let move = center.pendingMove {
                var parts: [String] = [move.from + " → " + move.to]
                if let pause { parts.append(L10n.text("Paused %@ s", String(format: "%.1f", pause))) }
                parts.append(move.trigger)
                center.timeline.append(.init(kind: .move, at: Date(), title: L10n.text("Switched at %@", Date().formatted(date: .omitted, time: .shortened)),
                                             detail: parts.joined(separator: " · ")))
                center.pendingMove = nil
            }
            if let decided = landing.decided {
                let total = Date().timeIntervalSince(decided)
                log("timing move total=\(Int(total * 1000))ms (decided to picture)")
                center.timings = [center.timings, String(format: "open→picture %.1fs", total)].compactMap { $0 }.joined(separator: " · ")
            }
        }
        if landing == nil, !center.timeline.contains(where: { $0.kind == .start }) {
            let name = SmartSourceLabel.split(channel.historyContext?.sourceName ?? "-").name
            var parts: [String] = [name]
            let tier = currentGuess.tier
            if tier != .unknown { parts.append(currentGuess.basis == .measured ? L10n.text("Measured %@", tier.label) : tier.label) }
            if seconds.isFinite { parts.append(L10n.text("Starts in %@ s", String(format: "%.1f", seconds))) }
            center.timeline.append(.init(kind: .start, at: Date(), title: L10n.text("Started"), detail: parts.joined(separator: " · ")))
        }
        // 热备: the standby is looked for from the first picture, not after 30 s of stable playback.
        if !backgroundStarted {
            backgroundStarted = true
            prepareStandby(because: "first picture")
        }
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
            if landing != nil { center.confirmTier(decoded.tier.label) }
        }
        if let size = presentation, size.height > 0, size.width > 0 {
            let tier = SmartQuality.Tier(width: Int(size.width), height: Int(size.height))
            if tier > shownTier {
                shownTier = tier
                log("picture size=\(Int(size.width))x\(Int(size.height)) tier=\(tier.label)")
                remember(width: Int(size.width), height: Int(size.height))
                if landing != nil { center.confirmTier(tier.label) }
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
        // 卡前切: the buffer running out while the download can't keep up moves to a hot standby before the stall.
        if decision == .stay, started, !stalled, playing, now > seekGraceUntil, SmartSourceSettings.autoSwitch(),
           preStall.tick(ahead: ahead, received: received, required: required) {
            let floor = SmartQualityFloor.floor(playing: currentGuess.tier, lock: lock.tier)
            var counted = state
            if let hot = standby, SmartQualityFloor.allows(hot.tier, floor: floor), store.switchingSource == nil,
               case .switchNow = counted.policy.simulate(.slowDownload) {
                state = counted
                preStall.reset()
                log("preStall ahead=\(Int(ahead ?? -1))s received=\(Int((received ?? 0) * 8 / 1000))kbps needed=\(Int((required ?? 0) * 8 / 1000))kbps -> \(hot.candidate.site.key)")
                move(for: .slowDownload, quiet: true)
                return
            }
        }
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
    private func rank(wide: Bool, urgent: Bool = false) async {
        if let ranking {
            await ranking.value
            if rankedLock == lock && (rankedWide || !wide) { return }
        }
        let id = UUID()
        rankingID = id
        let task = Task { [weak self] in
            guard let self else { return }
            await self.gatherAndRank(wide: wide, urgent: urgent)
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
        // A move waits on this one: searched and probed fast (`SmartCandidateSearchPlan.urgent`).
        if standby == nil { await rank(wide: false, urgent: true) }
    }

    private func gatherAndRank(wide: Bool, urgent: Bool = false, widened: Bool = false) async {
        guard let context = channel.historyContext, let config = store.subscription, let catalog = store.catalog(for: channel),
              let title = SmartPlaybackCenter.titleKey(channel) else { log("rank skipped: no title"); return }
        let lockNow = lock
        let began = Date()
        var phases: [String] = []
        func phase(_ name: String, since: Date) {
            let ms = Int(Date().timeIntervalSince(since) * 1000)
            phases.append(String(format: "%@ %.1fs", name, Double(ms) / 1000))
            log("timing \(name) ms=\(ms)")
        }
        log("rank begin wide=\(wide) lock=\(lockNow.rawValue) urgent=\(urgent)")
        // By the work, not only its name: a remake or a same-named title is another entry.
        let titleKey = title + "#" + (catalog.video.doubanID?.smartNonEmpty ?? context.year ?? "")
        // A ranking that just found nothing isn't repeated for 30 s on the same list (diag5: one a second per test press).
        if !wide, let cached = center.candidates[titleKey], !noStandbyBackoff.mayRank(candidates: cached.list.count, now: Date()) {
            log("rank skipped: nothing found \(Int(SmartNoStandbyBackoff.pause))s ago, same \(cached.list.count) candidates")
            return
        }
        var list: [SourceTitleMatch.Candidate]
        if let cached = center.candidates[titleKey], Date().timeIntervalSince(cached.at) < SmartPlaybackCenter.candidateLifetime,
           cached.wide || !wide {
            list = cached.list
            log("rank candidates cached=\(list.count)")
        } else {
            let plan: SmartCandidateSearchPlan = wide ? .requested : (urgent ? .urgent : .background)
            let searchBegan = Date()
            let outcome = await SmartCandidateSearch.run(store, name: context.videoName, year: context.year,
                                                         playing: context.sourceKey, plan: plan)
            phase("search", since: searchBegan)
            list = outcome.matches
            // A search cut short isn't kept: the next one asks the sources again.
            guard !Task.isCancelled else { log("rank cancelled during search"); return }
            // A fast search cut short isn't the whole picture: kept, but not as wide, so a later ranking may widen.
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
        // The title's year: the one it was opened with, its detail page's, else the one year its other copies all give
        // (a drive file "欢迎来龙餐馆(臻彩)" names none).
        var wantedYear: String? = context.year?.smartNonEmpty ?? catalog.video.year?.smartNonEmpty
        let myName = SmartTitleMatch.normalize(context.videoName)
        func inferYear() {
            guard context.year?.smartNonEmpty == nil, catalog.video.year?.smartNonEmpty == nil else { return }
            let years: [String?] = list.filter { SmartTitleMatch.normalize($0.video.name) == myName }.map { $0.video.year }
            if let year = SmartYearInference.single(years), year != wantedYear {
                wantedYear = year
                log("year inferred=\(year) from \(years.compactMap { $0 }.count) copies")
            }
        }
        inferYear()
        // A film's length here, to tell same-named films apart when no year does (`SmartDuration`).
        let playingLength: Double? = {
            guard let seconds = session?.duration, seconds.isFinite, seconds > 0 else { return nil }
            return seconds
        }()
        let scorer = SmartSourceStore.shared
        // Whether a copy is surely this title, and the bucket it fell in when not (`SmartEligibility`).
        func eligibility(_ c: SourceTitleMatch.Candidate) -> (level: SmartMatchLevel, bucket: SmartEligibility.Bucket) {
            let year: SmartEligibility.YearFit
            let fit: SourceTitleMatch.Year = c.year == .unknown && wantedYear != nil ? Self.yearFit(c.video.year, wanted: wantedYear) : c.year
            switch fit {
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
                    // Dated variety episodes by date and part, numbered ones by number (`SmartEpisodeMatch`).
                    holds = SmartEpisodeMatch.holds(currentName, in: names)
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
        for c in list where c.site.key != context.sourceKey && !skip.contains(c.id) && usable(c) && !center.detailUnreadable(c.id) {
            if eligibility(c).bucket == .needsEpisodes { unread.append(c) }
        }
        if !unread.isEmpty {
            var scores: [String: Double] = [:]
            for c in unread { scores[c.id] = scorer.score(SmartSourceStore.key(c.site, origin: origin)).total }
            let sorted: [SourceTitleMatch.Candidate] = unread.sorted { (scores[$0.id] ?? 0) > (scores[$1.id] ?? 0) }
            let reading: [SourceTitleMatch.Candidate] = Array(sorted.prefix(wide ? Self.detailReadsWide : Self.detailReads))
            var jobs: [DetailJob] = []
            for c in reading {
                let client = CatalogClient(site: c.site, origin: origin, jarURL: jarURL).applying(config)
                jobs.append(DetailJob(id: c.id, client: client, videoID: c.video.id))
            }
            let detailsBegan = Date()
            let read: [String: Video] = await Self.readDetails(jobs, urgent: urgent)
            guard !Task.isCancelled else { log("rank cancelled during details"); return }
            phase("details", since: detailsBegan)
            var replaced = 0, noEpisodes = 0
            for c in reading {
                guard let video = read[c.id], !video.episodes.isEmpty else {
                    if read[c.id] != nil { noEpisodes += 1 }
                    center.markDetailUnreadable(c.id); continue
                }
                guard let index = list.firstIndex(where: { $0.id == c.id }) else { continue }
                let year: SourceTitleMatch.Year = c.year == .unknown ? Self.yearFit(video.year, wanted: wantedYear) : c.year
                list[index] = SourceTitleMatch.Candidate(site: c.site, video: video, laterSeason: c.laterSeason, year: year, position: c.position)
                replaced += 1
            }
            log("rank details read=\(replaced) of=\(reading.count) unread=\(unread.count) noEpisodes=\(noEpisodes) failed=\(reading.count - replaced - noEpisodes)")
            inferYear()
            if replaced > 0, let cached = center.candidates[titleKey] {
                center.candidates[titleKey] = SmartPlaybackCenter.CandidateList(at: cached.at, list: list, wide: cached.wide)
            }
        }
        var scored: [(SourceTitleMatch.Candidate, SmartCandidate)] = []
        var nameOnly: [SourceTitleMatch.Candidate] = []
        var buckets: [SmartEligibility.Bucket: Int] = [:]
        var measuredIDs = Set<String>()
        var drives = 0, sameSource = 0, leftCount = 0, unavailableCount = 0
        var provisional: [(SourceTitleMatch.Candidate, SmartCandidate)] = []
        var nameHints: [String: SmartQuality.Tier] = [:]
        for c in list {
            if c.site.key == context.sourceKey { sameSource += 1; continue }
            if skip.contains(c.id) { leftCount += 1; continue }
            // Drives stand by too (round 5): their 4K originals are often the only copy as sharp as what plays. One that
            // needs a sign-in fails its probe and isn't kept.
            if isDrive(c) { drives += 1 }
            let match = eligibility(c)
            buckets[match.bucket, default: 0] += 1
            guard match.level != .none else { continue }
            let key = SmartSourceStore.key(c.site, origin: origin)
            let record = scorer.record(key)
            // Dead, signed out, or taken out of automatic moves by the viewer (Source Scores).
            if scorer.isDead(key) || record.needsLogin || SmartSourceExclusions.isExcluded(key) { unavailableCount += 1; continue }
            var names: [String] = [c.video.name, c.video.remarks]
            for flag in Self.flags(of: c.video) { names.append(flag) }
            // What this source really showed for the title beats every name (超级无敌4k that plays 720P).
            let measured: SmartQuality.Tier? = SmartMeasuredTiers.shared.tier(source: key, title: title)
            if measured != nil { measuredIDs.insert(c.id) }
            // Before a probe: what this source showed for this title, else names. Never its record on other titles.
            let guess = SmartTierGuess.resolve(measured: measured, names: names)
            let hint = SmartQuality(tier: guess.tier)
            let item = SmartCandidate(id: c.id, match: match.level, score: scorer.score(key, hint: hint), hint: hint, isDrive: isDrive(c))
            if item.match.automatic { scored.append((c, item)) } else {
                nameOnly.append(c)
                // A film with no year: probed with the sure copies, and kept when its length is the playing one's.
                if myCount <= 1, playingLength != nil, [SmartEligibility.Bucket.filmNoYear, .needsEpisodes].contains(match.bucket), provisional.count < Self.provisionalFilms {
                    provisional.append((c, item))
                }
            }
            nameHints[c.id] = guess.tier
        }
        uncertain = nameOnly
        log("rank buckets \(SmartEligibility.summary(buckets)) playing=\(sameSource) left=\(leftCount) drives=\(drives) unavailable=\(unavailableCount)")
        let ordered: [(SourceTitleMatch.Candidate, SmartCandidate)] = scored.sorted { $0.1.score > $1.1.score }
            + provisional.sorted { $0.1.score > $1.1.score }
        var probes: [String: SmartProbe.Result] = [:]
        var probedEpisodes: [String: Episode] = [:]
        var headers: [String: [String: String]] = [:]
        var prepareds: [String: SmartPreparedCopy] = [:]
        let probesBegan = Date()
        var answered = Set<String>()
        var asked = Set<String>()
        // On cellular the playlists are read, but no segment is downloaded to time a source.
        let measure = SmartSourceStore.shared.network != .cellular
        let wantedTier: SmartQuality.Tier? = lockNow.tier
        var wave = 0
        // A few at a time, best first, until one answers (and, under a lock, one in the locked tier answers).
        // A move waiting on it: one wide wave, shorter timeouts (a second only when nothing answered).
        let width = urgent ? Self.urgentProbeWidth : Self.probeWidth
        let waves = urgent ? 2 : Self.probeWaves
        while wave < waves {
            var jobs: [ProbeJob] = []
            for (c, _) in ordered where !asked.contains(c.id) && jobs.count < width {
                asked.insert(c.id)
                let client = CatalogClient(site: c.site, origin: origin, jarURL: jarURL).applying(config)
                jobs.append(ProbeJob(id: c.id, key: c.site.key, client: client, video: c.video, urgent: urgent))
            }
            if jobs.isEmpty { break }
            wave += 1
            let reports: [ProbeReport] = await Self.probe(jobs, current: currentEpisode, playing: playingEpisodes, measure: measure)
            guard !Task.isCancelled else { log("rank cancelled during probes"); return }
            for report in reports {
                log("probe \(report.key) \(report.note)")
                if let result = report.result {
                    probes[report.id] = result; headers[report.id] = report.headers; answered.insert(report.id)
                    if let episode = report.episode { probedEpisodes[report.id] = episode }
                    if let prepared = report.prepared { prepareds[report.id] = prepared }
                }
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
        if !asked.isEmpty { phase("probe", since: probesBegan) }
        // The films that matched by name only: the same length as the one playing makes them sure (`SmartDuration`).
        for (c, base) in provisional {
            guard let probe = probes[c.id] else { continue }
            let agree = SmartDuration.agree(probe.duration, playingLength)
            log("length \(c.site.key) \(probe.duration.map { String(Int($0)) } ?? "?")s vs \(playingLength.map { String(Int($0)) } ?? "?")s agree=\(agree.map { String($0) } ?? "unknown")")
            guard agree == true else { continue }
            var item = base
            item.match = .nameYear
            scored.append((c, item))
            nameOnly.removeAll { $0.id == c.id }
        }
        uncertain = nameOnly
        lastNotes = Self.notes(nameOnly, hints: nameHints, probes: probes, year: wantedYear)
        // Each answered copy's tier from what is known about that very copy (`SmartTierGuess.Evidence`): the player's
        // picture on its line, the stream's own bytes or master, the file's name, then the line's name unless that line
        // showed less before. A copy that is the very file playing (a drive share two sources list) is what plays.
        let playingGuess = currentGuess
        var bases: [String: SmartTierGuess.Basis] = [:]
        var smart: [SmartCandidate] = []
        for (c, base) in scored {
            var item = base
            if let probe = probes[c.id] {
                let key = SmartSourceStore.key(c.site, origin: origin)
                let episode = probedEpisodes[c.id]
                var evidence = SmartTierGuess.Evidence()
                if let flag = episode?.flag {
                    evidence.measuredLine = SmartMeasuredTiers.shared.tier(source: key, title: title, line: flag, exactLine: true)
                }
                evidence.probed = probe.best?.tier
                evidence.probedFromPlaylist = !probe.variants.isEmpty
                evidence.episodeName = episode?.name
                evidence.measuredTitle = SmartMeasuredTiers.shared.tier(source: key, title: title)
                evidence.lineName = episode?.flag
                evidence.lineHistory = SmartMeasuredTiers.shared.lineTier(source: key, line: episode?.flag)
                evidence.titleNames = [c.video.name, c.video.remarks]
                var guess = SmartTierGuess.resolve(evidence)
                if let episode, Self.sameFile(episode.name, currentName), playingGuess.basis == .measured {
                    guess = playingGuess
                    log("probe \(c.site.key) is the file playing: tier=\(guess.tier.label)")
                }
                bases[c.id] = guess.basis
                item.variants = guess.basis == .playlist ? probe.variants : []
                item.hint = guess.tier == .unknown ? nil : SmartQuality(tier: guess.tier)
                log("tier \(c.site.key) \(guess.tier == .unknown ? "?" : guess.tier.label) basis=\(guess.basis) line=\(episode?.flag ?? "-")")
                item.measuredSpeed = probe.speed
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
        center.lastCounts = (list.count, scored.count)
        log("rank end candidates=\(list.count) automatic=\(scored.count) nameOnly=\(nameOnly.count) drives=\(drives) asked=\(asked.count) probed=\(answered.count) tiers=\(Self.tierSummary(smart)) lockUnavailable=\(result.lockUnavailable)")
        // Only a probed copy stands by: one that answered nothing yet may not play either.
        guard !Task.isCancelled, isCurrent else { return }
        var chosen: [Standby] = []
        let now = Date()
        // 画质铁律: a standby is at least as sharp as what plays (or the lock), and its tier is known.
        let floor = SmartQualityFloor.floor(playing: currentGuess.tier, lock: lockNow.tier)
        var belowFloor = 0
        for pick in result.ranked where answered.contains(pick.candidate.id) {
            guard let match = scored.first(where: { $0.0.id == pick.candidate.id }) else { continue }
            let standby = Standby(candidate: match.0, pick: pick, probe: probes[match.0.id], at: now,
                                  episode: probedEpisodes[match.0.id], prepared: prepareds[match.0.id], basis: bases[match.0.id] ?? .none)
            guard SmartQualityFloor.allows(standby.tier, floor: floor) else {
                belowFloor += 1
                log("standby skips \(match.0.site.key) tier=\(standby.tier == .unknown ? "?" : standby.tier.label): below \(floor?.label ?? "-")")
                continue
            }
            chosen.append(standby)
        }
        phases.insert(String(format: "rank %.1fs", Date().timeIntervalSince(began)), at: 0)
        center.timings = phases.joined(separator: " · ")
        log("timing rank total ms=\(Int(Date().timeIntervalSince(began) * 1000)) \(phases.joined(separator: ", "))")
        guard let first = chosen.first else {
            let why: String
            if scored.isEmpty { why = "no automatic match" } else if answered.isEmpty { why = "no candidate answered a probe (asked \(asked.count))" } else if belowFloor > 0 { why = "\(belowFloor) below the playing tier" } else { why = "none ranked" }
            log("standby none: \(why)")
            center.standbyNote = scored.isEmpty || belowFloor > 0 ? L10n.text("No standby as sharp") : L10n.text("No standby answered")
            standbys = []; SmartStitch.shared.clear()
            // The cached (or fast) list gave nothing: ask more sources once for this title, rather than re-ranking the
            // same few copies on every stall.
            if !wide, !widened, !center.widenedTitles.contains(titleKey) {
                center.widenedTitles.insert(titleKey)
                log("standby none: widening the search")
                await gatherAndRank(wide: true, urgent: urgent, widened: true)
                return
            }
            if standbys.isEmpty { noStandbyBackoff.failed(candidates: list.count, at: Date()) }
            return
        }
        noStandbyBackoff.clear()
        center.standbyNote = nil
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
    /// Films matched by name only that are probed for their length (`SmartDuration`) with each ranking.
    nonisolated static let provisionalFilms = 4
    nonisolated static let detailReads = 8
    nonisolated static let detailReadsWide = 12
    nonisolated static let urgentProbeWidth = 6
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
        var urgent = false
    }

    struct ProbeReport: Sendable {
        let id: String
        let key: String
        let result: SmartProbe.Result?
        let headers: [String: String]
        let note: String
        var episode: Episode? = nil
        var prepared: SmartPreparedCopy? = nil
    }

    /// The same file on two sources (a drive share both list): the same long file name, with a size or an extension.
    nonisolated static func sameFile(_ a: String, _ b: String) -> Bool {
        let x = a.trimmingCharacters(in: .whitespaces), y = b.trimmingCharacters(in: .whitespaces)
        guard x == y, x.count >= 8 else { return false }
        return x.range(of: #"\[\s*\d+(\.\d+)?\s*[GMT]B\s*\]"#, options: .regularExpression) != nil
            || x.split(separator: ".").count >= 4
    }

    /// The episode playing on another copy, only when sure (`SmartEpisodeMatch`); the first for a title with nothing
    /// playing.
    nonisolated static func sureEpisode(for current: Episode?, among playing: [Episode], in episodes: [Episode]) -> Episode? {
        guard let current else { return episodes.first }
        let index = SmartEpisodeMatch.index(current: SmartEpisodeMap.Item(name: current.name, flag: current.flag),
                                            playing: playing.map { SmartEpisodeMap.Item(name: $0.name, flag: $0.flag) },
                                            theirs: episodes.map { SmartEpisodeMap.Item(name: $0.name, flag: $0.flag) })
        return index.map { episodes[$0] }
    }

    nonisolated private static func readDetails(_ jobs: [DetailJob], urgent: Bool = false) async -> [String: Video] {
        var found: [String: Video] = [:]
        await withTaskGroup(of: (String, Video?).self) { group in
            var next = 0
            func add() {
                guard next < jobs.count else { return }
                let job = jobs[next]
                next += 1
                group.addTask {
                    // The viewer's own calls go first (`SmartPluginGate`); a move waiting gets more slots and less time.
                    let video: Video? = await SmartPlayback.withDeadline(urgent ? 5 : 12) {
                        try await SmartPluginGate.shared.run(urgent: urgent) {
                            try await SmartPlayback.retryingBusy { try await job.client.detail(job.videoID) }
                        }
                    }
                    return (job.id, video)
                }
            }
            for _ in 0..<min(urgent ? 4 : 2, jobs.count) { add() }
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
        let gate = SmartPluginGate.shared
        if video.episodes.isEmpty {
            do { video = try await gate.run(urgent: job.urgent) { try await retryingBusy { try await job.client.detail(job.video.id) } } }
            catch { return failed("detail: " + describe(error)) }
        }
        // Only an episode surely the one playing: a dated variety episode by date and part, never by place in a list
        // that numbers differently (diag4: "20261210下" went to "14-第08期（下）").
        guard let episode = sureEpisode(for: current, among: playing, in: video.episodes) else {
            return failed("no sure episode among \(video.episodes.count)")
        }
        let played: Channel
        do { played = try await gate.run(urgent: job.urgent) { try await retryingBusy { try await job.client.playback(episode) } } }
        catch { return failed("play \(episode.name): " + describe(error)) }
        let outcome: SmartProbe.Outcome = await SmartProbe.shared.outcome(played.url, headers: played.headers, measureSpeed: measure,
                                                                          timeout: job.urgent ? 4 : probeTimeout)
        guard let result = outcome.result else {
            let why: String = outcome.failure?.description ?? "no answer"
            let host: String = played.url.host() ?? "-"
            return failed("stream: \(why) host=\(host)")
        }
        let tier: String = result.best?.tier.label ?? "?"
        let speed: String = result.speed.map { String(format: "%.1fMbps", $0 / 1_000_000) } ?? "-"
        let picture: String = result.picture.map { "\($0.width)x\($0.height)" } ?? "-"
        let duration: String = result.duration.map { String(Int($0)) + "s" } ?? "-"
        return ProbeReport(id: job.id, key: job.key, result: result, headers: played.headers,
                           note: "ok tier=\(tier) picture=\(picture) speed=\(speed) length=\(duration) episode=\(episode.name) line=\(episode.flag)", episode: episode,
                           prepared: SmartPreparedCopy(video: video, episode: episode, channel: played, at: Date()))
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

    /// "实测 4K · 2023" per copy: the picture a probe or a measurement showed (else its name's), and its year.
    private static func notes(_ list: [SourceTitleMatch.Candidate], hints: [String: SmartQuality.Tier],
                              probes: [String: SmartProbe.Result], year: String?) -> [String: String] {
        var notes: [String: String] = [:]
        for c in list {
            var parts: [String] = []
            if let probed = probes[c.id]?.best?.tier, probed != .unknown {
                parts.append(L10n.text("Measured %@", probed.label))
            } else if let named = hints[c.id], named != .unknown {
                parts.append(L10n.text("Named %@", named.label))
            }
            if let text = c.video.year, let range = text.range(of: #"(19|20)\d{2}"#, options: .regularExpression) { parts.append(String(text[range])) }
            if !c.video.remarks.isEmpty { parts.append(c.video.remarks) }
            if !parts.isEmpty { notes[c.id] = parts.joined(separator: " · ") }
        }
        return notes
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
        guard !uncertain.isEmpty else {
            log("chooser: no uncertain candidates")
            // Never silent: the viewer pressed or waited for something.
            center.show(L10n.text("No other source has this one."), undo: false)
            return
        }
        center.offer(uncertain, prompt: L10n.text("Not sure these are the same title. Choose one?"), notes: lastNotes)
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
                                    rejectedAt: center.recentMoves.rejectedAt(title: title, source: source), now: Date(),
                                    lock: lock.tier)
    }

    /// The first standby a move of `kind` may go to, else why none. A stall stays rather than going lower or to a copy
    /// of unknown tier; a failure tries same-or-higher first, then unknown, then lower (`SmartMoveGuard.failureOrder`).
    private func pickForMove(_ kind: SmartMoveGuard.Kind) -> (Standby?, SmartNoOp?) {
        let playing = currentGuess.tier
        var last: SmartNoOp?
        var order: [Standby] = standbys
        if kind == .failure {
            let indices = SmartMoveGuard.failureOrder(standbys.map(\.tier), playing: playing, lock: lock.tier)
            order = indices.map { standbys[$0] }
        }
        for candidate in order {
            if let why = block(kind, to: candidate, playing: playing) {
                log("move skips \(candidate.candidate.site.key) tier=\(candidate.tier.label): \(why.rawValue) playing=\(playing.label)")
                last = why
                continue
            }
            return (candidate, nil)
        }
        return (nil, last ?? .noStandby)
    }

    private func move(for reason: SmartSwitchPolicy.Reason, quiet: Bool = false) {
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
        let decided = Date()
        log("move \(reason.rawValue) decided at=\(Int(captured)) standby=\(standby?.candidate.site.key ?? "-")")
        Task { [weak self] in
            guard let self else { return }
            defer { self.moveGate.end() }
            await self.ensureFreshStandby()
            guard self.isCurrent else { self.notSwitched(.notCurrent); return }
            let kind: SmartMoveGuard.Kind = reason == .failed ? .failure : .stall
            let (target, refusal) = self.pickForMove(kind)
            guard let standby = target else {
                self.notSwitched(refusal ?? .noStandby)
                // A pre-stall move just doesn't happen; a stall or failure the viewer sees gets the list (or a toast).
                if !quiet { self.offerUncertain() }
                return
            }
            let why: String
            switch reason {
            case .failed: why = L10n.text("didn't play")
            case .stalls, .longStall: why = L10n.text("kept stalling")
            case .slowDownload: why = L10n.text("was too slow")
            }
            self.log("timing decide-to-switch ms=\(Int(Date().timeIntervalSince(decided) * 1000))")
            if !self.switchTo(standby, reason: why, captured: captured, why: quiet ? "preStall" : reason.rawValue, decided: decided, quiet: quiet) { self.notSwitched(.switching) }
        }
    }

    /// Plays the standby from the moment playing when the move was decided (`captured`, `SmartResumePoint`). False when
    /// nothing started.
    @discardableResult
    private func switchTo(_ standby: Standby, reason: String?, captured: Double?, why: String, decided: Date = Date(), quiet: Bool = false) -> Bool {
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
        // The waiting card says where it goes; one notice with Undo once the picture shows (tier only when measured).
        center.beginHandoff(root: root, to: standby.candidate, text: text, tier: standby.measuredLabel, resume: mapped, decided: decided)
        let trigger: String
        switch why {
        case "preStall": trigger = L10n.text("Before the stall")
        case SmartSwitchPolicy.Reason.failed.rawValue: trigger = L10n.text("Failed")
        case SmartSwitchPolicy.Reason.stalls.rawValue, SmartSwitchPolicy.Reason.longStall.rawValue: trigger = L10n.text("Stalled")
        case SmartSwitchPolicy.Reason.slowDownload.rawValue: trigger = L10n.text("Too slow")
        default: trigger = L10n.text("Sharper")
        }
        center.pendingMove = (SmartSourceLabel.split(catalog.client.site.name).name, SmartSourceLabel.split(standby.candidate.site.name).name, trigger)
        // 卡前切: no waiting card over a picture that is still playing; the small notice comes once the new one shows.
        if quiet { center.switching = nil }
        // The hot standby's play address, resolved by its probe, while still fresh: played at once, no plugin call.
        let prepared: SmartPreparedCopy? = standby.prepared.flatMap { SmartStandbyAge.isStale(preparedAt: $0.at, now: Date()) ? nil : $0 }
        log("switch path=\(prepared != nil ? "prepared" : "resolve")")
        self.standby = nil
        SmartStitch.shared.clear()
        // Exactly the episode its probe resolved, from the same moment (a sure match, `SmartEpisodeMatch`).
        let wanted = standby.episode
        let current = context(catalog)
        store.switchSource(to: standby.candidate, from: channel, position: mapped, keepsPosition: true, prepared: prepared,
                           choose: { episodes in
                               if let wanted, let hit = episodes.first(where: { $0.id == wanted.id })
                                   ?? episodes.first(where: { $0.name == wanted.name && $0.flag == wanted.flag }) { return hit }
                               return SmartPlayback.sureEpisode(for: current.episode, among: current.playing, in: episodes)
                           },
                           failed: { [weak session = self.session] message in
            SmartPlaybackCenter.shared.log("switch failed: \(message)")
            SmartPlaybackCenter.shared.cancelHandoff()
            session?.lineSwitchFailed(message)
        })
        return true
    }

    private func context(_ catalog: PlaybackCatalog) -> (episode: Episode?, playing: [Episode]) {
        (channel.historyContext?.episode(in: catalog.video.episodes), catalog.video.episodes)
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
        let resume: Double? = position > 1 ? max(0, position - 3) : nil
        center.beginHandoff(root: root, to: candidate, text: L10n.text("Switched to %@ %@.", candidate.site.name, ""), resume: resume)
        store.switchSource(to: candidate, from: channel, position: resume, failed: { [weak session = self.session] message in
            SmartPlaybackCenter.shared.cancelHandoff()
            session?.lineSwitchFailed(message)
        })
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
        center.beginHandoff(root: root, to: previous, text: L10n.text("Back to %@.", previous.site.name),
                            resume: session.position > 1 ? session.position : nil)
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
            self.center.beginHandoff(root: self.root, to: pick.candidate, text: text, resume: nil)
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
                        lock: lock, switches: state.policy.switches, stableSeconds: stableSeconds, ranking: ranking != nil,
                        timings: center.timings,
                        standbyReady: standby.map { hot in hot.prepared.map { !SmartStandbyAge.isStale(preparedAt: $0.at, now: Date()) } ?? false } ?? false)
    }
}

extension String {
    fileprivate var smartNonEmpty: String? { trimmingCharacters(in: .whitespaces).isEmpty ? nil : self }
}

/// The move just made, with Undo (8 seconds), over the picture: one compact line, "Switched to [盘] 虎斑 · 4K", the
/// tier only once measured ("checking quality" until the picture is decoded, then corrected in place).
struct SmartSwitchNoticeView: View {
    let session: PlaybackSession
    private var center: SmartPlaybackCenter { .shared }

    var body: some View {
        if let notice = center.notice, center.switching == nil {
            HStack(spacing: 10) {
                Image(systemName: notice.switched == nil ? "sparkles" : "arrow.triangle.2.circlepath")
                    .font(.footnote.weight(.semibold))
                if let switched = notice.switched {
                    SmartSwitchedLabel(switched: switched)
                } else {
                    Text(notice.text).lineLimit(2)
                }
                if notice.canUndo, center.engine?.canUndo == true {
                    Button(L10n.text("Undo")) { center.engine?.undo() }
                        .foregroundStyle(Brand.accent)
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
            .animation(.easeOut(duration: 0.2), value: notice.switched)
            .accessibilityIdentifier("player.smartNotice")
        }
    }
}

/// "Switched to [盘] 虎斑 · 4K": the source's tag as a small badge, its name, and the tier only when measured.
struct SmartSwitchedLabel: View {
    let switched: SmartPlaybackCenter.Switched

    var body: some View {
        let parts: [String] = L10n.text("Switched to %@", "\u{1}").components(separatedBy: "\u{1}")
        let before: String = parts.first?.trimmingCharacters(in: .whitespaces) ?? ""
        let after: String = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        HStack(spacing: 5) {
            if !before.isEmpty { Text(before) }
            if let badge = switched.badge { SmartSourceBadge(text: badge) }
            Text(switched.name).lineLimit(1)
            if !after.isEmpty { Text(after) }
            Text("·").opacity(0.6)
            if let tier = switched.tier {
                Text(tier)
            } else {
                Text(L10n.text("Checking quality…")).fontWeight(.regular).opacity(0.75)
            }
        }
    }
}

/// The player's Quality menu: one tier for the title across every source (Automatic lets smart source choose).
struct SmartQualityItems: View {
    let channel: Channel
    @State private var choice: QualityChoice = .automatic
    @AppStorage(SmartSourceSettings.debugKey) private var testMode = false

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
            // 智能选源 in the player's menu: its test panel (under the picture on the watch page).
            Toggle(isOn: $testMode) { Label(L10n.text("Smart Source Test Mode"), menuIcon: "wand.and.stars") }
                .accessibilityIdentifier("player.smartTestMode")
        }
    }
}
#endif
