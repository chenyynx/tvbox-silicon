import Foundation

/// What smart source picking reads from an HLS playlist: the variants a master offers, with their real picture, and a
/// media playlist's segments, whose durations identify one encode across sources (`SegmentAlignment`).
public enum SmartHLS {
    public struct Variant: Equatable, Sendable {
        public var uri: String
        public var bandwidth: Double
        public var averageBandwidth: Double?
        public var width: Int?, height: Int?
        public var range: SmartQuality.Range
        public var codecs: String?

        public var quality: SmartQuality {
            SmartQuality(tier: .init(width: width, height: height), range: range, bitrate: averageBandwidth ?? bandwidth,
                         codec: codecs.flatMap(SmartHLS.videoCodec))
        }
    }

    public struct Segment: Equatable, Sendable {
        public var duration: Double
        public var uri: String
        /// An `#EXT-X-DISCONTINUITY` came right before this segment.
        public var discontinuity: Bool
    }

    public struct Media: Equatable, Sendable {
        public var segments: [Segment]
        public var ended: Bool
        public var targetDuration: Double?
        /// Encryption (`#EXT-X-KEY` other than METHOD=NONE) or init sections (`#EXT-X-MAP`): segments of such a
        /// playlist can't stand in for another's.
        public var protected = false
        public var total: Double { segments.reduce(0) { $0 + $1.duration } }
    }

    public static func isMaster(_ text: String) -> Bool { text.contains("#EXT-X-STREAM-INF") }

    /// The variants of a master playlist, sharpest first; empty when the text is not one.
    public static func variants(_ text: String) -> [Variant] {
        var result: [Variant] = []
        var pending: String?
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXT-X-STREAM-INF:") { pending = String(line.dropFirst("#EXT-X-STREAM-INF:".count)); continue }
            guard let attributes = pending, !line.isEmpty, !line.hasPrefix("#") else { continue }
            pending = nil
            let a = Self.attributes(attributes)
            let resolution = a["RESOLUTION"]?.lowercased().split(separator: "x").compactMap { Int($0) }
            let range: SmartQuality.Range
            let codecs = a["CODECS"]
            if let codecs, codecs.range(of: #"(dvh1|dvhe|dav1)"#, options: [.regularExpression, .caseInsensitive]) != nil { range = .dolbyVision }
            else if let video = a["VIDEO-RANGE"]?.uppercased(), video == "PQ" || video == "HLG" { range = .hdr }
            else { range = .sdr }
            result.append(Variant(uri: line, bandwidth: Double(a["BANDWIDTH"] ?? "") ?? 0, averageBandwidth: Double(a["AVERAGE-BANDWIDTH"] ?? ""),
                                  width: resolution?.count == 2 ? resolution?[0] : nil, height: resolution?.count == 2 ? resolution?[1] : nil,
                                  range: range, codecs: codecs))
        }
        return result.sorted { $0.quality > $1.quality }
    }

    /// A media playlist's segments; nil when the text has none (a master, or not a playlist).
    public static func media(_ text: String) -> Media? {
        guard text.contains("#EXTINF") else { return nil }
        var segments: [Segment] = [], duration: Double?, discontinuity = false, target: Double?, protected = false
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#EXTINF:") {
                let value = line.dropFirst("#EXTINF:".count).prefix { $0 != "," }
                duration = Double(value.trimmingCharacters(in: .whitespaces))
            } else if line == "#EXT-X-DISCONTINUITY" {
                discontinuity = true
            } else if line.hasPrefix("#EXT-X-KEY:") && !line.uppercased().contains("METHOD=NONE") || line.hasPrefix("#EXT-X-MAP:") {
                protected = true
            } else if line.hasPrefix("#EXT-X-TARGETDURATION:") {
                target = Double(line.dropFirst("#EXT-X-TARGETDURATION:".count))
            } else if !line.isEmpty, !line.hasPrefix("#"), let length = duration {
                segments.append(Segment(duration: length, uri: line, discontinuity: discontinuity))
                duration = nil; discontinuity = false
            }
        }
        guard !segments.isEmpty else { return nil }
        return Media(segments: segments, ended: text.contains("#EXT-X-ENDLIST"), targetDuration: target, protected: protected)
    }

    /// Runs of segments between discontinuities that look spliced in: short (under 60 s together), not the first or the
    /// last run, and served from a different folder or host than most of the film. Indexes into `media.segments`.
    public static func adRuns(_ media: Media, base: URL?) -> [Range<Int>] {
        var runs: [Range<Int>] = [], start = 0
        for (index, segment) in media.segments.enumerated() where segment.discontinuity && index > start {
            runs.append(start..<index); start = index
        }
        runs.append(start..<media.segments.count)
        guard runs.count >= 3 else { return [] }
        func family(_ uri: String) -> String {
            let url = URL(string: uri, relativeTo: base)?.absoluteURL
            return (url?.host ?? "") + "/" + (url?.deletingLastPathComponent().path ?? "")
        }
        var counts: [String: Int] = [:]
        for segment in media.segments { counts[family(segment.uri), default: 0] += 1 }
        let main = counts.max { $0.value < $1.value }?.key
        return runs.dropFirst().dropLast().filter { run in
            let length = media.segments[run].reduce(0) { $0 + $1.duration }
            let families = Set(media.segments[run].map { family($0.uri) })
            return length < 60 && !families.contains(where: { $0 == main })
        }
    }

    /// The segments that are the film, ad runs left out.
    public static func content(_ media: Media, base: URL?) -> Media {
        let ads = adRuns(media, base: base)
        guard !ads.isEmpty else { return media }
        var keep = media
        keep.segments = media.segments.enumerated().filter { item in !ads.contains { $0.contains(item.offset) } }.map(\.element)
        return keep
    }

    static func attributes(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        var key = "", value = "", inKey = true, quoted = false
        func flush() {
            let k = key.trimmingCharacters(in: .whitespaces).uppercased()
            if !k.isEmpty { result[k] = value.trimmingCharacters(in: .whitespaces) }
            key = ""; value = ""; inKey = true
        }
        for character in text {
            if inKey { if character == "=" { inKey = false } else if character == "," { key = "" } else { key.append(character) }; continue }
            if character == "\"" { quoted.toggle(); continue }
            if character == "," && !quoted { flush(); continue }
            value.append(character)
        }
        flush()
        return result
    }

    /// "HEVC", "H.264", "AV1" from a CODECS list.
    static func videoCodec(_ codecs: String) -> String? {
        let list = codecs.lowercased()
        if list.contains("hvc1") || list.contains("hev1") || list.contains("dvh1") || list.contains("dvhe") { return "HEVC" }
        if list.contains("av01") || list.contains("dav1") { return "AV1" }
        if list.contains("avc1") || list.contains("avc3") { return "H.264" }
        return nil
    }
}

