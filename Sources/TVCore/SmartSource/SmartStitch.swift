import Foundation

/// Segment-level failover (Docs/smart-source.md, phase 4): when the playing stream's segment fails and another source
/// relays the same encode (`SegmentAlignment`), the local HLS proxy serves that source's copy of the same segment instead,
/// so the player never notices. Smart source registers the pairs once a standby is aligned; `HLSProxy` asks here.
public final class SmartStitch: @unchecked Sendable {
    public static let shared = SmartStitch()

    public struct Alternate: Sendable, Equatable {
        public let url: URL
        /// The other source's own headers (its Referer, User-Agent): its CDN may refuse the playing source's.
        public let headers: [String: String]
    }

    private let lock = NSLock()
    private var alternates: [String: Alternate] = [:]

    public init() {}

    /// Pairs each segment of `from` with the segment of `to` that holds the same picture; returns how many were paired.
    /// Nothing is paired unless the two are provably the same encode (a run of varied durations found once in each, one
    /// offset throughout) and neither is encrypted or uses init sections.
    @discardableResult
    public func register(from: SmartHLS.Media, base: URL?, to: SmartHLS.Media, toBase: URL?, headers: [String: String] = [:]) -> Int {
        guard !from.protected, !to.protected, let offset = SegmentAlignment.indexOffset(from, to) else { return 0 }
        var pairs: [String: Alternate] = [:]
        for (index, segment) in from.segments.enumerated() {
            let match = index + offset
            guard to.segments.indices.contains(match),
                  abs(to.segments[match].duration - segment.duration) <= SegmentAlignment.tolerance,
                  let source = URL(string: segment.uri, relativeTo: base)?.absoluteURL,
                  let target = URL(string: to.segments[match].uri, relativeTo: toBase)?.absoluteURL else { continue }
            pairs[source.absoluteString] = Alternate(url: target, headers: headers)
        }
        // Too few agreeing pairs means the offset is wrong somewhere: pair nothing.
        guard pairs.count * 10 >= from.segments.count * 9 else { return 0 }
        lock.lock()
        // One title at a time: the pairs replace any earlier title's.
        alternates = pairs
        lock.unlock()
        return pairs.count
    }

    public func alternate(for url: URL) -> Alternate? {
        lock.lock(); defer { lock.unlock() }
        return alternates[url.absoluteString]
    }

    public func clear() { lock.lock(); alternates = [:]; lock.unlock() }
}
