import Foundation

/// The picture a copy really showed (the player's decoded size), kept per source and title, and per line of it, across
/// launches. A name ("超级无敌4k") is only a guess: once a copy has been measured, every place that shows or weighs its
/// tier goes by the measurement (Docs/smart-source.md, "measured over named").
public final class SmartMeasuredTiers: @unchecked Sendable {
    public static let shared = SmartMeasuredTiers()
    static let defaultsKey = "smartSource.measuredTiers"
    /// A measurement older than this is forgotten: a source may re-encode its copies.
    public static let lifetime: TimeInterval = 30 * 24 * 3600
    public static let capacity = 800

    public struct Entry: Codable, Equatable, Sendable {
        public var tier: Int
        public var width: Int
        public var height: Int
        public var at: Date
        /// The line's own name, for the line entries (Source Scores shows it); nil elsewhere and in older entries.
        public var name: String? = nil
        public var value: SmartQuality.Tier { SmartQuality.Tier(rawValue: tier) ?? .unknown }
    }

    private let lock = NSLock()
    private let defaults: UserDefaults
    private var entries: [String: Entry] = [:]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let saved = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = saved
        }
    }

    /// `title`: the title's scope (`SmartQualityLock.scope(forTitle:)`); `line`: the line (flag) it played on, nil for
    /// the title on that source whatever the line.
    public static func key(source: String, title: String, line: String?) -> String {
        source + "\u{1F}" + title + "\u{1F}" + (line ?? "*")
    }

    /// Files what the player decoded. The line's entry and the title's (the latest line measured) both take it.
    public func record(source: String, title: String, line: String?, width: Int, height: Int, now: Date = Date()) {
        let tier = SmartQuality.Tier(width: width, height: height)
        guard tier != .unknown else { return }
        let entry = Entry(tier: tier.rawValue, width: width, height: height, at: now)
        lock.lock()
        if let line, !line.isEmpty {
            entries[Self.key(source: source, title: title, line: line)] = entry
            // The line's name across titles: "超级无敌4k" that showed 720P here isn't taken at its word on the next title.
            var named = entry
            named.name = line
            entries[Self.lineKey(source: source, line: line)] = named
        }
        entries[Self.key(source: source, title: title, line: nil)] = entry
        let cutoff = now.addingTimeInterval(-Self.lifetime)
        entries = entries.filter { $0.value.at > cutoff }
        while entries.count > Self.capacity, let oldest = entries.min(by: { $0.value.at < $1.value.at })?.key { entries[oldest] = nil }
        let snapshot = entries
        lock.unlock()
        if let data = try? JSONEncoder().encode(snapshot) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    /// The tier measured on that line, else on the title at that source (any line); nil when never measured.
    /// `exactLine`: that line's own measurement only (a line named "4K" isn't judged by another line's picture).
    public func tier(source: String, title: String, line: String? = nil, exactLine: Bool = false, now: Date = Date()) -> SmartQuality.Tier? {
        lock.lock(); defer { lock.unlock() }
        let cutoff = now.addingTimeInterval(-Self.lifetime)
        var keys: [String] = []
        if let line, !line.isEmpty { keys.append(Self.key(source: source, title: title, line: line)) }
        if !exactLine || line == nil { keys.append(Self.key(source: source, title: title, line: nil)) }
        for key in keys {
            if let entry = entries[key], entry.at > cutoff, entry.value != .unknown { return entry.value }
        }
        return nil
    }

    static func lineKey(source: String, line: String) -> String {
        key(source: source, title: "\u{1}line", line: SmartTierGuess.lineIdentity(line))
    }

    /// The picture this source's line (by its name, whatever the title) showed last; nil when never measured.
    public func lineTier(source: String, line: String?, now: Date = Date()) -> SmartQuality.Tier? {
        guard let line, !line.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard let entry = entries[Self.lineKey(source: source, line: line)], entry.at > now.addingTimeInterval(-Self.lifetime),
              entry.value != .unknown else { return nil }
        return entry.value
    }

    /// What each line of a source (by name) showed last, newest first (Source Scores): the name, and the tier its name
    /// claims next to the one measured.
    public func lines(source: String) -> [(name: String, claimed: SmartQuality.Tier, measured: SmartQuality.Tier, at: Date)] {
        lock.lock(); defer { lock.unlock() }
        let prefix = source + "\u{1F}" + "\u{1}line" + "\u{1F}"
        return entries.filter { $0.key.hasPrefix(prefix) }.map { key, entry in
            let name = entry.name ?? String(key.dropFirst(prefix.count))
            return (name, SmartTierGuess.tier(inName: name), entry.value, entry.at)
        }.sorted { $0.at > $1.at }
    }

    /// The titles measured on a source and what each showed (any line), newest first (Source Scores).
    public func titles(source: String) -> [(title: String, tier: SmartQuality.Tier, at: Date)] {
        lock.lock(); defer { lock.unlock() }
        let prefix = source + "\u{1F}"
        let suffix = "\u{1F}*"
        return entries.compactMap { key, entry -> (String, SmartQuality.Tier, Date)? in
            guard key.hasPrefix(prefix), key.hasSuffix(suffix) else { return nil }
            let title = String(key.dropFirst(prefix.count).dropLast(suffix.count))
            guard !title.hasPrefix("\u{1}") else { return nil }
            return (title, entry.value, entry.at)
        }.sorted { $0.2 > $1.2 }.map { (title: $0.0, tier: $0.1, at: $0.2) }
    }

    /// Forgets what one source measured (Source Scores › Reset).
    public func remove(source: String) {
        lock.lock()
        entries = entries.filter { !$0.key.hasPrefix(source + "\u{1F}") }
        let snapshot = entries
        lock.unlock()
        if let data = try? JSONEncoder().encode(snapshot) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    public func entry(source: String, title: String, line: String? = nil) -> Entry? {
        lock.lock(); defer { lock.unlock() }
        if let line, let hit = entries[Self.key(source: source, title: title, line: line)] { return hit }
        return entries[Self.key(source: source, title: title, line: nil)]
    }

    /// For tests.
    public func removeAll() {
        lock.lock(); entries = [:]; lock.unlock()
        defaults.removeObject(forKey: Self.defaultsKey)
    }
}

/// Whether another source's copy is surely the title playing, and when not, which bucket it fell in (for the log).
/// Search results rarely carry a year or episodes, so a copy that only matched by name is checked by its episode list
/// once its details are read (`needsEpisodes`).
public enum SmartEligibility {
    public enum YearFit: Sendable, Equatable { case same, unknown, other }

    public enum Bucket: String, Sendable, CaseIterable {
        /// Automatic: the same Douban id; the same name and year; the same name and an episode list that agrees.
        case identity, nameYear, nameEpisodes
        /// Name only: episodes not read yet, the lists disagree, or a film with no year to tell remakes apart.
        case needsEpisodes, episodeMismatch, filmNoYear
        /// A film with no year whose length (probed or declared) is within `SmartDuration.tolerance` of the one playing:
        /// automatic. One whose length is far off: another cut or another film, name only.
        case nameDuration, durationMismatch
        /// Another work.
        case doubanMismatch, seasonMismatch, yearMismatch
    }

    public struct Input: Sendable {
        public var myDouban: String?
        public var theirDouban: String?
        /// The season the playing title names (nil: the first, or none).
        public var mySeason: Int?
        /// The season their title names (nil: the first, or none).
        public var theirSeason: Int?
        /// The later season the search took it for (`SourceTitleMatch.Candidate.laterSeason`).
        public var laterSeason: Int?
        public var year: YearFit
        /// Episodes on the playing line (extras left out).
        public var myEpisodeCount: Int
        /// Episodes on each of their lines; nil when their details aren't read.
        public var theirEpisodeCounts: [Int]?
        /// Their list holds the playing episode's number; nil when either side doesn't number its episodes.
        public var hasCurrentEpisode: Bool?
        /// Whether their length agrees with the playing film's (`SmartDuration.agree`); nil when either is unknown.
        public var durationsAgree: Bool?

        public init(myDouban: String? = nil, theirDouban: String? = nil, mySeason: Int? = nil, theirSeason: Int? = nil,
                    laterSeason: Int? = nil, year: YearFit = .unknown, myEpisodeCount: Int = 0,
                    theirEpisodeCounts: [Int]? = nil, hasCurrentEpisode: Bool? = nil, durationsAgree: Bool? = nil) {
            self.durationsAgree = durationsAgree
            self.myDouban = myDouban?.nilIfBlank; self.theirDouban = theirDouban?.nilIfBlank
            self.mySeason = mySeason; self.theirSeason = theirSeason; self.laterSeason = laterSeason; self.year = year
            self.myEpisodeCount = myEpisodeCount; self.theirEpisodeCounts = theirEpisodeCounts
            self.hasCurrentEpisode = hasCurrentEpisode
        }
    }

    public static func classify(_ input: Input) -> (level: SmartMatchLevel, bucket: Bucket) {
        let mine = input.mySeason ?? 1
        if let a = input.myDouban, let b = input.theirDouban { return a == b ? (.identity, .identity) : (.none, .doubanMismatch) }
        if let later = input.laterSeason, later != mine { return (.none, .seasonMismatch) }
        if (input.theirSeason ?? 1) != mine { return (.none, .seasonMismatch) }
        var year = input.year
        // A later season is listed under the show's first year by some sources and its own by others.
        if year == .other, mine > 1 { year = .unknown }
        if year == .other { return (.none, .yearMismatch) }
        // Their copy doesn't have the episode playing (a show still updating): nothing to move to.
        if input.hasCurrentEpisode == false { return (.nameOnly, .episodeMismatch) }
        if year == .same { return (.nameYear, .nameYear) }
        // A film (one feature here) with no year to tell: the same length says the same film, a far one says not.
        if input.myEpisodeCount <= 1, let agree = input.durationsAgree {
            if !agree { return (.nameOnly, .durationMismatch) }
            if input.theirEpisodeCounts.map({ $0.allSatisfy { $0 <= 1 } }) ?? true { return (.nameYear, .nameDuration) }
        }
        guard let counts = input.theirEpisodeCounts else { return (.nameOnly, .needsEpisodes) }
        // A film's name alone: remakes and same-named films share it.
        if input.myEpisodeCount <= 1 { return (.nameOnly, .filmNoYear) }
        if input.hasCurrentEpisode == true { return (.nameYear, .nameEpisodes) }
        if counts.contains(where: { abs($0 - input.myEpisodeCount) <= 1 }) { return (.nameYear, .nameEpisodes) }
        return (.nameOnly, .episodeMismatch)
    }

    /// "nameYear:3,needsEpisodes:12,seasonMismatch:20" for the log, in the buckets' order.
    public static func summary(_ counts: [Bucket: Int]) -> String {
        Bucket.allCases.compactMap { bucket in counts[bucket].flatMap { $0 > 0 ? "\(bucket.rawValue):\($0)" : nil } }
            .joined(separator: ",")
    }
}

/// Which of another copy's episodes is the one playing, when the source's own mapping (`SourceSwitch.episode`) can't
/// tell: drive files ("Stranger.Things.2017.S02E01.1080p.mkv") numbered by SxxEyy, and films whose lines name their
/// one episode differently ("英语高清正片" here, "正片" there).
public enum SmartEpisodeMap {
    public struct Item: Sendable, Equatable {
        public var name: String
        public var flag: String
        public init(name: String, flag: String) { self.name = name; self.flag = flag }
    }

    /// The index in `theirs`, or nil when nothing says which.
    public static func counterpart(current: Item, playing: [Item], theirs: [Item]) -> Int? {
        guard !theirs.isEmpty else { return nil }
        let line = playing.filter { $0.flag == current.flag && !SmartEpisode.isExtra($0.name) }
        if let wanted = SmartEpisode.episode(current.name), line.count > 1 {
            // An episode of a show: its number or nothing.
            return theirs.indices.first(where: { SmartEpisode.episode(theirs[$0].name) == wanted })
        }
        var perLine: [String: Int] = [:]
        for item in theirs where !SmartEpisode.isExtra(item.name) { perLine[item.flag, default: 0] += 1 }
        let theirsAreFilm = !perLine.isEmpty && perLine.values.allSatisfy { $0 <= 1 }
        // A film: one feature on each of their lines (the playing line may hold several versions: 英语/国语), or one on
        // the playing line.
        guard theirsAreFilm || line.count <= 1 else { return nil }
        return theirs.indices.first { !SmartEpisode.isExtra(theirs[$0].name) } ?? 0
    }

    /// Whether `theirs` holds the episode numbered like `current`; nil when `current` has no number.
    public static func holds(_ current: String, in theirs: [String]) -> Bool? {
        guard let wanted = SmartEpisode.episode(current) else { return nil }
        let numbers = theirs.compactMap { SmartEpisode.episode($0) }
        guard !numbers.isEmpty else { return nil }
        return numbers.contains(wanted)
    }
}

/// Moves smart source refuses even with a standby in hand: back to a copy it just left, to one the viewer turned away
/// from, or to a lower tier for a stall (a stall is worth less than the picture; only a copy that stopped playing
/// goes down).
public enum SmartMoveGuard {
    public enum Kind: Sendable, Equatable { case stall, failure, upgrade }
    /// A copy left (by a move) within this long isn't moved back to for a stall or an upgrade.
    public static let recentlyLeft: TimeInterval = 10 * 60
    /// A copy the viewer turned away from within this long isn't moved to again, except when what plays failed.
    public static let rejected: TimeInterval = 30 * 60

    /// `lock`: the tier the viewer locked for the title, nil for automatic. A stall never moves to a known-lower tier,
    /// nor (when what plays, or the lock, is known) to a copy whose tier nobody knows: staying beats a downgrade. Under
    /// a lock a stall also never moves below the locked tier unless what plays is below it already.
    public static func check(_ kind: Kind, playing: SmartQuality.Tier, candidate: SmartQuality.Tier,
                             leftAt: Date?, rejectedAt: Date?, now: Date, lock: SmartQuality.Tier? = nil) -> SmartNoOp? {
        // The picture floor (Docs/smart-source.md, 画质铁律): no move of any kind goes to a copy known to be lower than
        // what plays (or the lock), nor to one whose tier nobody knows while what plays is known.
        if let floor = SmartQualityFloor.floor(playing: playing, lock: lock), !SmartQualityFloor.allows(candidate, floor: floor) {
            return candidate == .unknown ? .unknownTier : .lowerTier
        }
        if kind == .failure { return nil }
        if let rejectedAt, now.timeIntervalSince(rejectedAt) < rejected { return .userRejected }
        if let leftAt, now.timeIntervalSince(leftAt) < recentlyLeft { return .recentlyLeft }
        if kind == .stall {
            if candidate == .unknown, playing != .unknown || lock != nil { return .unknownTier }
            if playing != .unknown, candidate < playing { return .lowerTier }
            if let lock, candidate < lock, playing == .unknown { return .lowerTier }
        }
        return nil
    }

    /// The order a failure tries the standbys in (it may go anywhere, since nothing plays): copies known to be at least
    /// the wanted tier (the lock, else what played), then copies of unknown tier, then lower ones sharpest first; the
    /// ranking's order kept within each group. Indices into `tiers`.
    public static func failureOrder(_ tiers: [SmartQuality.Tier], playing: SmartQuality.Tier, lock: SmartQuality.Tier?) -> [Int] {
        guard let wanted = lock ?? (playing == .unknown ? nil : playing) else { return Array(tiers.indices) }
        // Never lower, and never a copy of unknown tier (画质铁律): a failure with only those left offers the list.
        return tiers.indices.filter { tiers[$0] != .unknown && tiers[$0] >= wanted }
    }
}

/// 画质铁律: the viewer watches the sharpest picture only. Starting, switching and standing by all use copies at least as
/// sharp as what plays (or the locked tier), known by measurement, a probe or a file name, never by hope.
public enum SmartQualityFloor {
    /// The tier nothing may go below: what plays, else the lock; nil when neither is known.
    public static func floor(playing: SmartQuality.Tier, lock: SmartQuality.Tier?) -> SmartQuality.Tier? {
        playing != .unknown ? playing : lock
    }

    public static func allows(_ candidate: SmartQuality.Tier, floor: SmartQuality.Tier?) -> Bool {
        guard let floor else { return true }
        return candidate != .unknown && candidate >= floor
    }
}

/// Whether two copies of a film run the same length: within three minutes (an intro, a logo, credits).
public enum SmartDuration {
    public static let tolerance: TimeInterval = 180
    public static func agree(_ a: Double?, _ b: Double?) -> Bool? {
        guard let a, let b, a.isFinite, b.isFinite, a > 600, b > 600 else { return nil }
        return abs(a - b) <= tolerance
    }
}

/// The playing title's year when nothing about it says one: the years its other copies' details give, when they all
/// say the same one (one distinct year among the copies matched by name).
public enum SmartYearInference {
    public static func single(_ years: [String?]) -> String? {
        var found = Set<Int>()
        for text in years {
            guard let text, let range = text.range(of: #"(19|20)\d{2}"#, options: .regularExpression), let year = Int(text[range]) else { continue }
            found.insert(year)
        }
        return found.count == 1 ? found.first.map(String.init) : nil
    }
}

/// After a move found no standby: the same list isn't ranked again for a while, unless it changed (diag5: a ranking a
/// second for every test press, each ending in nothing).
public struct SmartNoStandbyBackoff: Sendable {
    public static let pause: TimeInterval = 30
    private var at: Date?
    private var count = 0
    public init() {}
    public mutating func failed(candidates: Int, at now: Date) { at = now; count = candidates }
    public mutating func clear() { at = nil }
    /// Whether to rank again now, given how many candidates are known now.
    public func mayRank(candidates: Int, now: Date) -> Bool {
        guard let at else { return true }
        return candidates != count || now.timeIntervalSince(at) >= Self.pause
    }
}

/// Moves before the stall (卡前切): the buffer running out while the download is slower than the stream needs, a few
/// seconds running, moves to a hot standby before the picture stops.
public struct SmartPreStall: Sendable {
    /// Seconds buffered ahead under which a slow download is about to stall.
    public static let low: TimeInterval = 10
    /// So low that one slow second is enough.
    public static let critical: TimeInterval = 4
    public static let slowTicks = 3
    private var slow = 0
    public init() {}
    public mutating func reset() { slow = 0 }

    /// One tick: seconds buffered ahead, bytes per second arriving and needed. True when it's time to move.
    public mutating func tick(ahead: Double?, received: Double?, required: Double?) -> Bool {
        guard let ahead, let received, let required, required > 0, ahead.isFinite else { slow = 0; return false }
        let behind = received < required
        guard ahead < Self.low, behind else { slow = 0; return false }
        slow += 1
        if ahead < Self.critical { return true }
        return slow >= Self.slowTicks
    }
}

/// Moves and the sources they left, across episodes and plays of a title: anti ping-pong. The viewer going straight
/// back to the copy a move left (by hand) marks the copy moved to as turned away from.
public struct SmartRecentMoves: Sendable {
    struct Landing: Sendable { var title: String; var source: String; var from: String; var at: Date }
    private var left: [String: Date] = [:]
    private var rejected: [String: Date] = [:]
    private var landing: Landing?
    /// A hand-picked play within this long of a move's landing reads as turning the move down.
    public static let manualWindow: TimeInterval = 10 * 60

    public init() {}

    static func key(_ title: String, _ source: String) -> String { title + "\u{1F}" + source }

    public mutating func moved(title: String, from: String, to: String, at now: Date) {
        left[Self.key(title, from)] = now
        landing = Landing(title: title, source: to, from: from, at: now)
        prune(now)
    }

    /// A play the viewer started themselves (not a move's landing).
    public mutating func playedByHand(title: String, source: String, at now: Date) {
        if let landing, landing.title == title, landing.source != source, now.timeIntervalSince(landing.at) < Self.manualWindow {
            rejected[Self.key(title, landing.source)] = now
        }
        landing = nil
        // Chosen by hand: it is no longer "just left".
        left[Self.key(title, source)] = nil
    }

    public func leftAt(title: String, source: String) -> Date? { left[Self.key(title, source)] }
    public func rejectedAt(title: String, source: String) -> Date? { rejected[Self.key(title, source)] }

    private mutating func prune(_ now: Date) {
        let horizon = max(SmartMoveGuard.rejected, SmartMoveGuard.recentlyLeft)
        left = left.filter { now.timeIntervalSince($0.value) < horizon }
        rejected = rejected.filter { now.timeIntervalSince($0.value) < horizon }
    }
}

/// One move decision at a time, and not more often than every `spacing` seconds: a burst of stalls (or the test
/// buttons pressed fast) decides once instead of re-ranking for each.
public struct SmartMoveGate: Sendable {
    public static let spacing: TimeInterval = 3
    private var inFlight = false
    private var last: Date?

    public init() {}

    public mutating func begin(at now: Date, failure: Bool = false) -> Bool {
        if inFlight { return false }
        // A failure always gets its decision (nothing plays otherwise), once nothing else is deciding.
        if !failure, let last, now.timeIntervalSince(last) < Self.spacing { return false }
        inFlight = true
        last = now
        return true
    }

    public mutating func end() { inFlight = false }
    public var busy: Bool { inFlight }
}

/// The picture size of the file or stream the local remux just opened, read from the stream itself (not its name, and
/// not the size it may be converted to for this device): a drive file called "1080p" that is really 4K plays as 4K
/// for smart source's tier (`SmartPlayback` reads the latest report made since its copy started).
public final class SmartDecodedPicture: @unchecked Sendable {
    public struct Report: Sendable, Equatable {
        public var width: Int
        public var height: Int
        public var at: Date
        public var tier: SmartQuality.Tier { SmartQuality.Tier(width: width, height: height) }
    }

    static let shared = SmartDecodedPicture()
    private let lock = NSLock()
    private var last: Report?

    public static func report(width: Int, height: Int, at now: Date = Date()) {
        guard width > 0, height > 0 else { return }
        shared.lock.lock(); shared.last = Report(width: width, height: height, at: now); shared.lock.unlock()
    }

    /// The latest report made at or after `since`.
    public static func latest(since: Date) -> Report? {
        shared.lock.lock(); defer { shared.lock.unlock() }
        guard let report = shared.last, report.at >= since else { return nil }
        return report
    }
}
