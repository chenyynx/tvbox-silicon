import Foundation

/// The connection a measurement was made on: a source fast on Wi-Fi can crawl on cellular, so each is scored on its own
/// history when there is enough of it.
public enum SmartNetwork: String, Codable, Sendable, CaseIterable { case wifi, cellular, wired, unknown }

/// Evenings (19:00 to 01:00 local) are when shared hosts slow down; the rest of the day is scored apart.
public enum SmartDayPart: String, Codable, Sendable, CaseIterable {
    case offPeak, peak

    public init(date: Date, calendar: Calendar = .current) {
        let hour = calendar.component(.hour, from: date)
        self = (hour >= 19 || hour < 1) ? .peak : .offPeak
    }
}

public struct SmartContext: Codable, Hashable, Sendable {
    public var network: SmartNetwork
    public var dayPart: SmartDayPart
    public init(network: SmartNetwork, dayPart: SmartDayPart) { self.network = network; self.dayPart = dayPart }
    public static let unknown = SmartContext(network: .unknown, dayPart: .offPeak)
}

/// One day of what a source did in one context. Counts only; nothing about what was watched.
public struct SmartSourceDay: Codable, Equatable, Sendable {
    /// Whole days since 2001-01-01 UTC.
    public var day: Int
    public var context: SmartContext
    public var searches = 0, searchFailures = 0
    public var details = 0, detailFailures = 0
    public var starts = 0, startFailures = 0
    /// Seconds from asking to the first picture, summed over `starts - startFailures`.
    public var startSeconds = 0.0
    public var stalls = 0
    public var playSeconds = 0.0
    /// Measured download speed divided by the stream's bitrate, summed over `speedSamples`.
    public var speedRatioSum = 0.0, speedSamples = 0
    /// Ad breaks found in this source's playlists, and playlists read.
    public var adBreaks = 0, playlistsRead = 0

    public init(day: Int, context: SmartContext) { self.day = day; self.context = context }

    var requests: Int { searches + details + starts }
    var failures: Int { searchFailures + detailFailures + startFailures }
}

/// What one source has done: 90 days of daily counts, its latest outcomes, and the pictures it really played.
public struct SmartSourceRecord: Codable, Equatable, Sendable {
    public static let keptDays = 90
    public var days: [SmartSourceDay] = []
    /// Latest outcomes, newest last, at most 10: true for an answer, false for a failure.
    public var recent: [Bool] = []
    public var lastSuccess: Date?
    public var lastFailure: Date?
    /// The sharpest picture measured lately and when (a playlist probe or the player).
    public var bestQuality: SmartQuality?
    public var bestQualityAt: Date?
    /// A drive account that needs signing in (again) before this source answers.
    public var needsLogin = false
    /// A drive that serves this account transcoded copies instead of the original (free Quark or UC accounts).
    public var transcoded = false
    /// When a checkup or a background probe last asked it.
    public var lastProbe: Date?
    /// Searches that failed in a row, and when the last did (`SmartSearchCooldown`). Optional so records saved before
    /// these existed still decode.
    public var searchFailStreak: Int?
    public var lastSearchFailure: Date?
    /// The latest failures and why, newest last, at most 6 (Source Scores). Optional: older records decode.
    public var failureNotes: [SmartFailureNote]?
    /// When it last played here (Source Scores' "last played").
    public var lastPlayed: Date?

    public init() {}

    public mutating func noteFailure(_ kind: SmartFailureNote.Kind, reason: SmartFailureReason, at date: Date) {
        var notes = failureNotes ?? []
        notes.append(SmartFailureNote(at: date, kind: kind, reason: reason))
        if notes.count > 6 { notes.removeFirst(notes.count - 6) }
        failureNotes = notes
    }

    public static func dayIndex(_ date: Date) -> Int { Int((date.timeIntervalSinceReferenceDate / 86400).rounded(.down)) }

    public mutating func update(on date: Date, context: SmartContext, _ change: (inout SmartSourceDay) -> Void) {
        let index = Self.dayIndex(date)
        if let at = days.lastIndex(where: { $0.day == index && $0.context == context }) {
            change(&days[at])
        } else {
            var day = SmartSourceDay(day: index, context: context)
            change(&day)
            days.append(day)
        }
        let oldest = index - Self.keptDays
        days.removeAll { $0.day <= oldest }
    }

    public mutating func outcome(_ success: Bool, at date: Date) {
        recent.append(success)
        if recent.count > 10 { recent.removeFirst(recent.count - 10) }
        if success { lastSuccess = date; needsLogin = false } else { lastFailure = date }
    }

    public mutating func measured(_ quality: SmartQuality, at date: Date) {
        // A sharper picture replaces the record at once; a duller one only once the sharper is a month old,
        // so one 720P episode of a 4K source does not demote it.
        if let best = bestQuality, let at = bestQualityAt, best > quality, date.timeIntervalSince(at) < 30 * 86400 { return }
        bestQuality = quality; bestQualityAt = date
    }
}

