import Foundation

/// The picture size a stream's own bytes state, read from the first bytes a probe already downloaded: an MPEG-TS
/// segment's H.264/HEVC sequence header, an MP4/fMP4 sample entry, or a Matroska file's video track. A probe that only
/// timed the connection now also knows the copy's real tier, without a player (Docs/smart-source.md, "probe tier").
public enum SmartPictureSniff {
    public struct Size: Equatable, Sendable {
        public var width: Int
        public var height: Int
        public init(width: Int, height: Int) { self.width = width; self.height = height }
        public var tier: SmartQuality.Tier { SmartQuality.Tier(width: width, height: height) }
    }

    /// The largest plausible picture any of the containers it recognises states; nil when the bytes say nothing.
    public static func size(_ data: Data) -> Size? {
        let bytes = [UInt8](data)
        guard bytes.count >= 16 else { return nil }
        if let size = matroska(bytes) { return size }
        if let size = mp4(bytes) { return size }
        if let size = transportStream(bytes) { return size }
        return nil
    }

    static func plausible(_ w: Int, _ h: Int) -> Size? {
        guard (64...8192).contains(w), (64...8192).contains(h) else { return nil }
        return Size(width: w, height: h)
    }

    // MARK: MP4 / fMP4

    /// A VisualSampleEntry (`avc1`, `avc3`, `hvc1`, `hev1`, `dvh1`, `dvhe`, `av01`): width and height follow 24 bytes
    /// after its type.
    static func mp4(_ b: [UInt8]) -> Size? {
        let types: [[UInt8]] = ["avc1", "avc3", "hvc1", "hev1", "dvh1", "dvhe", "av01"].map { Array($0.utf8) }
        guard b.count > 40 else { return nil }
        var i = 4
        while i + 32 < b.count {
            if b[i] == 0x61 || b[i] == 0x68 || b[i] == 0x64 { // a, h, d
                let four = Array(b[i..<i + 4])
                if types.contains(four) {
                    // The box size before the type must be large enough to hold a sample entry.
                    let size = Int(b[i - 4]) << 24 | Int(b[i - 3]) << 16 | Int(b[i - 2]) << 8 | Int(b[i - 1])
                    if size >= 86, i + 28 <= b.count {
                        let w = Int(b[i + 4 + 24]) << 8 | Int(b[i + 4 + 25])
                        let h = Int(b[i + 4 + 26]) << 8 | Int(b[i + 4 + 27])
                        if let found = plausible(w, h) { return found }
                    }
                }
            }
            i += 1
        }
        return nil
    }

    // MARK: Matroska

    static func vint(_ b: [UInt8], _ at: Int, keepMarker: Bool) -> (value: UInt64, length: Int)? {
        guard at < b.count else { return nil }
        let first = b[at]
        guard first != 0 else { return nil }
        let length = first.leadingZeroBitCount + 1
        guard length <= 8, at + length <= b.count else { return nil }
        var value = UInt64(keepMarker ? first : first & (0xFF >> length))
        for k in 1..<length { value = value << 8 | UInt64(b[at + k]) }
        return (value, length)
    }

    /// Walks Segment › Tracks › TrackEntry › Video for PixelWidth (0xB0) and PixelHeight (0xBA).
    static func matroska(_ b: [UInt8]) -> Size? {
        guard b.count > 4, b[0] == 0x1A, b[1] == 0x45, b[2] == 0xDF, b[3] == 0xA3 else { return nil }
        // Tracks (0x1654AE6B) sits after the header and SeekHead: find its ID and parse from there.
        let tracks: [UInt8] = [0x16, 0x54, 0xAE, 0x6B]
        var i = 4
        while i + 4 < b.count {
            if b[i] == tracks[0], b[i + 1] == tracks[1], b[i + 2] == tracks[2], b[i + 3] == tracks[3],
               let size = vint(b, i + 4, keepMarker: false) {
                let start = i + 4 + size.length
                let end = min(b.count, start + Int(min(size.value, UInt64(b.count))))
                if let found = matroskaVideo(b, start, end) { return found }
            }
            i += 1
        }
        return nil
    }

