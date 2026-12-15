import SwiftUI
import TVCore

/// A copy Discover's title page chose for the viewer to play at once (a quality chip, Play Best): the page's
/// `VideoDetailView` for that copy plays its episode as soon as its details are in.
@MainActor @Observable final class SmartDetailIntent {
    static let shared = SmartDetailIntent()

    /// Changes with each request, for the page's task to run again.
    private(set) var token = 0
    @ObservationIgnored private var pending: (siteKey: String, videoID: String, at: Date)?

    func request(_ candidate: SourceTitleMatch.Candidate) {
        pending = (candidate.site.key, candidate.video.id, Date())
        token += 1
    }

    /// Whether `siteKey`'s `videoID` was asked to play within the last minute.
    func wants(siteKey: String, videoID: String) -> Bool {
        guard let pending, Date().timeIntervalSince(pending.at) < 60 else { return false }
        return pending.siteKey == siteKey && pending.videoID == videoID
    }

    /// Takes the request: true once, for the copy it named.
    func take(siteKey: String, videoID: String) -> Bool {
        guard wants(siteKey: siteKey, videoID: videoID) else { return false }
        pending = nil
        return true
    }
}

#if !os(tvOS)
/// What smart source makes of a title's copies on Discover's title page: the qualities they hold and the copy it
/// would play (Docs/smart-source.md, 详情页).
@MainActor struct SmartTitlePicks {
    var options: [SmartQualityOptions.Option] = []
    var best: SourceTitleMatch.Candidate?
    var tiers: [String: SmartQuality.Tier] = [:]
    var byID: [String: SourceTitleMatch.Candidate] = [:]

    /// `matches`: the title's copies of one season, best first. Dead and signed-out sources are left out; drives count
    /// (round 5: their 4K originals). Play Best only picks among the sharpest tier known (画质铁律): never a 1080P copy
    /// while a 4K one is there.
    static func make(_ matches: [SourceTitleMatch.Candidate], origin: URL) -> SmartTitlePicks {
        var picks = SmartTitlePicks()
        let store = SmartSourceStore.shared
        var entries: [SmartQualityOptions.Entry] = []
        var candidates: [SmartCandidate] = []
        for match in matches {
            let key = SmartSourceStore.key(match.site, origin: origin)
            let record = store.record(key)
            if store.isDead(key) || record.needsLogin { continue }
            var names: [String] = [match.video.name, match.video.remarks]
            for episode in match.video.episodes.prefix(50) { names.append(episode.flag) }
            // What this source really showed for the title (the player measured it) beats every name.
            let measured: SmartQuality.Tier? = SmartMeasuredTiers.shared.tier(source: key, title: SmartQualityLock.scope(forTitle: match.video.name))
            let guess = SmartTierGuess.resolve(measured: measured, names: names, sourceRecord: record.bestQuality?.tier)
            let hint = SmartQuality(tier: guess.tier)
            let score = store.score(key, hint: hint)
            picks.tiers[match.id] = guess.tier
            picks.byID[match.id] = match
            entries.append(SmartQualityOptions.Entry(id: match.id, tier: guess.tier, score: score.total))
            let level: SmartMatchLevel = match.laterSeason == nil && match.year != .other ? .nameYear : .nameOnly
            candidates.append(SmartCandidate(id: match.id, match: level, score: score, hint: hint))
        }
        picks.options = SmartQualityOptions.group(entries)
        let top: SmartQuality.Tier = picks.tiers.values.max() ?? .unknown
        let sharpest: [SmartCandidate] = top == .unknown ? candidates : candidates.filter { picks.tiers[$0.id] == top }
        let ranked = SmartPicker.rank(sharpest, mode: SmartSourceSettings.mode())
        if let id = ranked.chosen?.candidate.id { picks.best = picks.byID[id] }
        return picks
    }
}

/// Discover's title page, above the episodes: Play Best, the qualities the title has across the viewer's sources
/// ("4K · 3 个源") and the copy chosen ("已选：XX 源 · 4K"). A quality plays its best-scored copy and locks the title to
/// it in the player (`SmartQualityLock`).
struct SmartTitleQualityBar: View {
    let sources: DiscoverSources
    /// The season showing: copies of other seasons aren't offered.
    let season: Int
    let current: SourceTitleMatch.Candidate?
    let choose: (SourceTitleMatch.Candidate) -> Void
    @Environment(Store.self) private var store

    var body: some View {
        if SmartSourceSettings.enabled(), let origin = store.subscription?.origin {
            let picks = SmartTitlePicks.make(seasonMatches, origin: origin)
            if !picks.options.isEmpty || picks.best != nil {
                content(picks)
            }
        }
    }

    private var seasonMatches: [SourceTitleMatch.Candidate] {
        sources.matches.filter { (SeasonTitles.parse($0.video.name).season ?? 1) == season }
    }

    private func content(_ picks: SmartTitlePicks) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if let best = picks.best {
                        Button { play(best, lock: nil) } label: {
                            Label(L10n.text("Play Best"), systemImage: "sparkles")
                                .font(.subheadline.weight(.semibold))
                        }
                        .controlButton(prominent: true)
                        .accessibilityIdentifier("discover.smart.playBest")
                    }
                    ForEach(picks.options) { option in
                        Button { playOption(option, picks: picks) } label: {
                            Text(L10n.text("%@ · %lld sources", option.tier.label, option.count))
                                .font(.subheadline)
                        }
                        .controlButton()
                        .accessibilityIdentifier("discover.smart.quality")
                    }
                }
            }
            if let current {
                Text(selectedText(current, picks: picks))
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityIdentifier("discover.smart.selected")
            }
        }
    }

    private func selectedText(_ current: SourceTitleMatch.Candidate, picks: SmartTitlePicks) -> String {
        let tier = picks.tiers[current.id] ?? .unknown
        let name = current.site.name
        if tier == .unknown { return L10n.text("Selected: %@", name) }
        return L10n.text("Selected: %@ · %@", name, tier.label)
    }

    private func playOption(_ option: SmartQualityOptions.Option, picks: SmartTitlePicks) {
        guard let candidate = picks.byID[option.best] else { return }
        play(candidate, lock: SmartQualityOptions.choice(for: option.tier))
    }

    /// Chooses the copy and asks its page to play; `lock` keeps the title in that quality in the player.
    private func play(_ candidate: SourceTitleMatch.Candidate, lock: QualityChoice?) {
        if let lock { SmartQualityLock.set(lock, for: SmartQualityLock.scope(forTitle: candidate.video.name)) }
        let lockText = lock?.rawValue ?? "-"
        Diagnostics.shared.record(.info, "smart", "detail pick \(candidate.site.key) lock=\(lockText)")
        choose(candidate)
        SmartDetailIntent.shared.request(candidate)
    }
}
#endif