/// A source's record, weighed for scoring: recent days count most (a 14-day half-life), and days measured in the
/// current context are used alone when they hold enough to judge by.
public struct SmartSourceProfile: Equatable, Sendable {
    public var requests = 0.0, failures = 0.0
    public var starts = 0.0, startFailures = 0.0, startSeconds = 0.0
    public var stalls = 0.0, playHours = 0.0
    public var speedRatio: Double?
    public var adShare = 0.0
    /// Unweighted requests in the record, for "too little data".
    public var events = 0

    public static let halfLife = 14.0
    /// Fewer weighed requests than this in the current context, and every context counts.
    static let enoughInContext = 5.0

    public init(record: SmartSourceRecord, context: SmartContext?, now: Date) {
        let today = SmartSourceRecord.dayIndex(now)
        func build(_ days: [SmartSourceDay]) -> SmartSourceProfile {
            var p = SmartSourceProfile()
            var ratioSum = 0.0, ratioWeight = 0.0, ads = 0.0, playlists = 0.0
            for day in days {
                let w = pow(0.5, Double(max(0, today - day.day)) / Self.halfLife)
                p.requests += Double(day.requests) * w
                p.failures += Double(day.failures) * w
                p.starts += Double(day.starts) * w
                p.startFailures += Double(day.startFailures) * w
                p.startSeconds += day.startSeconds * w
                p.stalls += Double(day.stalls) * w
                p.playHours += day.playSeconds / 3600 * w
                if day.speedSamples > 0 { ratioSum += day.speedRatioSum * w; ratioWeight += Double(day.speedSamples) * w }
                ads += Double(day.adBreaks) * w; playlists += Double(day.playlistsRead) * w
                p.events += day.requests
            }
            p.speedRatio = ratioWeight > 0 ? ratioSum / ratioWeight : nil
            p.adShare = playlists > 0 ? min(1, ads / playlists) : 0
            return p
        }
        if let context {
            let inContext = build(record.days.filter { $0.context == context })
            if inContext.requests >= Self.enoughInContext { self = inContext; return }
        }
        self = build(record.days)
    }

    init() {}

    public var successRate: Double? { requests > 0 ? max(0, 1 - failures / requests) : nil }
    public var averageStart: Double? {
        let started = starts - startFailures
        return started > 0.5 ? startSeconds / started : nil
    }
    public var stallsPerHour: Double? { playHours > 0.05 ? stalls / playHours : nil }
}

/// A source's score out of 100 and its parts. Quality 35, speed 25, start 15, stability 25 (Docs/smart-source.md).
public struct SmartScore: Equatable, Sendable, Comparable {
    public var total: Double
    public var quality: Double, speed: Double, start: Double, stability: Double
    /// Too few answers recorded to trust the stability part ("数据少").
    public var littleData: Bool

    public static func < (lhs: SmartScore, rhs: SmartScore) -> Bool { lhs.total < rhs.total }

    /// A new source's stability before it has answered enough.
    public static let newStability = 70.0
    /// Below this many requests a source has little data.
    public static let littleDataEvents = 5

    public static func compute(record: SmartSourceRecord, hint: SmartQuality? = nil, context: SmartContext?, now: Date) -> SmartScore {
        let profile = SmartSourceProfile(record: record, context: context, now: now)
        let measured = record.bestQuality
        let quality = (measured ?? hint ?? SmartQuality(tier: .unknown)).points

        // Speed: 1.5× the bitrate or better is full marks, half the bitrate or worse is none.
        let speed = profile.speedRatio.map { clamp(($0 - 0.5) / 1.0) * 100 } ?? 60

        // Start: a picture within a second is full marks, ten seconds or more none; failed starts weigh as ten seconds.
        var start = 60.0
        if profile.starts > 0.5 {
            let failedShare = profile.startFailures / profile.starts
            let seconds = (profile.averageStart ?? 10) * (1 - failedShare) + 10 * failedShare
            start = clamp((10 - seconds) / 9) * 100
        }

        let little = profile.events < littleDataEvents
        var stability = newStability
        if !little, let rate = profile.successRate {
            stability = rate * 100 - min(40, (profile.stallsPerHour ?? 0) * 10)
            stability = max(0, stability)
        }
        // Spliced-in ads cost up to 10 points of stability: they interrupt as a stall does.
        stability = max(0, stability - profile.adShare * 10)
        // A drive that hands this account a transcoded copy does not have the picture it lists.
        let qualityPart = record.transcoded ? min(quality, SmartQuality.Tier.fhd1080.points) : quality

        let total = qualityPart * 0.35 + speed * 0.25 + start * 0.15 + stability * 0.25
        return SmartScore(total: (total * 10).rounded() / 10, quality: qualityPart, speed: speed, start: start, stability: stability, littleData: little)
    }

    static func clamp(_ x: Double) -> Double { min(1, max(0, x)) }
}

