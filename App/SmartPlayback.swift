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
    @ObservationIgnored private var noticeTask: Task<Void, Never>?
    /// What a move away from a source keeps for the copy it lands on: the switch count and the way back, by episode.
    @ObservationIgnored var episodes: [String: SmartPlayback.EpisodeState] = [:]

    func attach(store: Store, session: PlaybackSession, channel: Channel) {
        engine?.detach()
        guard SmartSourceSettings.enabled(), channel.historyContext != nil, store.catalog(for: channel) != nil else { engine = nil; return }
        let next = SmartPlayback(store: store, session: session, channel: channel)
        engine = next
        next.start()
    }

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
}

@MainActor final class SmartPlayback {
    struct EpisodeState {
        var policy = SmartSwitchPolicy()
        /// Sources already left this episode (`SourceTitleMatch.Candidate.id`): not gone back to automatically.
        var left: Set<String> = []
        /// The copy left by the last automatic move, for Undo.
        var previous: SourceTitleMatch.Candidate?
        var upgraded = false
    }

    struct Standby {
        let candidate: SourceTitleMatch.Candidate
        let pick: SmartPick
        let media: SmartHLS.Media?
        let at: Date
    }

    let store: Store
    weak var session: PlaybackSession?
    let channel: Channel
    let episodeKey: String
    let sourceKey: String?
    private var candidates: [SourceTitleMatch.Candidate] = []
    private var standby: Standby?
    private var currentProbe: SmartProbe.Result?
    private var finding: Task<Void, Never>?
    private var startedAt = Date()
    private var stalled = false
    private var started = false
    private var detached = false
    private var lastSpeed: Double?

    init(store: Store, session: PlaybackSession, channel: Channel) {
        self.store = store; self.session = session; self.channel = channel
        let context = channel.historyContext
        let number = context.flatMap { SmartEpisode.episode($0.episodeName) }.map(String.init) ?? context?.episodeName ?? ""
        episodeKey = SmartTitleMatch.normalize(context?.videoName ?? channel.name) + "#" + number
        sourceKey = store.catalog(for: channel).map { SmartSourceStore.key($0.client.site, origin: $0.client.origin) }
    }

    var center: SmartPlaybackCenter { .shared }
    var state: EpisodeState {
        get { center.episodes[episodeKey] ?? EpisodeState() }
        set { center.episodes[episodeKey] = newValue }
    }
    var lock: QualityChoice { channel.skipScope.map { SmartQualityLock.choice(for: $0) } ?? .automatic }

    func start() {
        startedAt = Date()
        var current = state
        current.policy.started(at: startedAt)
        state = current
        // The playing copy's playlist: its real picture, its ads, and its segments for an exact resume elsewhere.
        let url = channel.url, headers = channel.headers, key = sourceKey
        Task { [weak self] in
            guard let result = await SmartProbe.shared.probe(url, headers: headers, measureSpeed: false) else { return }
            guard let self, !self.detached else { return }
            self.currentProbe = result
            if let key {
                if let best = result.best { SmartSourceStore.shared.measured(key: key, quality: best) }
                if result.media != nil { SmartSourceStore.shared.playlist(key: key, adBreaks: result.adBreaks) }
            }
            self.applyLock(self.lock)
        }
    }

    func detach() { detached = true; finding?.cancel() }

    // MARK: What playback reports

    /// Whether the session still plays this engine's channel (a live channel or a file after it has none).
    private var current: Bool { !detached && session?.playingChannel == channel }

    func pictureShown(after seconds: Double) {
        guard current, !started else { return }
        started = true
        if let sourceKey { SmartSourceStore.shared.started(key: sourceKey, seconds: seconds, failed: false) }
        // 先播后升, or a locked quality this copy doesn't have: look for a better copy now rather than in 30 s.
        if SmartSourceSettings.upgrades() || lock != .automatic { findStandby() }
    }

