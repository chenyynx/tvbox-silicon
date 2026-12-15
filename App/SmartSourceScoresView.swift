import SwiftUI
import TVCore

/// Sources › Source Scores (and Settings › Smart Source): what smart source has learned about each source on this
/// device, in the order its ranking uses (`SmartSourceStore.score`). Each source shows its score, the sharpest picture
/// it really played (never a tier only its line's name claims), how fast it downloads against what its videos need,
/// stalls per hour or how often it answers, when it last played, and why search sits it out when it does.
struct SmartSourceScoresView: View {
    @Environment(Store.self) private var store
    @State private var confirmsReset = false
    @State private var showsLearning = false

    var body: some View {
        let entries = SmartSourceScoreEntry.all(store: store)
        let known = entries.filter { $0.band != .learning }
        let learning = entries.filter { $0.band == .learning }
        SettingsPage(title: L10n.text("Source Scores"), symbol: "gauge.with.dots.needle.67percent", glassCards: true) {
            if entries.isEmpty {
                SettingsGroup(footer: L10n.text("Smart source learns how each source plays on this device: how fast it starts and downloads, how often it stalls, and the picture it really shows. Play a few titles and their sources appear here.")) {
                    Label(L10n.text("Nothing learned yet. Play a title to start."), systemImage: "play.circle")
                        .foregroundStyle(.secondary)
                }
            } else {
                SettingsGroup(footer: L10n.text("Recent days count most: a source's last week weighs far more than a month ago.")) {
                    summary(entries)
                }
                // Sources with real data, best first: each says in words what it showed and how it played.
                if !known.isEmpty {
                    SettingsGroup {
                        ForEach(known) { entry in
                            RouteLink { SmartSourceScoreDetailView(entry: entry) } label: { SmartSourceScoreRow(entry: entry) }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("sourceScores.row")
                        }
                    }
                }
                // Too little data to judge: one folded row, not a wall of grey rings.
                if !learning.isEmpty {
                    SettingsGroup(footer: L10n.text("Smart source tries these as they come up; each gets a score once it has played enough.")) {
                        DisclosureGroup(isExpanded: $showsLearning) {
                            ForEach(learning) { entry in
                                RouteLink { SmartSourceScoreDetailView(entry: entry) } label: { SmartSourceLearningRow(entry: entry) }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("sourceScores.learningRow")
                            }
                        } label: {
                            Text(L10n.text("To Learn: %@", String(learning.count)))
                                .foregroundStyle(.primary)
                        }
                        .accessibilityIdentifier("sourceScores.learning")
                    }
                }
            }
            SettingsGroup {
                Button(role: .destructive) { confirmsReset = true } label: {
                    Text(L10n.text("Forget What Smart Source Learned"))
                }
                .accessibilityIdentifier("sourceScores.reset")
            }
        }
        .confirmationDialog(L10n.text("Forget What Smart Source Learned"), isPresented: $confirmsReset) {
            Button(L10n.text("Forget"), role: .destructive) {
                SmartSourceStore.shared.removeAll()
                SmartMeasuredTiers.shared.removeAll()
            }
        }
    }

    private func summary(_ entries: [SmartSourceScoreEntry]) -> some View {
        let reliable = entries.filter { $0.band == .reliable }.count
        let fair = entries.filter { $0.band == .fair }.count
        let poor = entries.filter { $0.band == .poor }.count
        let learning = entries.filter { $0.band == .learning }.count
        return VStack(alignment: .leading, spacing: 8) {
            Text(L10n.text("%@ sources learned", String(entries.count))).font(.headline)
            HStack(spacing: 8) {
                #if os(iOS)
                SmartOutlineChip(text: L10n.text("Reliable %@", String(reliable)), dot: .green)
                SmartOutlineChip(text: L10n.text("Fair %@", String(fair)), dot: .orange)
                SmartOutlineChip(text: L10n.text("Poor %@", String(poor)), dot: .red)
                SmartOutlineChip(text: L10n.text("Learning %@", String(learning)), dot: .gray)
                #else
                Text([L10n.text("Reliable %@", String(reliable)), L10n.text("Fair %@", String(fair)), L10n.text("Poor %@", String(poor)),
                      L10n.text("Learning %@", String(learning))].joined(separator: " · ")).foregroundStyle(.secondary)
                #endif
            }
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("sourceScores.summary")
    }
}

/// One learned source, read once per page draw.
struct SmartSourceScoreEntry: Identifiable {
    enum Band { case reliable, fair, poor, learning }

