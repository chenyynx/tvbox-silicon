import Foundation

/// One title as one source lists it, reduced to what decides whether two sources have the same work.
public struct SmartWork: Hashable, Sendable {
    public var title: String
    public var year: Int?
    public var doubanID: String?
    public var tmdbID: String?
    /// The season the title names (第二季, S2); nil for a film or a show without one.
    public var season: Int?
    public var episodeCount: Int?
    /// Seconds of one episode (or the film), when a playlist was read.
    public var duration: Double?

    public init(title: String, year: Int? = nil, doubanID: String? = nil, tmdbID: String? = nil, season: Int? = nil,
                episodeCount: Int? = nil, duration: Double? = nil) {
        self.title = title; self.year = year; self.doubanID = doubanID?.nilIfBlank; self.tmdbID = tmdbID?.nilIfBlank
        self.season = season ?? SmartTitleMatch.season(in: title); self.episodeCount = episodeCount; self.duration = duration
    }

    /// The title compared across sources: no season, quality or language words, no punctuation, lowercased.
    public var key: String { SmartTitleMatch.normalize(title) }
}

/// How sure we are that two sources' titles are the same work (Docs/smart-source.md).
public enum SmartMatchLevel: Int, Comparable, Sendable {
    case none = 0
    /// The same name only: listed as candidates, never switched to on its own.
    case nameOnly = 1
    /// The same name and year, episode counts within one, durations within 3%: switched to automatically.
    case nameYear = 2
    /// The same Douban or TMDB id (and season): switched to automatically.
    case identity = 3

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    public var automatic: Bool { self >= .nameYear }
}

public enum SmartTitleMatch {
    public static func level(_ a: SmartWork, _ b: SmartWork) -> SmartMatchLevel {
        if let x = a.season, let y = b.season, x != y { return .none }
        if let x = a.doubanID, let y = b.doubanID { return x == y ? .identity : .none }
        if let x = a.tmdbID, let y = b.tmdbID { return x == y ? .identity : .none }
        guard !a.key.isEmpty, a.key == b.key else { return .none }
        if let x = a.year, let y = b.year, abs(x - y) > 1 { return .none }
        guard let x = a.year, let y = b.year, x == y else { return .nameOnly }
        if let m = a.episodeCount, let n = b.episodeCount, abs(m - n) > 1 { return .nameOnly }
        if let d = a.duration, let e = b.duration, d > 0, e > 0, abs(d - e) / max(d, e) >= 0.03 { return .nameOnly }
        return .nameYear
    }

    /// Words that describe a copy rather than the work.
    static let noise = try! NSRegularExpression(pattern:
        #"(?i)(4k|2160p?|1080[pi]?|720p?|480p?|uhd|fhd|hdr10\+?|hdr|dolby\s*vision|杜比视界|蓝光|藍光|超清|高清|标清|国语|國語|粤语|粵語|中字|双语|雙語|完结|完結|全集|未删减|未刪減|(?<![a-z0-9])(?:tc|hd)(?![a-z0-9]))"#)
    static let seasonWords = try! NSRegularExpression(pattern:
        #"(?i)第\s*([0-9一二三四五六七八九十两]+)\s*[季部]|\bs(?:eason)?\s*0*([0-9]{1,2})\b"#)

    public static func normalize(_ title: String) -> String {
        var text = title.precomposedStringWithCompatibilityMapping
        for pattern in [seasonWords, noise] {
            text = pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
        }
        func letters(_ text: String) -> String { String(text.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }) }
        // Brackets hold notes ([更新至10集], (2024)); what is left is the name, unless the name itself is bracketed (《三体》).
        let unbracketed = letters(text.replacingOccurrences(of: #"[\[\(（【「][^\]\)）】」]*[\]\)）】」]"#, with: " ", options: .regularExpression))
        return unbracketed.isEmpty ? letters(text) : unbracketed
    }

    public static func season(in title: String) -> Int? {
        let range = NSRange(title.startIndex..., in: title)
        guard let match = seasonWords.firstMatch(in: title, range: range) else { return nil }
        for group in 1...2 {
            if let r = Range(match.range(at: group), in: title) { return SmartEpisode.number(String(title[r])) }
        }
        return nil
    }
}

/// An episode's number from its name as sources write it: 第3集, EP03, S01E03, 03, 三; nil for a trailer or an extra.
public enum SmartEpisode {
    static let extras = try! NSRegularExpression(pattern: #"(?i)预告|預告|花絮|彩蛋|片花|特辑|特輯|幕后|幕後|trailer|teaser|making|preview"#)
    static let marked = try! NSRegularExpression(pattern:
        #"(?i)s\d{1,2}\s*e(?:p)?\s*(\d{1,4})|\bep?\s*(\d{1,4})\b|第\s*([0-9一二三四五六七八九十百零两]+)\s*[集话話回期]"#)

    public static func isExtra(_ name: String) -> Bool {
        extras.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil
    }

    public static func episode(_ name: String) -> Int? {
        guard !isExtra(name) else { return nil }
        let range = NSRange(name.startIndex..., in: name)
        if let match = marked.firstMatch(in: name, range: range) {
            for group in 1...3 { if let r = Range(match.range(at: group), in: name) { return number(String(name[r])) } }
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = Int(trimmed), value >= 0, value < 10000 { return value }
        // "01 4K", "12.mp4": a leading number alone.
        if let lead = trimmed.range(of: #"^\d{1,4}(?=\D)"#, options: .regularExpression), let value = Int(trimmed[lead]) { return value }
        return number(trimmed)
    }

    /// 12, 十二, 二十三, 一百零五, 两.
    public static func number(_ text: String) -> Int? {
        if let value = Int(text) { return value }
        let digits: [Character: Int] = ["零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4, "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]
        guard !text.isEmpty, text.allSatisfy({ digits[$0] != nil || $0 == "十" || $0 == "百" }) else { return nil }
        var total = 0, current = 0
        for character in text {
            if let d = digits[character] { current = d }
            else if character == "十" { total += max(current, 1) * 10; current = 0 }
            else if character == "百" { total += max(current, 1) * 100; current = 0 }
        }
        return total + current
    }

    /// The index in `names` of the episode numbered like `name`, else at the same position when the lists are the same
    /// length less trailers. Nil when neither tells.
    public static func counterpart(of index: Int, in from: [String], among to: [String]) -> Int? {
        guard from.indices.contains(index) else { return nil }
        if let wanted = episode(from[index]) {
            let found = to.indices.filter { episode(to[$0]) == wanted }
            if found.count == 1 { return found[0] }
        }
        let a = from.indices.filter { !isExtra(from[$0]) }, b = to.indices.filter { !isExtra(to[$0]) }
        guard a.count == b.count, let position = a.firstIndex(of: index) else { return nil }
        return b[position]
    }
}

extension String {
    var nilIfBlank: String? { trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self }
}