    /// Once a second from the player: whether it waits for data, and bytes per second arriving and needed.
    func tick(waiting: Bool, playing: Bool, received: Double?, required: Double?, presentation: CGSize?) {
        guard current, let sourceKey else { return }
        let now = Date()
        if let received, received > 0 { lastSpeed = received * 8 }
        let ratio = (received != nil && required != nil && required! > 0) ? received! / required! : nil
        if playing { SmartSourceStore.shared.played(key: sourceKey, seconds: 1, speedRatio: ratio, now: now) }
        if let size = presentation, size.height > 0, playing {
            let tier = SmartQuality.Tier(width: Int(size.width), height: Int(size.height))
            if tier != .unknown, tier > (currentProbe?.best?.tier ?? .unknown) || currentProbe?.best == nil {
                SmartSourceStore.shared.measured(key: sourceKey, quality: SmartQuality(tier: tier, bitrate: required.map { $0 * 8 }))
            }
        }
        var current = state
        var decision: SmartSwitchPolicy.Decision = .stay
        if waiting && started && !stalled {
            stalled = true
            SmartSourceStore.shared.stalled(key: sourceKey, now: now)
            decision = current.policy.stallBegan(at: now)
        } else if !waiting && stalled {
            stalled = false
            current.policy.stallEnded(at: now)
        }
        if decision == .stay, started {
            decision = current.policy.tick(at: now, throughput: received.map { $0 * 8 }, bitrate: required.map { $0 * 8 })
        }
        state = current
        switch decision {
        case .stay: break
        case .prepareStandby: findStandby()
        case .switchNow(let reason): move(for: reason)
        case .askUser: center.show(L10n.text("This source keeps stalling. Try Change Source."), undo: false)
        }
    }

    /// The source's own lines are used up after a failure: another source's copy, if smart switching is on. Returns the
    /// label the waiting screen shows, or nil to let the failure show.
    func fallback() -> String? {
        guard current, SmartSourceSettings.autoSwitch(), let sourceKey, let session else { return nil }
        if !started { SmartSourceStore.shared.started(key: sourceKey, seconds: nil, failed: true) }
        var current = state
        let decision = current.policy.failed()
        state = current
        guard case .switchNow = decision else { return nil }
        let position = session.position
        Task { [weak self, weak session] in
            guard let self else { return }
            if self.standby == nil { await self.gatherAndRank() }
            guard let standby = self.standby, !self.detached else {
                session?.lineSwitchFailed(L10n.text("No other source has this title."))
                return
            }
            self.switchTo(standby, position: position, reason: L10n.text("didn't play"), session: session)
        }
        return L10n.text("another source")
    }

    // MARK: Standby

    private func findStandby() {
        guard finding == nil, !detached else { return }
        finding = Task { [weak self] in
            guard let self else { return }
            await self.gatherAndRank()
            self.finding = nil
            self.considerUpgrade()
        }
    }