    static func matroskaVideo(_ b: [UInt8], _ start: Int, _ end: Int) -> Size? {
        var at = start
        var width = 0, height = 0
        while at < end {
            guard let id = vint(b, at, keepMarker: true), let size = vint(b, at + id.length, keepMarker: false) else { return nil }
            let body = at + id.length + size.length
            guard body <= end else { return nil }
            let unknownSize = size.value == (UInt64(1) << (7 * UInt64(size.length))) - 1
            let avail = end - body
            let length = unknownSize ? avail : Int(min(size.value, UInt64(avail)))
            switch id.value {
            case 0xAE, 0xE0: // TrackEntry, Video: descend
                if let found = matroskaVideo(b, body, min(end, body + length)) { return found }
            case 0xB0, 0xBA:
                var value = 0
                for k in 0..<min(length, 4) where body + k < b.count { value = value << 8 | Int(b[body + k]) }
                if id.value == 0xB0 { width = value } else { height = value }
                if width > 0, height > 0 { return plausible(width, height) }
            default: break
            }
            if length <= 0 && !unknownSize { at = body; continue }
            at = body + length
        }
        return nil
    }

    // MARK: MPEG-TS

    /// Reassembles each stream's payload from 188-byte packets (a segment disguised behind a picture header is found by
    /// its sync bytes) and reads the first H.264 or HEVC sequence parameter set.
    static func transportStream(_ b: [UInt8]) -> Size? {
        var start = -1
        var i = 0
        while i + 188 * 2 < b.count, i < 4096 {
            if b[i] == 0x47, b[i + 188] == 0x47, b[i + 376] == 0x47 { start = i; break }
            i += 1
        }
        guard start >= 0 else { return nil }
        var streams: [Int: [UInt8]] = [:]
        var p = start
        while p + 188 <= b.count {
            guard b[p] == 0x47 else { break }
            let pid = Int(b[p + 1] & 0x1F) << 8 | Int(b[p + 2])
            let unitStart = b[p + 1] & 0x40 != 0
            let control = (b[p + 3] >> 4) & 0x3
            var payload = p + 4
            if control == 2 { p += 188; continue }
            if control == 3 { payload += 1 + Int(b[p + 4]) }
            if pid != 0, pid != 0x1FFF, payload < p + 188 {
                var chunk = Array(b[payload..<(p + 188)])
                // A PES header at the start of a unit: 00 00 01 id len(2) flags(2) headerLength.
                if unitStart, chunk.count > 9, chunk[0] == 0, chunk[1] == 0, chunk[2] == 1 {
                    let skip = 9 + Int(chunk[8])
                    chunk = skip < chunk.count ? Array(chunk[skip...]) : []
                }
                streams[pid, default: []] += chunk
            }
            p += 188
        }
        for (_, stream) in streams.sorted(by: { $0.key < $1.key }) {
            if let size = elementary(stream) { return size }
        }
        return nil
    }

    /// The first sequence parameter set in an Annex B elementary stream.
    public static func elementary(_ s: [UInt8]) -> Size? {
        var i = 0
        while i + 4 < s.count {
            if s[i] == 0, s[i + 1] == 0, s[i + 2] == 1 {
                let header = s[i + 3]
                let end = nextStart(s, from: i + 3)
                let nal = Array(s[(i + 3)..<end])
                if header & 0x80 == 0 {
                    if header & 0x1F == 7, let size = avcSPS(unescape(Array(nal.dropFirst()))) { return size }
                    if (header >> 1) & 0x3F == 33, nal.count > 2, let size = hevcSPS(unescape(Array(nal.dropFirst(2)))) { return size }
                }
                i = end
                continue
            }
            i += 1
        }
        return nil
    }

    static func nextStart(_ s: [UInt8], from: Int) -> Int {
        var j = from
        while j + 2 < s.count {
            if s[j] == 0, s[j + 1] == 0, s[j + 2] == 1 || (s[j + 2] == 0 && j + 3 < s.count && s[j + 3] == 1) { return j }
            j += 1
        }
        return s.count
    }

