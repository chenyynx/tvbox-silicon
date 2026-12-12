import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Reads a stream's playlist and one segment to learn its real picture and how fast it downloads here, before smart
/// source picking chooses it (Docs/smart-source.md). A few requests per stream, cut off after `timeout`, and kept for
/// a day: the same stream is never probed twice in that time.
public actor SmartProbe {
    public static let shared = SmartProbe()

    public struct Result: Sendable, Equatable {
        public var url: URL
        /// Variants of a master playlist, sharpest first; one entry for a single-rendition HLS stream whose picture the
        /// playlist doesn't state is not made up: it stays empty.
        public var variants: [SmartQuality]
        /// The media playlist read (the sharpest variant's), for alignment and the episode's length.
        public var media: SmartHLS.Media?
        /// Where the media playlist was read from: its segments' addresses are relative to it.
        public var mediaBase: URL?
        public var adBreaks: Int
        /// The media playlist as served, ads included: the player's timeline when it doesn't cut them.
        public var raw: SmartHLS.Media?
        /// Bits per second one segment (or the first megabytes of a file) came at.
        public var speed: Double?
        public var duration: Double? { media.map { $0.total } }
        public var best: SmartQuality? { variants.first }
    }

    public static let timeout: TimeInterval = 4
    public static let lifetime: TimeInterval = 24 * 3600
    /// Enough of a segment to time the connection without downloading a whole 4K segment.
    static let sampleBytes = 2_000_000

    private var cache: [String: (at: Date, result: Result)] = [:]
    private nonisolated let session: URLSession

    public init(session: URLSession? = nil) {
        if let session { self.session = session; return }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = Self.timeout
        configuration.timeoutIntervalForResource = Self.timeout * 2
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    public func cached(_ url: URL, now: Date = Date()) -> Result? {
        guard let hit = cache[url.absoluteString], now.timeIntervalSince(hit.at) < Self.lifetime else { return nil }
        return hit.result
    }

    /// Probes one stream; nil when it answered nothing usable within the time allowed.
    public func probe(_ url: URL, headers: [String: String] = [:], measureSpeed: Bool = true) async -> Result? {
        if let hit = cached(url) { return hit }
        let deadline = Date().addingTimeInterval(Self.timeout)
        let result = await withTaskGroup(of: Result?.self) { group in
            group.addTask { await self.read(url, headers: headers, measureSpeed: measureSpeed, deadline: deadline) }
            group.addTask { try? await Task.sleep(for: .seconds(Self.timeout + 0.5)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        if let result {
            let now = Date()
            // Signed addresses rarely repeat: drop what expired, and keep at most 100.
            cache = cache.filter { now.timeIntervalSince($0.value.at) < Self.lifetime }
            if cache.count >= 100, let oldest = cache.min(by: { $0.value.at < $1.value.at })?.key { cache[oldest] = nil }
            cache[url.absoluteString] = (now, result)
        }
        return result
    }

    /// Probes several streams, at most `width` at a time, answers in the order given.
    public func probe(_ urls: [(URL, [String: String])], width: Int = 4) async -> [Result?] {
        var results = [Result?](repeating: nil, count: urls.count)
        await withTaskGroup(of: (Int, Result?).self) { group in
            var next = 0
            func add() {
                guard next < urls.count else { return }
                let index = next, (url, headers) = urls[index]
                next += 1
                group.addTask { (index, await self.probe(url, headers: headers)) }
            }
            for _ in 0..<min(width, urls.count) { add() }
            while let (index, result) = await group.next() { results[index] = result; add() }
        }
        return results
    }

    func read(_ url: URL, headers: [String: String], measureSpeed: Bool, deadline: Date) async -> Result? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        guard let (data, response) = try? await fetch(url, headers: headers, limit: 4_000_000) else { return nil }
        let base = response.url ?? url
        guard let text = HLSSanitizer.text(data), text.contains("#EXT") else {
            // Not a playlist: a file. Its first bytes time the connection; its picture is the player's to tell.
            let speed = measureSpeed ? Self.speed(bytes: data.count, seconds: response.seconds) : nil
            return Result(url: url, variants: [], media: nil, mediaBase: nil, adBreaks: 0, raw: nil, speed: speed)
        }
        var variants: [SmartQuality] = [], mediaText: String? = text, mediaBase = base
        if SmartHLS.isMaster(text) {
            let list = SmartHLS.variants(text)
            variants = list.map(\.quality)
            mediaText = nil
            if let first = list.first, let address = URL(string: first.uri, relativeTo: base)?.absoluteURL, Date() < deadline,
               let (body, answer) = try? await fetch(address, headers: headers, limit: 8_000_000) {
                mediaText = HLSSanitizer.text(body); mediaBase = answer.url ?? address
            }
        }
        let media = mediaText.flatMap(SmartHLS.media)
        let ads = media.map { SmartHLS.adRuns($0, base: mediaBase).count } ?? 0
        var speed: Double?
        if measureSpeed, let media, Date() < deadline {
            let content = SmartHLS.content(media, base: mediaBase).segments
            // The second segment: the first is often a short intro card or served from a warmer cache.
            if let segment = content.dropFirst().first ?? content.first, let address = URL(string: segment.uri, relativeTo: mediaBase)?.absoluteURL,
               let (body, answer) = try? await fetch(address, headers: headers, limit: Self.sampleBytes) {
                speed = Self.speed(bytes: body.count, seconds: answer.seconds)
            }
        }
        return Result(url: url, variants: variants, media: media.map { SmartHLS.content($0, base: mediaBase) }, mediaBase: mediaBase, adBreaks: ads, raw: media, speed: speed)
    }

    struct Answer { var url: URL?; var seconds: Double }

    /// Reads at most `limit` bytes, timing from the request to the end of the answer. A host that ignores the range
    /// sends the whole file, which the session's time limit cuts off.
    nonisolated func fetch(_ url: URL, headers: [String: String], limit: Int) async throws -> (Data, Answer) {
        var request = URLRequest(url: url, timeoutInterval: Self.timeout)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        // Hosts that honour a range send only the sample.
        if limit <= Self.sampleBytes { request.setValue("bytes=0-\(limit - 1)", forHTTPHeaderField: "Range") }
        let started = Date()
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw URLError(.badServerResponse) }
        return (data.count > limit ? data.prefix(limit) : data, Answer(url: response.url, seconds: Date().timeIntervalSince(started)))
    }

    /// Bits per second; nil for too little data to judge (under 64 KB, where latency dominates).
    static func speed(bytes: Int, seconds: Double) -> Double? {
        guard bytes >= 64_000, seconds > 0 else { return nil }
        return Double(bytes) * 8 / seconds
    }
}