    let site: Site
    let key: String
    let record: SmartSourceRecord
    let score: SmartScore
    let profile: SmartSourceProfile
    let isDrive: Bool
    /// When search takes it back (a `SourceHealth` cooldown or repeated failed searches), nil when it isn't held back.
    let coolingUntil: Date?
    var id: String { key }

    var band: Band {
        // Fewer than SmartScore.littleDataEvents answers: the score is the prior, not a verdict.
        if score.littleData { return .learning }
        if score.total >= 75 { return .reliable }
        if score.total >= 55 { return .fair }
        return .poor
    }

    var tint: Color {
        switch band { case .reliable: .green; case .fair: .orange; case .poor: .red; case .learning: .secondary }
    }

    /// The sharpest picture it really played here (the player's or a probe of the stream), when within a month.
    var measuredTier: SmartQuality.Tier? {
        guard let best = record.bestQuality, best.tier != .unknown, let at = record.bestQualityAt,
              Date().timeIntervalSince(at) < 30 * 86400 else { return nil }
        return best.tier
    }

    var lastReason: SmartFailureReason? { record.failureNotes?.last?.reason }

    var bandTitle: String {
        switch band {
        case .reliable: L10n.text("Reliable")
        case .fair: L10n.text("Fair")
        case .poor: L10n.text("Poor")
        case .learning: L10n.text("Learning")
        }
    }

    /// The dot colour, as on the watch page's smart source badge.
    var dot: Color {
        switch band { case .reliable: .green; case .fair: .orange; case .poor: .red; case .learning: .gray }
    }

    /// What it showed and how it played, in words: "4K · 起播 8.2s · 成功 12/13".
    var facts: String {
        var parts: [String] = []
        if let tier = measuredTier { parts.append(tier.label) }
        if let start = profile.averageStart { parts.append(L10n.text("Starts in %@ s", String(format: "%.1f", start))) }
        if profile.requests >= 0.5 {
            let asked = Int(profile.requests.rounded())
            let played = min(asked, max(0, Int((profile.requests - profile.failures).rounded())))
            parts.append(L10n.text("Succeeded %@/%@", String(played), String(asked)))
        }
        return parts.isEmpty ? L10n.text("Not measured yet") : parts.joined(separator: " · ")
    }

    @MainActor static func all(store: Store, now: Date = Date()) -> [SmartSourceScoreEntry] {
        guard let config = store.subscription else { return [] }
        let smart = SmartSourceStore.shared
        let known = Set(smart.keys)
        var seen = Set<String>()
        var out: [SmartSourceScoreEntry] = []
        for site in config.sites {
            let key = SmartSourceStore.key(site, origin: config.origin)
            guard known.contains(key), seen.insert(key).inserted, Self.plays(site, jarURL: config.spiderURL) else { continue }
            let record = smart.record(key)
            var until = SourceHealth.shared.pausedUntil(site, origin: config.origin, now: now)
            if let searchUntil = SmartSearchCooldown.until(record, now: now) { until = max(until ?? searchUntil, searchUntil) }
            out.append(SmartSourceScoreEntry(site: site, key: key, record: record, score: smart.score(key, now: now),
                                             profile: SmartSourceProfile(record: record, context: nil, now: now),
                                             isDrive: SmartDrive.isDrive(key: site.key, name: site.name, api: site.api),
                                             coolingUntil: until))
        }
        return out.sorted { $0.score.total > $1.score.total }
    }