    /// Drops emulation-prevention bytes (00 00 03).
    static func unescape(_ s: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(s.count)
        var zeros = 0
        for byte in s {
            if zeros >= 2, byte == 3 { zeros = 0; continue }
            out.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        return out
    }

    struct Bits {
        let b: [UInt8]
        var at = 0
        init(_ b: [UInt8]) { self.b = b }
        mutating func bit() throws -> Int {
            guard at / 8 < b.count else { throw CocoaError(.coderReadCorrupt) }
            let value = Int(b[at / 8] >> (7 - UInt8(at % 8))) & 1
            at += 1
            return value
        }
        mutating func bits(_ n: Int) throws -> Int {
            var value = 0
            for _ in 0..<n { value = value << 1 | (try bit()) }
            return value
        }
        mutating func skip(_ n: Int) throws { for _ in 0..<n { _ = try bit() } }
        mutating func ue() throws -> Int {
            var zeros = 0
            while try bit() == 0 { zeros += 1; if zeros > 31 { throw CocoaError(.coderReadCorrupt) } }
            return (1 << zeros) - 1 + (try bits(zeros))
        }
        mutating func se() throws -> Int {
            let k = try ue()
            return k % 2 == 1 ? (k + 1) / 2 : -(k / 2)
        }
    }

    /// H.264 seq_parameter_set_rbsp (after the NAL header byte).
    static func avcSPS(_ rbsp: [UInt8]) -> Size? {
        var r = Bits(rbsp)
        do {
            let profile = try r.bits(8)
            try r.skip(16)
            _ = try r.ue()
            var chromaFormat = 1
            if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(profile) {
                chromaFormat = try r.ue()
                if chromaFormat == 3 { try r.skip(1) }
                _ = try r.ue(); _ = try r.ue()
                try r.skip(1)
                if try r.bit() == 1 {
                    for list in 0..<(chromaFormat != 3 ? 8 : 12) {
                        guard try r.bit() == 1 else { continue }
                        var last = 8, next = 8
                        for _ in 0..<(list < 6 ? 16 : 64) where next != 0 {
                            next = (last + (try r.se()) + 256) % 256
                            last = next == 0 ? last : next
                        }
                    }
                }
            }
            _ = try r.ue()
            let pocType = try r.ue()
            if pocType == 0 { _ = try r.ue() } else if pocType == 1 {
                try r.skip(1); _ = try r.se(); _ = try r.se()
                let n = try r.ue()
                for _ in 0..<min(n, 255) { _ = try r.se() }
            }
            _ = try r.ue(); try r.skip(1)
            let wMbs = try r.ue() + 1
            let hUnits = try r.ue() + 1
            let frameOnly = try r.bit()
            if frameOnly == 0 { try r.skip(1) }
            try r.skip(1)
            var width = wMbs * 16, height = (2 - frameOnly) * hUnits * 16
            if try r.bit() == 1 {
                let l = try r.ue(), rr = try r.ue(), t = try r.ue(), bo = try r.ue()
                let cx = chromaFormat == 0 || chromaFormat == 3 ? 1 : 2
                let cy = (chromaFormat == 1 ? 2 : 1) * (2 - frameOnly)
                width -= (l + rr) * cx; height -= (t + bo) * cy
            }
            return plausible(width, height)
        } catch { return nil }
    }

    /// HEVC seq_parameter_set_rbsp (after the two NAL header bytes).
    static func hevcSPS(_ rbsp: [UInt8]) -> Size? {
        var r = Bits(rbsp)
        do {
            try r.skip(4)
            let subLayers = try r.bits(3)
            try r.skip(1)
            // profile_tier_level: general part, then the sub-layers' presence flags and parts.
            try r.skip(2 + 1 + 5 + 32 + 4 + 43 + 1 + 8)
            var profilePresent: [Bool] = [], levelPresent: [Bool] = []
            for _ in 0..<subLayers { profilePresent.append(try r.bit() == 1); levelPresent.append(try r.bit() == 1) }
            if subLayers > 0 { for _ in subLayers..<8 { try r.skip(2) } }
            for k in 0..<subLayers {
                if profilePresent[k] { try r.skip(88) }
                if levelPresent[k] { try r.skip(8) }
            }
            _ = try r.ue()
            let chroma = try r.ue()
            if chroma == 3 { try r.skip(1) }
            var width = try r.ue(), height = try r.ue()
            if try r.bit() == 1 {
                let l = try r.ue(), rr = try r.ue(), t = try r.ue(), bo = try r.ue()
                let cx = chroma == 1 || chroma == 2 ? 2 : 1, cy = chroma == 1 ? 2 : 1
                width -= (l + rr) * cx; height -= (t + bo) * cy
            }
            return plausible(width, height)
        } catch { return nil }
    }
}
