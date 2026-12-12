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
        if let line, !line.isEmpty { entries[Self.key(source: source, title: title, line: line)] = entry }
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

        public init(myDouban: String? = nil, theirDouban: String? = nil, mySeason: Int? = nil, theirSeason: Int? = nil,
                    laterSeason: Int? = nil, year: YearFit = .unknown, myEpisodeCount: Int = 0,
                    theirEpisodeCounts: [Int]? = nil, hasCurrentEpisode: Bool? = nil) {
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

    public static func check(_ kind: Kind, playing: SmartQuality.Tier, candidate: SmartQuality.Tier,
                             leftAt: Date?, rejectedAt: Date?, now: Date) -> SmartNoOp? {
        if kind == .failure { return nil }
        if let rejectedAt, now.timeIntervalSince(rejectedAt) < rejected { return .userRejected }
        if let leftAt, now.timeIntervalSince(leftAt) < recentlyLeft { return .recentlyLeft }
        if kind == .stall, playing != .unknown, candidate != .unknown, candidate < playing { return .lowerTier }
        return nil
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