    /// A source that plays videos: searchable and browsable, not a recommendations list (荐 豆瓣) or a settings entry (设
    /// 配置) a subscription lists among its sources.
    static func plays(_ site: Site, jarURL: URL?) -> Bool {
        guard site.searchable, site.canBrowse(jarURL: jarURL) else { return false }
        let badge = SmartSourceLabel.split(site.name).badge ?? ""
        if ["荐", "设", "配置", "推荐", "推送"].contains(badge) { return false }
        let words = (site.key + " " + site.api + " " + site.name).lowercased()
        for word in ["douban", "豆瓣", "config", "配置", "setting", "push_agent", "推送"] where words.contains(word) { return false }
        return true
    }
}

/// A source's row: its name, its standing as an outlined chip on the right (可靠/一般/较差/待了解, the watch page's dot
/// colours), and in words what it showed and how it played ("4K · 起播 8.2s · 成功 12/13").
struct SmartSourceScoreRow: View {
    let entry: SmartSourceScoreEntry

    var body: some View {
        let label = SmartSourceLabel.split(entry.site.name)
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    if let badge = label.badge { SmartSourceBadge(text: badge, onPicture: false) }
                    else if entry.isDrive { SmartSourceBadge(text: L10n.text("Drive Badge"), onPicture: false) }
                    Text(label.name).foregroundStyle(.primary).lineLimit(1)
                }
                Text(entry.facts).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                if let until = entry.coolingUntil {
                    Text(SmartScoreText.cooling(until: until, reason: entry.lastReason)).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            #if os(iOS)
            SmartOutlineChip(text: entry.bandTitle, dot: entry.dot, size: MediaBadgeMetrics.header).foregroundStyle(.secondary)
            #else
            Text(entry.bandTitle).foregroundStyle(.secondary)
            #endif
        }
        .contentShape(Rectangle())
    }
}

