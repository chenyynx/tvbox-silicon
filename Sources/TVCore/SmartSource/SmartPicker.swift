import Foundation

/// One source's copy of the title being picked for, with what its record and a probe say.
public struct SmartCandidate: Identifiable, Equatable, Sendable {
    public var id: String
    public var match: SmartMatchLevel
    public var score: SmartScore
    /// The variants a probe of its playlist found, sharpest first; empty when it wasn't probed (or isn't HLS).
    public var variants: [SmartQuality]
    /// The picture its name or record suggests, when nothing was probed.
    public var hint: SmartQuality?
    /// Bits per second a probe downloaded one of its segments at.
    public var measuredSpeed: Double?
    public var isDrive: Bool
    public var unavailable: Bool

    public init(id: String, match: SmartMatchLevel, score: SmartScore, variants: [SmartQuality] = [], hint: SmartQuality? = nil,
                measuredSpeed: Double? = nil, isDrive: Bool = false, unavailable: Bool = false) {
        self.id = id; self.match = match; self.score = score; self.variants = variants; self.hint = hint
        self.measuredSpeed = measuredSpeed; self.isDrive = isDrive; self.unavailable = unavailable
    }

    /// The sharpest picture it offers.
    public var best: SmartQuality? { variants.first ?? hint }
}

public struct SmartPick: Equatable, Sendable {
    public var candidate: SmartCandidate
    /// The variant to play; nil to let the player choose among them.
    public var variant: SmartQuality?
    public var reason: Reason

    public enum Reason: String, Sendable {
        case sharpestThatFits, sharpest, smoothest, lockedQuality, onlyChoice
    }
}

/// Orders a title's sources and picks the one to play (Docs/smart-source.md). Drive sources compete on their data like
/// any other; candidates matched by name only are never picked.
public enum SmartPicker {
    /// Adaptive mode wants this much download speed over the stream's bitrate.
    public static let headroom = 1.2

    public struct Result: Equatable, Sendable {
        /// Automatic candidates, best first.
        public var ranked: [SmartPick]
        /// Matched by name only: shown apart, picked only by hand.
        public var uncertain: [SmartCandidate]
        /// Nothing of the locked quality exists; the ranking ignores the lock.
        public var lockUnavailable: Bool
        public var chosen: SmartPick? { ranked.first }
    }

    /// `bandwidth`: the connection's recent download speed in bits per second, used for a candidate not probed.
    public static func rank(_ candidates: [SmartCandidate], mode: SmartPickMode, choice: QualityChoice = .automatic,
                            bandwidth: Double? = nil) -> Result {
        let usable = candidates.filter { !$0.unavailable && $0.match.automatic }
        let uncertain = candidates.filter { !$0.unavailable && !$0.match.automatic && $0.match != .none }
            .sorted { $0.score > $1.score }

        if let tier = choice.tier {
            let holding = usable.compactMap { c -> SmartPick? in
                let variant = c.variants.first { $0.tier == tier } ?? ((c.variants.isEmpty && c.hint?.tier == tier) ? c.hint : nil)
                return variant.map { SmartPick(candidate: c, variant: c.variants.isEmpty ? nil : $0, reason: .lockedQuality) }
            }
            if !holding.isEmpty {
                // Every one holds the tier asked for: the connection no longer decides, the record does.
                let ordered = holding.sorted { order($0, $1, mode: mode == .smooth ? .smooth : .quality, bandwidth: bandwidth) }
                return Result(ranked: ordered, uncertain: uncertain, lockUnavailable: false)
            }
            var result = rank(candidates, mode: mode, choice: .automatic, bandwidth: bandwidth)
            result.lockUnavailable = true
            return result
        }

        let picks = usable.map { c -> SmartPick in
            switch mode {
            case .quality: return SmartPick(candidate: c, variant: c.variants.first, reason: .sharpest)
            case .smooth: return SmartPick(candidate: c, variant: nil, reason: .smoothest)
            case .adaptive:
                guard let speed = c.measuredSpeed ?? bandwidth else { return SmartPick(candidate: c, variant: nil, reason: .sharpest) }
                let fitting = c.variants.first { ($0.bitrate ?? 0) * headroom <= speed }
                return SmartPick(candidate: c, variant: fitting ?? c.variants.last, reason: fitting == nil && !c.variants.isEmpty ? .smoothest : .sharpestThatFits)
            }
        }
        var ordered = picks.sorted { order($0, $1, mode: mode, bandwidth: bandwidth) }
        if ordered.count == 1 { ordered[0].reason = .onlyChoice }
        return Result(ranked: ordered, uncertain: uncertain, lockUnavailable: false)
    }

    static func smoothness(_ s: SmartScore) -> Double { s.speed * 0.4 + s.start * 0.2 + s.stability * 0.4 }

    /// Whether `a` plays before `b`.
    static func order(_ a: SmartPick, _ b: SmartPick, mode: SmartPickMode, bandwidth: Double?) -> Bool {
        let qa = a.variant ?? a.candidate.best, qb = b.variant ?? b.candidate.best
        let tierA = qa?.tier ?? .unknown, tierB = qb?.tier ?? .unknown
        switch mode {
        case .smooth:
            // In steps of 5 points: closer than that counts as equal, and the order stays consistent.
            let x = Int(smoothness(a.candidate.score) / 5), y = Int(smoothness(b.candidate.score) / 5)
            if x != y { return x > y }
            if tierA != tierB { return tierA > tierB }
            return a.candidate.score.total > b.candidate.score.total
        case .quality:
            if let qa, let qb, qa.tier != qb.tier || (qa.range == .sdr) != (qb.range == .sdr) { return qa > qb }
            if tierA != tierB { return tierA > tierB }
            return a.candidate.score.total > b.candidate.score.total
        case .adaptive:
            // A candidate whose chosen variant fits the connection beats one that doesn't, then the sharper wins.
            let fitsA = fits(a, bandwidth: bandwidth), fitsB = fits(b, bandwidth: bandwidth)
            if fitsA != fitsB { return fitsA }
            if tierA != tierB { return tierA > tierB }
            if let qa, let qb, (qa.range == .sdr) != (qb.range == .sdr) { return qb.range == .sdr }
            return a.candidate.score.total > b.candidate.score.total
        }
    }

