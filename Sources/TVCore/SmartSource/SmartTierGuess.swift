import Foundation

/// The picture tier of a copy when nothing has been measured yet: read from what its line, episode and title are named
/// ("4K", "蓝光", "1080P", "超清") and from a master playlist's RESOLUTION. A measurement (a probe of this copy, or the
/// picture the player showed) always wins over a guess (Docs/smart-source.md, "tier without data").
public enum SmartTierGuess {
    /// Where a tier came from, strongest first.
    public enum Basis: Int, Comparable, Sendable {
        case none = 0, sourceRecord = 1, lineHistory = 2, name = 3, fileName = 4, probed = 5, playlist = 6, measured = 7
        public static func < (lhs: Basis, rhs: Basis) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public struct Guess: Equatable, Sendable {
        public var tier: SmartQuality.Tier
        public var basis: Basis
        public init(tier: SmartQuality.Tier, basis: Basis) { self.tier = tier; self.basis = basis }
        public static let unknown = Guess(tier: .unknown, basis: .none)
    }

    // Order matters: the sharpest word in a name wins ("蓝光4K" is 4K, "4K 1080P可选" is 4K).
    private static let patterns: [(tier: SmartQuality.Tier, regex: NSRegularExpression)] = [
        // A number glued to letters still states a tier ("VIP4K", "HD1080P", "1920x1080"); only another digit before
        // it makes it part of something else ("14K").
        (.uhd4k, try! NSRegularExpression(pattern: #"(?i)(?<![0-9])(4k|2160[pi]?)(?![0-9集话話回期])|(?<![0-9a-z])(uhd)(?![0-9a-z])|超高清|蓝光\s*4k|藍光\s*4k|原盘4k"#)),
        (.qhd2k, try! NSRegularExpression(pattern: #"(?i)(?<![0-9])(2k|1440[pi]?)(?![0-9a-z集话話回期])|(?<![0-9a-z])(qhd)(?![0-9a-z])"#)),
        (.fhd1080, try! NSRegularExpression(pattern: #"(?i)(?<![0-9])(1080[pi]?)(?![0-9集话話回期])|(?<![0-9a-z])(fhd|bluray|blu-ray|bdrip)(?![0-9a-z])|蓝光|藍光|原盘|原盤|全高清"#)),
        (.hd720, try! NSRegularExpression(pattern: #"(?i)(?<![0-9])(720[pi]?)(?![0-9a-z集话話回期])|(?<![0-9a-z])(hd)(?![0-9a-z])|超清|高清"#)),
        (.sd, try! NSRegularExpression(pattern: #"(?i)(?<![0-9a-z])(480[pi]?|360[pi]?|540[pi]?|sd)(?![0-9a-z集话話回期])|标清|標清|流畅|流暢"#)),
    ]

    /// The tier one name states; `.unknown` when it states none.
    public static func tier(inName name: String) -> SmartQuality.Tier {
        let range = NSRange(name.startIndex..., in: name)
        for entry in patterns where entry.regex.firstMatch(in: name, range: range) != nil { return entry.tier }
        return .unknown
    }

    /// The sharpest tier any of the names state.
    public static func tier(inNames names: [String]) -> SmartQuality.Tier {
        var best = SmartQuality.Tier.unknown
        for name in names {
            let tier = tier(inName: name)
            if tier > best { best = tier }
            if best == .uhd4k { break }
        }
        return best
    }

    /// The sharpest variant a master playlist states a RESOLUTION for; `.unknown` for a media playlist or none stated.
    public static func tier(inPlaylist text: String) -> SmartQuality.Tier {
        guard SmartHLS.isMaster(text) else { return .unknown }
        var best = SmartQuality.Tier.unknown
        for variant in SmartHLS.variants(text) {
            let tier = SmartQuality.Tier(width: variant.width, height: variant.height)
            if tier > best { best = tier }
        }
        return best
    }

    /// The tier to go by: `measured` (this copy probed or shown) over a master playlist's RESOLUTION over the names,
    /// and the source's own record (what it served other titles in) only when nothing about this copy says anything.
    public static func resolve(measured: SmartQuality.Tier? = nil, playlist: String? = nil, names: [String] = [],
                               sourceRecord: SmartQuality.Tier? = nil) -> Guess {
        if let measured, measured != .unknown { return Guess(tier: measured, basis: .measured) }
        if let playlist {
            let tier = tier(inPlaylist: playlist)
            if tier != .unknown { return Guess(tier: tier, basis: .playlist) }
        }
        let named = tier(inNames: names)
        if named != .unknown { return Guess(tier: named, basis: .name) }
        if let sourceRecord, sourceRecord != .unknown { return Guess(tier: sourceRecord, basis: .sourceRecord) }
        return .unknown
    }
}

extension SmartTierGuess {
    /// A line's name as compared across titles: case, spaces and punctuation left out ("超级无敌4K" is "超级无敌4k").
    public static func lineIdentity(_ line: String) -> String {
        String(line.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    private static let tokens: [(tier: SmartQuality.Tier, regex: NSRegularExpression)] = [
        (.uhd4k, try! NSRegularExpression(pattern: #"(?i)(?<![0-9])(4k|2160[pi])(?![0-9集话話回期])|(?<![0-9a-z])uhd(?![0-9a-z])"#)),
        (.qhd2k, try! NSRegularExpression(pattern: #"(?i)(?<![0-9])(1440[pi])(?![0-9])"#)),
        (.fhd1080, try! NSRegularExpression(pattern: #"(?i)(?<![0-9])(1080[pi])(?![0-9])"#)),
        (.hd720, try! NSRegularExpression(pattern: #"(?i)(?<![0-9])(720[pi])(?![0-9])"#)),
        (.sd, try! NSRegularExpression(pattern: #"(?i)(?<![0-9])(480[pi]|360[pi]|540[pi])(?![0-9])"#)),
    ]

    /// The tier a file name states by resolution ("2160p", "1080p", "4K"), not by words like 高清 an episode is called.
    public static func resolutionToken(in name: String) -> SmartQuality.Tier {
        let range = NSRange(name.startIndex..., in: name)
        for entry in tokens where entry.regex.firstMatch(in: name, range: range) != nil { return entry.tier }
        return .unknown
    }

    /// What is known about one copy (a source's episode on one of its lines), strongest first.
    public struct Evidence: Sendable {
        /// The player's picture for this title on this line of the source.
        public var measuredLine: Tier? = nil
        /// What the stream itself stated to a probe: a master's RESOLUTION or the bytes' sequence header.
        public var probed: Tier? = nil
        public var probedFromPlaylist = false
        /// The episode's own name: a drive file's "…2160p…" or "…1080p.NF.WEB-DL…".
        public var episodeName: String? = nil
        /// The player's picture for this title on another line of the source.
        public var measuredTitle: Tier? = nil
        /// The line's name ("超级无敌4k") and what that line of the source showed on any title.
        public var lineName: String? = nil
        public var lineHistory: Tier? = nil
        /// The title's own names at the source (its name, remarks): a folder holding several versions may say "4K".
        public var titleNames: [String] = []
        public init() {}
        public typealias Tier = SmartQuality.Tier
    }

    /// One copy's tier. A file's own name beats the title's and the line's; a line's name that the source's line has
    /// already shown to be lower (on any title) is taken at what it showed. The source's history on other titles
    /// never stands in for this one.
    public static func resolve(_ e: Evidence) -> Guess {
        if let t = e.measuredLine, t != .unknown { return Guess(tier: t, basis: .measured) }
        if let t = e.probed, t != .unknown { return Guess(tier: t, basis: e.probedFromPlaylist ? .playlist : .probed) }
        if let name = e.episodeName {
            let t = resolutionToken(in: name)
            if t != .unknown { return Guess(tier: t, basis: .fileName) }
        }
        if let t = e.measuredTitle, t != .unknown { return Guess(tier: t, basis: .measured) }
        let named = e.lineName.map { tier(inName: $0) } ?? .unknown
        if let history = e.lineHistory, history != .unknown, named == .unknown || history < named {
            return Guess(tier: history, basis: .lineHistory)
        }
        if named != .unknown { return Guess(tier: named, basis: .name) }
        let titled = tier(inNames: e.titleNames)
        if titled != .unknown { return Guess(tier: titled, basis: .name) }
        return .unknown
    }
}

/// The qualities a title really has across its sources, for the title page's quality chips ("4K · 3 个源").
public enum SmartQualityOptions {
    public struct Entry: Equatable, Sendable {
        public var id: String
        public var tier: SmartQuality.Tier
        public var score: Double
        public init(id: String, tier: SmartQuality.Tier, score: Double) { self.id = id; self.tier = tier; self.score = score }
    }

    public struct Option: Equatable, Sendable, Identifiable {
        public var tier: SmartQuality.Tier
        /// Sources holding the tier.
        public var count: Int
        /// The best-scored of them, which a tap plays.
        public var best: String
        public var id: Int { tier.rawValue }
    }

    /// One option per known tier, sharpest first; sources of unknown tier are left out. Ties in score keep the order
    /// given (the caller's ranking).
    public static func group(_ entries: [Entry]) -> [Option] {
        var options: [SmartQuality.Tier: Option] = [:]
        var bestScore: [SmartQuality.Tier: Double] = [:]
        for entry in entries where entry.tier != .unknown {
            if var option = options[entry.tier] {
                option.count += 1
                if entry.score > (bestScore[entry.tier] ?? -1) { option.best = entry.id; bestScore[entry.tier] = entry.score }
                options[entry.tier] = option
            } else {
                options[entry.tier] = Option(tier: entry.tier, count: 1, best: entry.id)
                bestScore[entry.tier] = entry.score
            }
        }
        return options.values.sorted { $0.tier > $1.tier }
    }

    /// The quality choice a tier locks to; 2K and SD have no lock of their own and map to none.
    public static func choice(for tier: SmartQuality.Tier) -> QualityChoice? {
        switch tier {
        case .uhd4k: QualityChoice.uhd4k
        case .fhd1080: QualityChoice.fhd1080
        case .hd720: QualityChoice.hd720
        default: nil
        }
    }
}
