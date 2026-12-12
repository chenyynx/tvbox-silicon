import Foundation

/// Segment-level failover (Docs/smart-source.md, phase 4): when the playing stream's segment fails and another source
/// relays the same encode (`SegmentAlignment`), the local HLS proxy serves that source's copy of the same segment instead,
/// so the player never notices. Smart source registers the pairs once a standby is aligned; `HLSProxy` asks here.
public final class SmartStitch: @unchecked Sendable {
    public static let shared = SmartStitch()
    private let lock = NSLock()
    private var alternates: [String: URL] = [:]

    public init() {}

    /// Pairs each segment of `from` with the segment of `to` that holds the same picture; returns how many were paired.
    /// Nothing is paired unless the two are the same encode.
    @discardableResult
    public func register(from: SmartHLS.Media, base: URL?, to: SmartHLS.Media, toBase: URL?) -> Int {
        guard SegmentAlignment.sameEncode(from, to) else { return 0 }
        let startsTo = SegmentAlignment.starts(to.segments.map(\.duration))
        let startsFrom = SegmentAlignment.starts(from.segments.map(\.duration))
        var pairs: [String: URL] = [:]
        for (index, segment) in from.segments.enumerated() {
            guard case .exact(let time) = SegmentAlignment.map(startsFrom[index] + 0.05, from: from, to: to) else { continue }
            // The segment of `to` starting where this one does, and as long.
            guard let match = startsTo.firstIndex(where: { abs($0 + 0.05 - time) < 0.02 }),
                  abs(to.segments[match].duration - segment.duration) <= SegmentAlignment.tolerance,
                  let source = URL(string: segment.uri, relativeTo: base)?.absoluteURL,
                  let target = URL(string: to.segments[match].uri, relativeTo: toBase)?.absoluteURL else { continue }
            pairs[source.absoluteString] = target
        }
        lock.lock(); alternates.merge(pairs) { _, new in new }
        // Bounded: one title's pairs at a time is the use; keep the newest few thousand.
        if alternates.count > 20_000 { alternates = pairs }
        lock.unlock()
        return pairs.count
    }

    public func alternate(for url: URL) -> URL? {
        lock.lock(); defer { lock.unlock() }
        return alternates[url.absoluteString]
    }

    public func clear() { lock.lock(); alternates = [:]; lock.unlock() }
}