    public static func fits(_ pick: SmartPick, bandwidth: Double?) -> Bool {
        guard let speed = pick.candidate.measuredSpeed ?? bandwidth else { return true }
        guard let bitrate = (pick.variant ?? pick.candidate.best)?.bitrate else { return pick.candidate.score.speed >= 50 }
        return bitrate * headroom <= speed
    }
}

/// When to leave the playing source for another (Docs/smart-source.md, phase 3). Fed what the player reports; pure.
public struct SmartSwitchPolicy: Sendable {
    public enum Reason: String, Codable, Sendable { case failed, stalls, longStall, slowDownload }
    public enum Decision: Equatable, Sendable {
        case stay
        /// Prepare (or refresh) a standby source now.
        case prepareStandby
        case switchNow(Reason)
        /// Three automatic switches this episode already: show the list instead.
        case askUser(Reason)
    }

    public static let stableBeforeStandby: TimeInterval = 30
    public static let standbyRefresh: TimeInterval = 600
    public static let stallWindow: TimeInterval = 60
    public static let longStall: TimeInterval = 8
    public static let slowFor: TimeInterval = 20
    public static let maxAutomatic = 3

    public private(set) var switches = 0
    var playingSince: Date?
    var stalls: [Date] = []
    var stallStarted: Date?
    var slowSince: Date?
    var standbyAt: Date?

    public init() {}

    /// A new episode: the switch count and history start over.
    public mutating func reset() { self = SmartSwitchPolicy() }

    /// The player began (or resumed) playing on a source.
    public mutating func started(at now: Date) { playingSince = now; stalls = []; stallStarted = nil; slowSince = nil; standbyAt = nil }

    /// The player waits for data.
    public mutating func stallBegan(at now: Date) -> Decision {
        stallStarted = now
        stalls = stalls.filter { now.timeIntervalSince($0) < Self.stallWindow } + [now]
        return stalls.count >= 2 ? decide(.stalls) : .stay
    }

    public mutating func stallEnded(at now: Date) { stallStarted = nil }

    /// The current item failed to play on.
    public mutating func failed() -> Decision { decide(.failed) }

    /// A periodic report while playing: the download speed and the stream's bitrate, in bits per second.
    public mutating func tick(at now: Date, throughput: Double?, bitrate: Double?) -> Decision {
        if let began = stallStarted, now.timeIntervalSince(began) > Self.longStall { stallStarted = nil; return decide(.longStall) }
        if let throughput, let bitrate, bitrate > 0, throughput < bitrate {
            if let since = slowSince { if now.timeIntervalSince(since) >= Self.slowFor { slowSince = nil; return decide(.slowDownload) } }
            else { slowSince = now }
        } else { slowSince = nil }
        if let since = playingSince, stallStarted == nil, now.timeIntervalSince(since) >= Self.stableBeforeStandby {
            if standbyAt.map({ now.timeIntervalSince($0) >= Self.standbyRefresh }) ?? true { standbyAt = now; return .prepareStandby }
        }
        return .stay
    }

    mutating func decide(_ reason: Reason) -> Decision {
        guard switches < Self.maxAutomatic else { return .askUser(reason) }
        switches += 1
        playingSince = nil; stalls = []; stallStarted = nil; slowSince = nil; standbyAt = nil
        return .switchNow(reason)
    }

    /// Test mode (Settings › Smart Source): acts out a trigger, counted as a real one would be.
    public mutating func simulate(_ reason: Reason) -> Decision { decide(reason) }

    /// The user undid an automatic switch: it doesn't count.
    public mutating func undone() { switches = max(0, switches - 1) }

    /// A `.switchNow` that moved nothing (switching off, no standby, another move under way): it doesn't count, and
    /// this source is watched again from now.
    public mutating func notSwitched(at now: Date) { switches = max(0, switches - 1); started(at: now) }
}

/// Where to start the other source so the episode carries on (Docs/smart-source.md).
public enum ResumeMapping {
    public enum Result: Equatable, Sendable {
        /// Start here; `estimated` shows a toast saying the position is approximate.
        case seek(Double, estimated: Bool)
        /// The copies differ too much to guess: let the user choose.
        case ask
    }

    public static func position(_ time: Double, from: Double?, to: Double?, alignment: SegmentAlignment.Match = .none) -> Result {
        if case .exact(let mapped) = alignment { return .seek(max(0, mapped - 1), estimated: false) }
        guard let from, let to, from > 0, to > 0 else { return .seek(max(0, time - 3), estimated: false) }
        let difference = abs(from - to) / max(from, to)
        if difference < 0.01 { return .seek(min(max(0, time - 3), to), estimated: false) }
        if difference <= 0.03 {
            // The extra length is most often an intro or an ad: assume it sits before the moment, proportionally.
            let mapped = time * to / from
            return .seek(min(max(0, mapped - 8), to), estimated: true)
        }
        return .ask
    }
}
