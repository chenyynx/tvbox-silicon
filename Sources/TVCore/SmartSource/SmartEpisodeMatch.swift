import Foundation

/// Which of another copy's episodes is surely the one playing, for smart source's probes and moves. Stricter than Change
/// Source's mapping (`SourceSwitch.episode`): a variety show's dated episodes ("20261210下", "2026-12-11 加更版") match by
/// date, part (上/中/下) and cut (加更, 纯享, 沉浸版…); a numbered episode also by its part ("第08期（下）" is not
/// "第08期（上）"); and a match by place in the list is only taken when both lists hold the same episodes. Anything
/// doubtful is nil: smart source never moves to an episode it isn't sure of.
public enum SmartEpisodeMatch {
    public typealias Item = SmartEpisodeMap.Item

    /// What identifies an episode by name.
    public struct Key: Equatable, Sendable {
        /// "yyyymmdd" for a dated episode.
        public var date: String?
        public var number: Int?
        /// 上 1, 中 2, 下 3.
        public var part: Int?
        /// Cuts named beside it: 加更, 纯享, 沉浸, 会员, 精华, 未播, 超前, 直拍.
        public var cuts: Set<String>
    }

    static let dated = try! NSRegularExpression(pattern: #"(?<![0-9])(20\d{2})[-./年]?(0[1-9]|1[0-2])[-./月]?(0[1-9]|[12]\d|3[01])(?![0-9])"#)
    static let partWords = try! NSRegularExpression(pattern:
        #"[（(\[【]\s*([上中下])\s*(?:[篇集期部])?\s*[）)\]】]|(?:[期版篇集]|\d)\s*([上中下])(?:[篇集部])?(?![\p{Han}])|^\s*([上中下])\s*[篇集]?\s*$|[\s.·_-]([上中下])[篇集]?(?![\p{Han}])"#)
    static let cutWords = ["加更", "纯享", "純享", "沉浸", "会员", "會員", "精华", "精華", "未播", "超前", "直拍", "陪看", "花絮"]

    public static func key(_ name: String) -> Key {
        let range = NSRange(name.startIndex..., in: name)
        var date: String?
        var rest = name
        if let match = dated.firstMatch(in: name, range: range),
           let y = Range(match.range(at: 1), in: name), let m = Range(match.range(at: 2), in: name),
           let d = Range(match.range(at: 3), in: name), let whole = Range(match.range, in: name) {
            date = String(name[y]) + String(name[m]) + String(name[d])
            rest = name.replacingCharacters(in: whole, with: " ")
        }
        var part: Int?
        let restRange = NSRange(rest.startIndex..., in: rest)
        if let match = partWords.firstMatch(in: rest, range: restRange) {
            for group in 1...4 {
                if let r = Range(match.range(at: group), in: rest) {
                    part = ["上": 1, "中": 2, "下": 3][String(rest[r])]
                    break
                }
            }
        }
        var cuts = Set<String>()
        for word in cutWords where name.contains(word) {
            cuts.insert(word.replacingOccurrences(of: "純", with: "纯").replacingOccurrences(of: "會", with: "会")
                .replacingOccurrences(of: "華", with: "华"))
        }
        let number: Int? = date == nil ? SmartEpisode.episode(name) : nil
        return Key(date: date, number: number, part: part, cuts: cuts)
    }

    /// The index in `theirs` of the episode playing, or nil when no episode there is surely it.
    public static func index(current: Item, playing: [Item], theirs: [Item]) -> Int? {
        guard !theirs.isEmpty else { return nil }
        let line = playing.filter { $0.flag == current.flag && !SmartEpisode.isExtra($0.name) }
        let mine = key(current.name)
        if let date = mine.date {
            // A dated episode: the same date, part and cuts, or nothing (their list numbers by 期 or by place: a guess).
            let hits = theirs.indices.filter { i in
                let theirKey = key(theirs[i].name)
                return theirKey.date == date && theirKey.part == mine.part && theirKey.cuts == mine.cuts
            }
            return hits.first
        }
        // A film (one feature on the playing line, or one on each of their lines): the film mapping.
        var perLine: [String: Int] = [:]
        for item in theirs where !SmartEpisode.isExtra(item.name) { perLine[item.flag, default: 0] += 1 }
        let theirsAreFilm = !perLine.isEmpty && perLine.values.allSatisfy { $0 <= 1 }
        if line.count <= 1 || (mine.number == nil && theirsAreFilm) {
            return SmartEpisodeMap.counterpart(current: current, playing: playing, theirs: theirs)
        }
        if let number = mine.number {
            let numbered = theirs.indices.filter { key(theirs[$0].name).number != nil }
            if !numbered.isEmpty {
                let hits = numbered.filter { i in
                    let theirKey = key(theirs[i].name)
                    return theirKey.number == number && theirKey.part == mine.part && theirKey.cuts == mine.cuts
                }
                return hits.first
            }
        }
        // No number on either side to go by: the same place, only when their first line holds the same episodes.
        guard mine.number == nil || theirs.allSatisfy({ key($0.name).number == nil && key($0.name).date == nil }) else { return nil }
        guard let first = theirs.first?.flag else { return nil }
        let other = theirs.indices.filter { theirs[$0].flag == first && !SmartEpisode.isExtra(theirs[$0].name) }
        guard other.count == line.count, let position = line.firstIndex(of: current) else { return nil }
        // Dated episodes there and none here (or the other way round) are different lists.
        if other.contains(where: { key(theirs[$0].name).date != nil }) { return nil }
        return other[position]
    }

    /// Whether `theirs` holds the episode playing; nil when its name gives nothing to compare.
    public static func holds(_ current: String, in theirs: [String]) -> Bool? {
        let mine = key(current)
        if let date = mine.date {
            let keys = theirs.map(key)
            guard keys.contains(where: { $0.date != nil }) else { return nil }
            return keys.contains { $0.date == date && $0.part == mine.part && $0.cuts == mine.cuts }
        }
        return SmartEpisodeMap.holds(current, in: theirs)
    }
}