    /// The other sources' copies, ranked by their records and, for the best few, a probe of what they really serve.
    private func gatherAndRank() async {
        guard let context = channel.historyContext, let config = store.subscription, let catalog = store.catalog(for: channel) else { return }
        if candidates.isEmpty {
            let sources = PlayerSources()
            sources.start(store, name: context.videoName, year: context.year, playing: context.sourceKey)
            let deadline = Date().addingTimeInterval(25)
            while !sources.finished, Date() < deadline, !Task.isCancelled, !detached {
                try? await Task.sleep(for: .milliseconds(500))
                // Enough decisive matches: no need to wait for the slowest sources.
                if sources.matches.filter(\.decisive).count >= 6 { break }
            }
            sources.stop()
            candidates = sources.matches
        }
        let skip = state.left
        let playingEpisodes = catalog.video.episodes
        let currentEpisode = context.episode(in: playingEpisodes)
        let origin = config.origin
        func level(_ c: SourceTitleMatch.Candidate) -> SmartMatchLevel {
            if let mine = catalog.video.doubanID?.nilIfEmpty, let theirs = c.video.doubanID?.nilIfEmpty { return mine == theirs ? .identity : .none }
            guard c.laterSeason == nil || c.laterSeason == SmartTitleMatch.season(in: catalog.video.name) else { return .none }
            switch c.year {
            case .same: return .nameYear
            case .unknown:
                // No year on one side: the episode count has to agree instead.
                let theirs = c.video.episodes.isEmpty ? nil : Set(c.video.episodes.map(\.flag)).count
                return theirs == nil ? .nameOnly : .nameYear
            case .other: return .none
            }
        }
        // Their records first; the best four are probed.
        let scored = candidates.filter { !skip.contains($0.id) }.map { c -> (SourceTitleMatch.Candidate, SmartCandidate) in
            let key = SmartSourceStore.key(c.site, origin: origin)
            let hint = SmartQuality(tier: .init(hintRank: VideoQualityHint.rank(c.video.name + " " + c.video.remarks)))
            let record = SmartSourceStore.shared.record(key)
            return (c, SmartCandidate(id: c.id, match: level(c), score: SmartSourceStore.shared.score(key, hint: hint), hint: record.bestQuality ?? hint,
                                      unavailable: SmartSourceStore.shared.isDead(key) || record.needsLogin))
        }.filter { $0.1.match != .none && !$0.1.unavailable }
        let top = scored.sorted { $0.1.score > $1.1.score }.prefix(4)
        var resolved: [String: (SmartHLS.Media?, SmartProbe.Result?)] = [:]
        await withTaskGroup(of: (String, SmartProbe.Result?).self) { group in
            for (c, _) in top {
                let client = CatalogClient(site: c.site, origin: origin, jarURL: config.spiderURL).applying(config)
                group.addTask {
                    do {
                        var video = c.video
                        if video.episodes.isEmpty { video = try await client.detail(c.video.id) }
                        guard let episode = SourceSwitch.episode(for: currentEpisode, among: playingEpisodes, in: video.episodes) else { return (c.id, nil) }
                        let played = try await client.playback(episode)
                        return (c.id, await SmartProbe.shared.probe(played.url, headers: played.headers))
                    } catch { return (c.id, nil) }
                }
            }
            for await (id, result) in group { resolved[id] = (result?.media, result) }
        }
        guard !detached else { return }
        var smart: [SmartCandidate] = []
        for (c, base) in scored {
            var item = base
            if let probe = resolved[c.id]?.1 {
                item.variants = probe.variants
                item.measuredSpeed = probe.speed
                let key = SmartSourceStore.key(c.site, origin: origin)
                SmartSourceStore.shared.probed(key: key)
                if let best = probe.best { SmartSourceStore.shared.measured(key: key, quality: best) }
            } else if top.contains(where: { $0.0.id == c.id }) {
                // Probed and nothing came: not a standby now.
                item.unavailable = true
            }
            smart.append(item)
        }
        let result = SmartPicker.rank(smart, mode: SmartSourceSettings.mode(), choice: lock, bandwidth: lastSpeed)
        guard let pick = result.chosen, let candidate = scored.first(where: { $0.0.id == pick.candidate.id })?.0 else { standby = nil; return }
        standby = Standby(candidate: candidate, pick: pick, media: resolved[candidate.id]?.0, at: Date())
        // Phase 4: the same encode on the standby lets the local proxy fill a failed segment from it (`SmartStitch`).
        if let mine = currentProbe?.media, let theirs = resolved[candidate.id]?.1, let media = theirs.media {
            let paired = SmartStitch.shared.register(from: mine, base: currentProbe?.mediaBase, to: media, toBase: theirs.mediaBase)
            if paired > 0 { Diagnostics.shared.record(.info, "smart", "stitch paired=\(paired) with \(candidate.site.key)") }
        }
    }

    /// 先播后升: a standby sharper than what plays, that the connection carries, is moved to once.
    private func considerUpgrade() {
        guard let standby, !detached, SmartSourceSettings.autoSwitch(), !state.upgraded, let session else { return }
        let playingTier = currentProbe?.best?.tier ?? .unknown
        let theirs = (standby.pick.variant ?? standby.pick.candidate.best)?.tier ?? .unknown
        let wantsLock = lock.tier.map { $0 != playingTier && theirs == $0 } ?? false
        let sharper = SmartSourceSettings.upgrades() && theirs > playingTier && playingTier != .unknown && SmartPicker.fits(standby.pick, bandwidth: lastSpeed)
        guard wantsLock || sharper else { return }
        var current = state
        current.upgraded = true
        state = current
        switchTo(standby, position: session.position, reason: nil, session: session)
    }

    // MARK: Moving

    private func move(for reason: SmartSwitchPolicy.Reason) {
        guard SmartSourceSettings.autoSwitch(), let session else { return }
        let position = session.position
        Task { [weak self, weak session] in
            guard let self else { return }
            if self.standby == nil { await self.gatherAndRank() }
            guard let standby = self.standby, !self.detached else { return }
            let why = switch reason {
            case .failed: L10n.text("didn't play")
            case .stalls, .longStall: L10n.text("kept stalling")
            case .slowDownload: L10n.text("was too slow")
            }
            self.switchTo(standby, position: position, reason: why, session: session)
        }
    }