/// Where a moment in one source's copy of an episode falls in another's. Many sources relay the same encode: the same
/// segment durations in the same order, give or take a spliced-in ad or a different intro. Matching a run of those
/// durations finds the exact offset; without one the two are compared by their lengths only (`ResumeMapping`).
public enum SegmentAlignment {
    public enum Match: Equatable, Sendable {
        /// The same encode around this moment: the time in the other copy.
        case exact(Double)
        /// Not the same encode; nothing exact is known.
        case none
    }

    /// Durations within this many seconds are the same segment.
    static let tolerance = 0.012
    /// This many segments in a row must match, and nowhere else in the other copy.
    static let window = 6

    /// The time in `to` that shows what `time` shows in `from` (ad runs already left out of neither: they are skipped
    /// here). Both are media playlists of one episode.
    /// `uniform`: two lists of the same fixed-length segments count as one encode. Good enough to resume at the same time
    /// (the lengths agree), never to swap segments (`SmartStitch` passes false).
    public static func map(_ time: Double, from: SmartHLS.Media, to: SmartHLS.Media, uniform: Bool = true) -> Match {
        let a = from.segments.map(\.duration), b = to.segments.map(\.duration)
        guard a.count >= window, b.count >= window else { return .none }
        let startsA = starts(a), startsB = starts(b)
        // The segment playing at `time`, and a window around it that stays inside the playlist.
        let index = max(0, (startsA.lastIndex { $0 <= time + 1e-6 } ?? 0))
        // Try windows that hold the moment first, then ones nearby (a window made of identical durations can't anchor).
        let offsets = [0, -1, -2, -3, -4, -5] + Array(1...20).flatMap { [-5 - $0, $0] }
        for shift in offsets {
            let first = index + shift
            guard first >= 0, first + window <= a.count else { continue }
            let part = Array(a[first..<first + window])
            guard Set(part.map { ($0 / tolerance).rounded() }).count > 1 else { continue }
            let places = matches(part, in: b)
            if places.count == 1, let place = places.first {
                return .exact(startsB[place] + (time - startsA[first]))
            }
            if places.count > 1 { return .none }
        }
        // Every window was uniform (fixed-length segments): the same encode only when the whole lists agree.
        if uniform, a.count == b.count, zip(a, b).allSatisfy({ abs($0 - $1) <= tolerance }) { return .exact(time) }
        return .none
    }

    /// The index offset (`to` index − `from` index) of the run that anchors the two lists, found once; nil when no run
    /// of varied durations occurs once in each.
    public static func indexOffset(_ from: SmartHLS.Media, _ to: SmartHLS.Media) -> Int? {
        let x = from.segments.map(\.duration), y = to.segments.map(\.duration)
        guard x.count >= window, y.count >= window else { return nil }
        var found: Int?
        var tried = 0
        for first in stride(from: 0, through: x.count - window, by: max(1, (x.count - window) / 16)) {
            let part = Array(x[first..<first + window])
            guard Set(part.map { ($0 / tolerance).rounded() }).count > 1 else { continue }
            tried += 1
            let places = matches(part, in: y)
            if places.count == 1 {
                let offset = places[0] - first
                if let found, found != offset { return nil }
                found = offset
            }
            if tried >= 16 { break }
        }
        return found
    }

    /// Whether `a` and `b` share a run of the window's length that occurs once in each: the same encode.
    public static func sameEncode(_ a: SmartHLS.Media, _ b: SmartHLS.Media, uniform: Bool = true) -> Bool {
        let x = a.segments.map(\.duration), y = b.segments.map(\.duration)
        guard x.count >= window, y.count >= window else { return false }
        if uniform, x.count == y.count, zip(x, y).allSatisfy({ abs($0 - $1) <= tolerance }) { return true }
        var tried = 0
        for first in stride(from: 0, through: x.count - window, by: max(1, (x.count - window) / 12)) {
            let part = Array(x[first..<first + window])
            guard Set(part.map { ($0 / tolerance).rounded() }).count > 1 else { continue }
            tried += 1
            if matches(part, in: y).count == 1 { return true }
            if tried >= 12 { break }
        }
        return false
    }

    static func starts(_ durations: [Double]) -> [Double] {
        var total = 0.0
        return durations.map { d in defer { total += d }; return total }
    }

    static func matches(_ part: [Double], in list: [Double]) -> [Int] {
        guard list.count >= part.count else { return [] }
        var found: [Int] = []
        for start in 0...(list.count - part.count) {
            var ok = true
            for k in 0..<part.count where abs(list[start + k] - part[k]) > tolerance { ok = false; break }
            if ok { found.append(start); if found.count > 1 { break } }
        }
        return found
    }
}
