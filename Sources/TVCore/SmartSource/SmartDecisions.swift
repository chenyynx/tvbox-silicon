import Foundation

/// Why smart source did nothing when it could have acted: every such path names one, for the log and, when the viewer
/// asked for something, for a notice (Docs/smart-source.md).
public enum SmartNoOp: String, Sendable, Equatable {
    case disabled, autoSwitchOff, notCurrent, noStandby, standbyStale, switching, lineSwitching
    case alreadyUpgraded, notSharper, playingTierUnknown, doesNotFit, upgradesOff
    case lockSatisfied, lockNotFound, noLock, notShowingPicture, limitReached, driveSource
    /// Anti ping-pong and no downgrade on a stall (`SmartMoveGuard`), and one decision at a time (`SmartMoveGate`).
    case lowerTier, recentlyLeft, userRejected, debounced
    /// A stall's standby whose tier nobody knows (`SmartMoveGuard`); a doubtful episode (`SmartEpisodeMatch`).
    case unknownTier, doubtfulEpisode
}

/// Whether the standby should replace what plays without a failure: the viewer's quality lock, or 先播后升.
public enum SmartUpgradeDecision {
    public enum Why: String, Sendable { case lock, sharper }
    public enum Result: Equatable, Sendable {
        case switchTo(Why)
        case stay(SmartNoOp)
    }

    /// `playing`: the tier playing now (measured or guessed, `.unknown` when neither says); `playingHasLock`: this copy
    /// offers the locked tier (a variant of its master, or it plays in it); `standby`: the standby's tier, nil for none.
    public static func decide(playing: SmartQuality.Tier, playingHasLock: Bool, standby: SmartQuality.Tier?,
                              lock: QualityChoice, upgrades: Bool, fits: Bool, alreadyUpgraded: Bool) -> Result {
        if let wanted = lock.tier {
            if playingHasLock || playing == wanted { return .stay(.lockSatisfied) }
            guard let standby else { return .stay(.noStandby) }
            guard standby == wanted else { return .stay(.lockNotFound) }
            return .switchTo(.lock)
        }
        guard !alreadyUpgraded else { return .stay(.alreadyUpgraded) }
        guard upgrades else { return .stay(.upgradesOff) }
        guard let standby else { return .stay(.noStandby) }
        guard playing != .unknown else { return .stay(.playingTierUnknown) }
        guard standby > playing else { return .stay(.notSharper) }
        guard fits else { return .stay(.doesNotFit) }
        return .switchTo(.sharper)
    }
}

/// Where the episode was when a move began. A failure tears the item down and a reload restores it, so the position
/// read later (after a search that can take seconds) may be 0 or an older restore point.
public enum SmartResumePoint {
    /// `captured`: the position when the move was decided; `live`: the session's position now; `advancing`: the picture
    /// still plays on (no stall, no failure), so the later reading is the truer one.
    public static func choose(captured: Double?, live: Double, advancing: Bool) -> Double {
        let now = live.isFinite ? max(0, live) : 0
        guard let captured, captured.isFinite, captured > 0 else { return now }
        if advancing, now >= captured { return now }
        return captured
    }
}

/// A standby's play address is signed by many sources and expires: older than this, it is fetched again before use.
public enum SmartStandbyAge {
    public static let maxAge: TimeInterval = 600
    public static func isStale(preparedAt: Date, now: Date) -> Bool { now.timeIntervalSince(preparedAt) > maxAge }
}

/// Cloud drives and personal libraries (Cloud Files, Telegram, Quark, Baidu, AList, Emby…): never chosen or moved to
/// automatically, since their copies need a sign-in, use the viewer's quota, or are a transcode of another size. They
/// stay in every list to pick by hand.
public enum SmartDrive {
    static let words = ["夸克", "quark", "夸父", "百度", "baidu", "度盘", "阿里", "aliyun", "alist", "emby", "jellyfin", "plex",
                        "网盘", "云盘", "網盤", "雲盤", "uc网盘", "优汐", "迅雷", "xunlei", "pan115", "115网盘", "123pan", "123云盘",
                        "天翼", "189cloud", "移动云", "webdav", "telegram", "飞牛", "fnos", "pikpak", "onedrive", "google drive"]

