import Foundation

/// The picture a stream really carries, measured from its playlist or the player, not guessed from a name.
/// Smart source picking (Docs/smart-source.md) ranks and switches on it.
public struct SmartQuality: Codable, Hashable, Sendable, Comparable {
    public enum Tier: Int, Codable, Sendable, CaseIterable, Comparable {
        case unknown = 0, sd = 1, hd720 = 2, fhd1080 = 3, qhd2k = 4, uhd4k = 5

        public static func < (lhs: Tier, rhs: Tier) -> Bool { lhs.rawValue < rhs.rawValue }

        /// From the picture's height (or width for a portrait or cropped picture): 2160 lines and anything wider than
        /// 3200 is 4K; a cinema crop of 1920×800 is still 1080P.
        public init(width: Int?, height: Int?) {
            let h = max(0, height ?? 0), w = max(0, width ?? 0)
            guard h > 0 || w > 0 else { self = .unknown; return }
            if h >= 1800 || w >= 3200 { self = .uhd4k }
            else if h >= 1300 || w >= 2400 { self = .qhd2k }
            else if h >= 900 || w >= 1800 { self = .fhd1080 }
            else if h >= 600 || w >= 1200 { self = .hd720 }
            else { self = .sd }
        }

        /// 4K 100, 2K 85, 1080P 75, 720P 55, SD 35, unknown 20.
        public var points: Double {
            switch self { case .uhd4k: 100; case .qhd2k: 85; case .fhd1080: 75; case .hd720: 55; case .sd: 35; case .unknown: 20 }
        }

        public var label: String {
            switch self { case .uhd4k: "4K"; case .qhd2k: "2K"; case .fhd1080: "1080P"; case .hd720: "720P"; case .sd: "SD"; case .unknown: "" }
        }

        /// The tier a name hint ranks (`VideoQualityHint.rank`: 8 4K, 6 1080P, 4 720P, 2 SD; odd adds HDR).
        public init(hintRank: Int) {
            switch hintRank / 2 { case 4...: self = .uhd4k; case 3: self = .fhd1080; case 2: self = .hd720; case 1: self = .sd; default: self = .unknown }
        }
    }

    public enum Range: String, Codable, Sendable { case sdr, hdr, dolbyVision }

    public var tier: Tier
    public var range: Range
    /// Bits per second the stream needs: the variant's BANDWIDTH, else what the player measured.
    public var bitrate: Double?
    public var codec: String?

    public init(tier: Tier, range: Range = .sdr, bitrate: Double? = nil, codec: String? = nil) {
        self.tier = tier; self.range = range; self.bitrate = bitrate; self.codec = codec
    }

    /// The score's quality part: the tier's points, 5 more for HDR or Dolby Vision, at most 100.
    public var points: Double { min(100, tier.points + (range == .sdr ? 0 : 5)) }

    /// "4K HDR", "1080P", "4K 杜比视界"; empty when nothing is known.
    public var label: String {
        let extra: String? = switch range { case .sdr: nil; case .hdr: "HDR"; case .dolbyVision: "DV" }
        return [tier == .unknown ? nil : tier.label, extra].compactMap { $0 }.joined(separator: " ")
    }

    public static func < (lhs: SmartQuality, rhs: SmartQuality) -> Bool {
        if lhs.tier != rhs.tier { return lhs.tier < rhs.tier }
        if (lhs.range != .sdr) != (rhs.range != .sdr) { return lhs.range == .sdr }
        return (lhs.bitrate ?? 0) < (rhs.bitrate ?? 0)
    }
}

/// What the user can ask the player for: automatic, or one tier held for the title.
public enum QualityChoice: String, Codable, Sendable, CaseIterable {
    case automatic, uhd4k, fhd1080, hd720

    public var tier: SmartQuality.Tier? {
        switch self { case .automatic: nil; case .uhd4k: .uhd4k; case .fhd1080: .fhd1080; case .hd720: .hd720 }
    }

    /// Whether a stream of `quality` satisfies the choice: the tier itself (2K counts toward 4K only when no 4K exists,
    /// which the picker decides; here it is the exact tier or, for 1080P, 1080P).
    public func accepts(_ tier: SmartQuality.Tier) -> Bool {
        guard let wanted = self.tier else { return true }
        return tier == wanted
    }
}

/// How automatic picking trades picture for smoothness (Settings › Playback › Smart source).
public enum SmartPickMode: String, Codable, Sendable, CaseIterable {
    /// The sharpest stream the connection carries with headroom (1.2× its bitrate); sharpest overall when none is known.
    case adaptive
    /// The sharpest stream, whatever the connection.
    case quality
    /// The stream that starts and plays most reliably, picture second.
    case smooth
}