    private func switchTo(_ standby: Standby, position: Double, reason: String?, session: PlaybackSession?) {
        guard let catalog = store.catalog(for: channel), let playing = store.playing, playing == channel else { return }
        let duration = session?.duration ?? 0
        let alignment: SegmentAlignment.Match = {
            guard let mine = currentProbe?.media, let theirs = standby.media else { return .none }
            return SegmentAlignment.map(position, from: mine, to: theirs)
        }()
        let mapped: Double?
        switch ResumeMapping.position(position, from: duration > 0 ? duration : currentProbe?.duration, to: standby.media?.total, alignment: alignment) {
        case .seek(let seconds, let estimated):
            mapped = seconds
            if estimated { center.show(L10n.text("The other copy differs a little: started near the same moment."), undo: true) }
        case .ask:
            // Too different to guess: the episode starts over there, and the viewer can go back.
            mapped = nil
        }
        var current = state
        current.left.insert(SourceTitleMatch.Candidate(site: catalog.client.site, video: catalog.video).id)
        current.previous = SourceTitleMatch.Candidate(site: catalog.client.site, video: catalog.video)
        state = current
        let quality = (standby.pick.variant ?? standby.pick.candidate.best)?.label ?? ""
        let name = standby.candidate.site.name
        let text = reason.map { L10n.text("This source %@. Switched to %@ %@.", $0, name, quality) }
            ?? L10n.text("Switched to %@ %@.", name, quality)
        Diagnostics.shared.record(.info, "smart", "switch \(catalog.client.site.key) -> \(standby.candidate.site.key) at=\(Int(position)) mapped=\(mapped.map { Int($0) } ?? -1)")
        store.switchSource(to: standby.candidate, from: channel, position: mapped, failed: { [weak session] message in
            session?.lineSwitchFailed(message)
        })
        center.show(text.trimmingCharacters(in: .whitespaces), undo: true)
    }

    /// Undo in the notice: back to the copy left, from where this one is now.
    func undo() {
        guard let previous = state.previous, let session, let playing = store.playing, playing == channel else { return }
        var current = state
        current.policy.undone()
        current.previous = nil
        current.left.remove(previous.id)
        state = current
        center.notice = nil
        store.switchSource(to: previous, from: channel, position: session.position > 1 ? session.position : nil, failed: nil)
    }

    // MARK: Quality lock

    func lockQuality(_ choice: QualityChoice) {
        guard let scope = channel.skipScope else { return }
        SmartQualityLock.set(choice, for: scope)
        applyLock(choice)
        guard let tier = choice.tier else { return }
        let here = currentProbe?.variants.contains { $0.tier == tier } ?? false
        if !here {
            center.show(L10n.text("Looking for %@ on other sources…", tier.label), undo: false)
            var current = state
            current.upgraded = false
            state = current
            standby = nil
            finding?.cancel(); finding = nil
            findStandby()
        }
    }

    private func applyLock(_ choice: QualityChoice) {
        guard let session else { return }
        switch choice {
        case .automatic, .uhd4k: session.capPicture(height: nil)
        case .fhd1080: session.capPicture(height: 1080)
        case .hd720: session.capPicture(height: 720)
        }
    }
}

extension String {
    fileprivate var nilIfEmpty: String? { trimmingCharacters(in: .whitespaces).isEmpty ? nil : self }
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
                if notice.canUndo, center.engine != nil {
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
                SmartPlaybackCenter.shared.engine?.lockQuality(value)
            })) {
                Text(L10n.text("Automatic")).tag(QualityChoice.automatic)
                Text("4K").tag(QualityChoice.uhd4k)
                Text("1080P").tag(QualityChoice.fhd1080)
                Text("720P").tag(QualityChoice.hd720)
            }
            .pickerStyle(.inline)
            .accessibilityIdentifier("player.smartQuality")
            .onAppear { choice = channel.skipScope.map { SmartQualityLock.choice(for: $0) } ?? .automatic }
        }
    }
}
#endif