    public static func isDrive(key: String, name: String = "", api: String = "", flag: String? = nil) -> Bool {
        if key.hasPrefix("builtin.files") || key.hasPrefix("builtin.telegram") { return true }
        let text = (key + " " + name + " " + api + " " + (flag ?? "")).lowercased()
        return words.contains { text.contains($0) }
    }
}

/// Who handles a failed item, so two switches never start at once: the source's own other lines first (the same
/// timeline), smart source once they are used up; and while one is under way, the other waits.
public enum SmartFailureOwner {
    public enum Owner: Equatable, Sendable {
        /// The source's next line.
        case sameSourceLine
        /// Smart source moves to another source.
        case smartSource
        /// A smart move is already loading: nothing new starts, the session waits for it.
        case waitForSmartMove
        case nobody
    }

    public static func decide(smartMoveInFlight: Bool, sameSourceLineAvailable: Bool, smartCanMove: Bool) -> Owner {
        if smartMoveInFlight { return .waitForSmartMove }
        if sameSourceLineAvailable { return .sameSourceLine }
        return smartCanMove ? .smartSource : .nobody
    }

    /// A stall-driven smart move waits while the session is switching lines or an episode is being resolved.
    public static func smartMayMoveOnStall(lineSwitchInFlight: Bool, episodeResolving: Bool, sourceSwitchInFlight: Bool) -> Bool {
        !lineSwitchInFlight && !episodeResolving && !sourceSwitchInFlight
    }
}

/// Repeated search failures. A source whose home page answers but whose search fails every time (a plugin that crashes
/// on search, "Invalid URL") was asked in every search: `SourceHealth` resets on any answer. This counts searches alone.
public enum SmartSearchCooldown {
    /// Searches failed in a row before the source is left out of search.
    public static let threshold = 3
    public static let first: TimeInterval = 30 * 60
    public static let longest: TimeInterval = 6 * 3600

    public static func recordSearch(_ record: inout SmartSourceRecord, failed: Bool, at now: Date) {
        if failed {
            record.searchFailStreak = (record.searchFailStreak ?? 0) + 1
            record.lastSearchFailure = now
        } else {
            record.searchFailStreak = nil
            record.lastSearchFailure = nil
        }
    }

    /// When the source joins search again; nil when it isn't held back.
    public static func until(_ record: SmartSourceRecord, now: Date) -> Date? {
        let streak = record.searchFailStreak ?? 0
        guard streak >= threshold, let last = record.lastSearchFailure else { return nil }
        let delay = min(longest, first * pow(2, Double(streak - threshold)))
        let end = last.addingTimeInterval(delay)
        return end > now ? end : nil
    }

    public static func coolingDown(_ record: SmartSourceRecord, now: Date) -> Bool { until(record, now: now) != nil }

    /// A checkup the viewer started: every source is asked again.
    public static func clear(_ record: inout SmartSourceRecord) {
        record.searchFailStreak = nil
        record.lastSearchFailure = nil
    }
}

/// Which sources the standby search asks, in what order, and when it has enough: the best-scored first, a few at a
/// time, and it stops once enough copies are decisive matches (Docs/smart-source.md, phase 3).
public struct SmartCandidateSearchPlan: Sendable, Equatable {
    public struct Source: Sendable, Equatable {
        public var key: String
        public var score: Double
        /// The viewer's own order (or the subscription's), for ties.
        public var position: Int
        public var isDrive: Bool
        public var coolingDown: Bool
        public init(key: String, score: Double, position: Int, isDrive: Bool = false, coolingDown: Bool = false) {
            self.key = key; self.score = score; self.position = position; self.isDrive = isDrive; self.coolingDown = coolingDown
        }
    }