/// The group a source is listed under in Sources, first that applies.
public enum SmartSourceClass: String, Codable, Sendable, CaseIterable {
    case dead, needsLogin, uhd4k, fhd1080, stable, normal

    /// Three latest outcomes failed and nothing answered for a week, or more than 80% failed over at least five recent
    /// requests.
    public static func classify(record: SmartSourceRecord, now: Date) -> SmartSourceClass {
        if isDead(record, now: now) { return .dead }
        if record.needsLogin { return .needsLogin }
        let monthAgo = now.addingTimeInterval(-30 * 86400)
        if let best = record.bestQuality, let at = record.bestQualityAt, at > monthAgo {
            if best.tier >= .uhd4k { return .uhd4k }
            if best.tier >= .fhd1080 { return .fhd1080 }
        }
        let profile = SmartSourceProfile(record: record, context: nil, now: now)
        if profile.events >= 10, (profile.successRate ?? 0) >= 0.9, (profile.stallsPerHour ?? 0) < 0.5 { return .stable }
        return .normal
    }

    public static func isDead(_ record: SmartSourceRecord, now: Date) -> Bool {
        // Its latest answer worked: alive, whatever came before.
        if record.recent.last == true { return false }
        let week: TimeInterval = 7 * 86400
        let answeredThisWeek = record.lastSuccess.map { now.timeIntervalSince($0) < week } ?? false
        if record.recent.count >= 3, record.recent.suffix(3).allSatisfy({ !$0 }), !answeredThisWeek { return true }
        let recentDays = record.days.filter { SmartSourceRecord.dayIndex(now) - $0.day < 7 }
        let requests = recentDays.reduce(0) { $0 + $1.requests }, failures = recentDays.reduce(0) { $0 + $1.failures }
        return requests >= 5 && Double(failures) / Double(requests) > 0.8
    }
}

/// Which lower-ranked sources a checkup also asks, so their records don't go stale behind the leaders: those not asked
/// for three days, oldest first, at most `limit`.
public enum SmartExploration {
    public static let staleAfter: TimeInterval = 3 * 86400

    public static func pick<Key>(_ candidates: [(key: Key, lastProbe: Date?)], now: Date, limit: Int = 2) -> [Key] {
        candidates
            .filter { $0.lastProbe.map { now.timeIntervalSince($0) >= staleAfter } ?? true }
            .sorted { ($0.lastProbe ?? .distantPast) < ($1.lastProbe ?? .distantPast) }
            .prefix(limit).map(\.key)
    }
}

/// One failure of a source, for Source Scores.
public struct SmartFailureNote: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case search, detail, start }
    public var at: Date
    public var kind: Kind
    public var reason: SmartFailureReason
}

/// Why a source failed, in words a viewer reads ("插件不兼容", "地址无效", "服务器错误 HTTP 405", "超时"), from the
/// error the request ended with.
public struct SmartFailureReason: Codable, Equatable, Sendable {
    public enum Category: String, Codable, Sendable {
        case pluginIncompatible, invalidAddress, serverError, timeout, needsLogin, network, noPicture, other
    }
    public var category: Category
    public var code: Int?
    public init(category: Category, code: Int? = nil) { self.category = category; self.code = code }

    public static func classify(_ text: String) -> SmartFailureReason {
        let t = text.lowercased()
        func has(_ words: String...) -> Bool { words.contains { t.contains($0) } }
        if has("noclassdeffound", "classnotfound", "pluginincompatible", "class_conversion", "exceptionininitializer",
               "nosuchmethod", "incompatible") { return .init(category: .pluginIncompatible) }
        if has("invalid url", "unsupported url", "bad url", "地址无效", "invalid address") { return .init(category: .invalidAddress) }
        if let range = t.range(of: #"http[ /]?(\d{3})"#, options: .regularExpression) {
            let digits = t[range].filter(\.isNumber)
            return .init(category: .serverError, code: Int(digits))
        }
        if has("timed out", "timeout", "took too long", "超时", "too long to respond") { return .init(category: .timeout) }
        if has("login", "登录", "sign in", "cookie") { return .init(category: .needsLogin) }
        if has("offline", "network", "connection", "socket hang up", "网络", "dns", "-1009", "-1004", "-1005") {
            return .init(category: .network)
        }
        return .init(category: .other)
    }
}

/// Sources the viewer took out of automatic moves (Source Scores › "Don't Switch to It Automatically"): smart source
/// never moves to them by itself; they still play when chosen.
public enum SmartSourceExclusions {
    static let defaultsKey = "smartSource.excluded"

    public static func isExcluded(_ key: String, defaults: UserDefaults = .standard) -> Bool {
        (defaults.stringArray(forKey: defaultsKey) ?? []).contains(key)
    }

    public static func set(_ key: String, excluded: Bool, defaults: UserDefaults = .standard) {
        var keys = Set(defaults.stringArray(forKey: defaultsKey) ?? [])
        if excluded { keys.insert(key) } else { keys.remove(key) }
        defaults.set(keys.sorted(), forKey: defaultsKey)
    }
}