/// A source still being learned: its name, and its facts when it has any.
struct SmartSourceLearningRow: View {
    let entry: SmartSourceScoreEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(SmartSourceLabel.split(entry.site.name).name).foregroundStyle(.primary).lineLimit(1)
            if entry.facts != L10n.text("Not measured yet") {
                Text(entry.facts).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// The chips under a source's name: measured picture, speed against need, stalls or answers, last played, cooling.
struct SmartScoreFacts: View {
    let entry: SmartSourceScoreEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let tier = entry.measuredTier {
                    SmartScoreChip(text: L10n.text("Measured %@", tier.label), tint: .purple)
                }
                if let ratio = entry.profile.speedRatio {
                    SmartScoreChip(text: L10n.text("Speed %@× needed", String(format: "%.1f", ratio)), tint: .blue)
                }
                if let stalls = entry.profile.stallsPerHour {
                    SmartScoreChip(text: L10n.text("%@ stalls/h", String(format: "%.1f", stalls)), tint: stalls < 1 ? .green : .orange)
                } else if let rate = entry.profile.successRate {
                    SmartScoreChip(text: L10n.text("Answers %@%%", String(Int((rate * 100).rounded()))), tint: rate >= 0.9 ? .green : .orange)
                }
            }
            HStack(spacing: 6) {
                if let until = entry.coolingUntil {
                    SmartScoreChip(text: SmartScoreText.cooling(until: until, reason: entry.lastReason), tint: .orange)
                } else if let played = entry.record.lastPlayed {
                    Text(L10n.text("Played %@", played.formatted(.relative(presentation: .named))))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

enum SmartScoreText {
    static func reason(_ reason: SmartFailureReason) -> String {
        switch reason.category {
        case .pluginIncompatible: L10n.text("Plugin incompatible")
        case .invalidAddress: L10n.text("Invalid address")
        case .serverError: reason.code.map { L10n.text("Server error (HTTP %@)", String($0)) } ?? L10n.text("Server error")
        case .timeout: L10n.text("Timed out")
        case .needsLogin: L10n.text("Needs sign-in")
        case .network: L10n.text("Network error")
        case .noPicture: L10n.text("Didn't play")
        case .other: L10n.text("Other error")
        }
    }

    static func cooling(until: Date, reason: SmartFailureReason?) -> String {
        let minutes = max(1, Int((until.timeIntervalSinceNow / 60).rounded(.up)))
        let left = L10n.text("Cooling down · %@ min left", String(minutes))
        guard let reason else { return left }
        return left + " · " + self.reason(reason)
    }

    /// "title:怪奇物语#2" → "怪奇物语 · S2".
    static func title(_ scope: String) -> String {
        var text = scope.hasPrefix("title:") ? String(scope.dropFirst(6)) : scope
        var season = 1
        if let hash = text.lastIndex(of: "#") {
            season = Int(text[text.index(after: hash)...]) ?? 1
            text = String(text[..<hash])
        }
        return season > 1 ? "\(text) · S\(season)" : text
    }
}

struct SmartScoreChip: View {
    let text: String
    var tint: Color = .secondary

    var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(tint.opacity(0.16), in: Capsule())
            .foregroundStyle(tint)
    }
}

/// 0–100 as a ring in the band's colour; a dashed grey ring while there is too little data to trust.
struct SmartScoreRing: View {
    let score: Double
    let tint: Color
    var littleData = false
    var size: CGFloat = 40

    var body: some View {
        ZStack {
            Circle().stroke(Color.secondary.opacity(0.2), lineWidth: 4)
            Circle()
                .trim(from: 0, to: max(0.02, min(1, score / 100)))
                .stroke(littleData ? Color.secondary : tint, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                .rotationEffect(.degrees(-90))
            Text(String(Int(score.rounded()))).font(.caption.weight(.bold)).monospacedDigit()
        }
        .frame(width: size, height: size)
        .accessibilityLabel(L10n.text("Score %@", String(Int(score.rounded()))))
    }
}

/// One source in detail: its score's parts, what each of its lines really showed (and which names lie), the titles
/// measured on it, its latest failures, and what the viewer can do about it.
struct SmartSourceScoreDetailView: View {
    let entry: SmartSourceScoreEntry
    @Environment(Store.self) private var store
    @State private var excluded = false
    @State private var confirmsReset = false

    var body: some View {
        let lines = SmartMeasuredTiers.shared.lines(source: entry.key)
        let titles = SmartMeasuredTiers.shared.titles(source: entry.key)
        let failures = (entry.record.failureNotes ?? []).reversed()
        SettingsPage(title: SmartSourceLabel.split(entry.site.name).name, symbol: "gauge.with.dots.needle.67percent", glassCards: true) {
            SettingsGroup {
                HStack(spacing: 14) {
                    SmartScoreRing(score: entry.score.total, tint: entry.tint, littleData: entry.score.littleData, size: 56)
                    SmartScoreFacts(entry: entry)
                }
                .padding(.vertical, 4)
            }
            SettingsGroup(title: L10n.text("Score"), footer: entry.score.littleData ? L10n.text("Too little data yet: stability counts as average until it has answered more.") : nil) {
                bar(L10n.text("Answers"), (entry.profile.successRate ?? 0) * 100, known: entry.profile.successRate != nil)
                bar(L10n.text("Speed"), entry.score.speed, known: entry.profile.speedRatio != nil)
                bar(L10n.text("Stability"), entry.score.stability, known: !entry.score.littleData)
                bar(L10n.text("Picture"), entry.score.quality, known: entry.measuredTier != nil)
                bar(L10n.text("Start Time"), entry.score.start, known: entry.profile.averageStart != nil,
                    detail: entry.profile.averageStart.map { String(format: "%.1fs", $0) })
            }
            if !lines.isEmpty {
                SettingsGroup(title: L10n.text("Lines"), footer: L10n.text("What each line really showed. A line whose name claims more than it showed is marked, and smart source goes by what it showed.")) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        HStack(spacing: 8) {
                            Text(line.name).lineLimit(1)
                            Spacer(minLength: 8)
                            if line.claimed != .unknown, line.measured < line.claimed {
                                SmartScoreChip(text: L10n.text("Name says %@", line.claimed.label), tint: .orange)
                            }
                            SmartScoreChip(text: L10n.text("Measured %@", line.measured.label), tint: .purple)
                        }
                    }
                }
            }
            if !titles.isEmpty {
                SettingsGroup(title: L10n.text("Recently Played")) {
                    ForEach(Array(titles.prefix(8).enumerated()), id: \.offset) { _, title in
                        HStack(spacing: 8) {
                            Text(SmartScoreText.title(title.title)).lineLimit(1)
                            Spacer(minLength: 8)
                            Text(title.at.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
                            SmartScoreChip(text: title.tier.label, tint: .purple)
                        }
                    }
                }
            }
            if !failures.isEmpty {
                SettingsGroup(title: L10n.text("Recent Failures")) {
                    ForEach(Array(failures.enumerated()), id: \.offset) { _, note in
                        HStack(spacing: 8) {
                            Text(SmartScoreText.reason(note.reason)).lineLimit(1)
                            Spacer(minLength: 8)
                            Text(note.at.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            SettingsGroup(footer: L10n.text("Smart source won't switch to it by itself; you can still play it.")) {
                Toggle(isOn: $excluded) {
                    FormLabel(symbol: "hand.raised", tint: .orange, title: L10n.text("Don't Switch to It Automatically"))
                }
                .settingsSwitch()
                .onChange(of: excluded) { _, value in SmartSourceExclusions.set(entry.key, excluded: value) }
                .accessibilityIdentifier("sourceScores.exclude")
                Button { store.checkSourcesByHand([entry.site]) } label: {
                    FormLabel(symbol: "waveform.path.ecg", tint: .pink, title: L10n.text("Check Now")).foregroundStyle(.primary)
                }
                .accessibilityIdentifier("sourceScores.check")
                Button(role: .destructive) { confirmsReset = true } label: {
                    Text(L10n.text("Reset This Source's Data"))
                }
                .accessibilityIdentifier("sourceScores.resetOne")
            }
        }
        .onAppear { excluded = SmartSourceExclusions.isExcluded(entry.key) }
        .confirmationDialog(L10n.text("Reset This Source's Data"), isPresented: $confirmsReset) {
            Button(L10n.text("Forget"), role: .destructive) {
                SmartSourceStore.shared.remove(entry.key)
                SmartMeasuredTiers.shared.remove(source: entry.key)
            }
        }
    }

    private func bar(_ title: String, _ value: Double, known: Bool, detail: String? = nil) -> some View {
        let clamped = max(0, min(100, value))
        let tint: Color = !known ? .secondary : clamped >= 75 ? .green : clamped >= 55 ? .yellow : .red
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                Spacer(minLength: 8)
                Text(known ? (detail ?? String(Int(clamped.rounded()))) : L10n.text("Not measured yet"))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.18))
                    Capsule().fill(tint).frame(width: proxy.size.width * (known ? clamped / 100 : 0))
                }
            }
            .frame(height: 5)
        }
        .padding(.vertical, 2)
    }
}

/// Sources › Source Scores: the row beside Check Sources.
struct SourceScoresRowValue {
    @MainActor static func summary(store: Store) -> String {
        let entries = SmartSourceScoreEntry.all(store: store)
        guard !entries.isEmpty else { return L10n.text("Nothing learned yet") }
        let reliable = entries.filter { $0.band == .reliable }.count
        return L10n.text("%@ learned · %@ reliable", String(entries.count), String(reliable))
    }
}

/// A source's tag (盘, 4K, VIP) as a small rounded badge instead of 「」 brackets.
struct SmartSourceBadge: View {
    let text: String
    /// Over the picture (white on glass); elsewhere it follows the list's colours.
    var onPicture = true

    var body: some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(onPicture ? Color.white.opacity(0.2) : Color.secondary.opacity(0.18),
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}