    public var limit: Int
    public var concurrency: Int
    public var enough: Int
    public var deadline: TimeInterval
    /// One source's search gets this long; a slow one is left behind rather than waited for.
    public var perSource: TimeInterval
    /// Stop once this many copies matched by name (not only decisive ones): a move that needs a copy now reads their
    /// details and probes them rather than waiting for every source.
    public var enoughMatches: Int?
    /// A move is waiting on it: it takes urgent slots (`SmartPluginGate`).
    public var urgent: Bool
    /// Drives (百度/夸克/AList…) are asked too: their 4K originals are often the only copy as sharp as what plays.
    public var includeDrives: Bool

    public init(limit: Int = 40, concurrency: Int = 3, enough: Int = 4, deadline: TimeInterval = 30, perSource: TimeInterval = 8,
                enoughMatches: Int? = nil, urgent: Bool = false, includeDrives: Bool = false) {
        self.limit = limit; self.concurrency = concurrency; self.enough = enough; self.deadline = deadline
        self.perSource = perSource; self.enoughMatches = enoughMatches; self.urgent = urgent; self.includeDrives = includeDrives
    }

    /// The background standby search; the viewer asking for a quality looks wider; a move with no standby searches
    /// fast: six at a time, five seconds a source, stopping at a handful of matches (diag4: 28-30 s waiting for all).
    /// The hot standby's search, from the first picture: drives included, done within 20 s.
    public static let background = SmartCandidateSearchPlan(limit: 50, concurrency: 3, enough: 4, deadline: 20, perSource: 6,
                                                            includeDrives: true)
    /// Wider, for a quality asked for or a list that gave nothing: 12 s in all, 5 s a source, stopping at 3 sure copies
    /// (diag5: 40 s for 80 sources).
    public static let requested = SmartCandidateSearchPlan(limit: 80, concurrency: 8, enough: 3, deadline: 12, perSource: 5,
                                                           includeDrives: true)
    public static let urgent = SmartCandidateSearchPlan(limit: 40, concurrency: 8, enough: 3, deadline: 10, perSource: 5,
                                                        enoughMatches: 6, urgent: true, includeDrives: true)

    public struct Order: Equatable, Sendable {
        public var keys: [String]
        public var skippedDrives: Int
        public var skippedCooling: Int
    }

    /// The keys to ask, best first: drives and sources in a search cooldown left out, at most `limit`.
    public func order(_ sources: [Source]) -> Order {
        var drives = 0, cooling = 0
        var kept: [Source] = []
        for source in sources {
            if source.isDrive && !includeDrives { drives += 1; continue }
            if source.coolingDown { cooling += 1; continue }
            kept.append(source)
        }
        kept.sort { a, b in
            // Within 5 points the viewer's order decides: scores that close are noise.
            let x = Int(a.score / 5), y = Int(b.score / 5)
            if x != y { return x > y }
            return a.position < b.position
        }
        return Order(keys: kept.prefix(limit).map(\.key), skippedDrives: drives, skippedCooling: cooling)
    }

    public func shouldStop(decisive: Int, matches: Int = 0) -> Bool {
        if decisive >= enough { return true }
        if let enoughMatches, matches >= enoughMatches { return true }
        return false
    }
}

/// Next-episode preselect: near the end of an episode the next one's best source is prepared, so it starts there.
public enum SmartNextEpisode {
    public static let lead: TimeInterval = 120
    /// Episodes shorter than this (clips, shorts) aren't prepared for.
    public static let shortest: TimeInterval = 300

    public static func shouldPrepare(position: Double, duration: Double) -> Bool {
        guard duration.isFinite, position.isFinite, duration >= shortest, position > 0 else { return false }
        return duration - position <= lead || position / duration >= 0.9
    }
}

/// Keeps smart source's background plugin calls (its search, detail reads and probes) out of the viewer's way: while
/// the viewer searches, background work waits; and smart source never holds more than `backgroundWidth` (background)
/// or `urgentWidth` (a move that needs a copy now) of the plugin runtime's slots, which the viewer's own detail and
/// play calls share (diag4: smart calls filled the interactive lane and the viewer's play waited 14-19 s).
public final class SmartPluginGate: @unchecked Sendable {
    public static let shared = SmartPluginGate()
    public static let backgroundWidth = 1
    /// The plugin runtime has two interactive slots: a move never takes both while the viewer is using the app.
    public static let urgentWidth = 2
    /// Marks smart source's own plugin calls, so a catalog call without it reads as the viewer acting
    /// (`CatalogClient` calls `userActed`), and background work steps aside (diag5: rejected busy ×38).
    @TaskLocal public static var smartCall = false
    /// After the viewer's search ends, background work waits this long more (they often open a result next).
    public static let userQuiet: TimeInterval = 8

    private let lock = NSLock()
    private var running = 0
    private var userSearches = 0
    private var userLast = Date.distantPast

    public init() {}

    public func userSearchBegan(now: Date = Date()) { lock.lock(); userSearches += 1; userLast = now; lock.unlock() }
    public func userSearchEnded(now: Date = Date()) { lock.lock(); userSearches = max(0, userSearches - 1); userLast = now; lock.unlock() }
    /// The viewer opened a title or an episode: background work steps aside for a moment.
    public func userActed(now: Date = Date()) { lock.lock(); userLast = now; lock.unlock() }

    /// Whether a call may start now (and takes the slot when it may).
    public func tryEnter(urgent: Bool, now: Date = Date()) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let busy = userSearches > 0 || now.timeIntervalSince(userLast) < Self.userQuiet
        if !urgent, busy { return false }
        // The viewer is opening something: a move keeps one slot, the other is theirs.
        let width = urgent ? (busy ? 1 : Self.urgentWidth) : Self.backgroundWidth
        guard running < width else { return false }
        running += 1
        return true
    }

    public func leave() { lock.lock(); running = max(0, running - 1); lock.unlock() }

    public var userBusy: Bool { lock.lock(); defer { lock.unlock() }; return userSearches > 0 || Date().timeIntervalSince(userLast) < Self.userQuiet }

    /// Waits while the viewer searches (background work only).
    public func waitForUser() async {
        while userBusy {
            if Task.isCancelled { return }
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    /// Runs `work` once a slot is free (polling every quarter second); cancellation gives up the wait.
    public func run<T>(urgent: Bool, _ work: () async throws -> T) async throws -> T {
        while !tryEnter(urgent: urgent) {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(250))
        }
        defer { leave() }
        return try await Self.$smartCall.withValue(true) { try await work() }
    }
}

/// A source's name as the sources list writes it, split into its tag and its name: "「盘」虎斑" is the tag 盘 and the
/// name 虎斑, so a notice shows the tag as a badge rather than brackets.
public enum SmartSourceLabel {
    public static func split(_ name: String) -> (badge: String?, name: String) {
        let text = name.trimmingCharacters(in: .whitespaces)
        let pairs: [(Character, Character)] = [("「", "」"), ("【", "】"), ("[", "]"), ("(", ")"), ("（", "）"), ("『", "』")]
        guard let first = text.first, let pair = pairs.first(where: { $0.0 == first }),
              let close = text.firstIndex(of: pair.1) else { return (nil, text) }
        let badge = String(text[text.index(after: text.startIndex)..<close]).trimmingCharacters(in: .whitespaces)
        let rest = String(text[text.index(after: close)...]).trimmingCharacters(in: .whitespaces)
        guard !badge.isEmpty, badge.count <= 4, !rest.isEmpty else { return (nil, text) }
        return (badge, rest)
    }
}
