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
        /// The picture the stream's own bytes state (a segment's or file's header, `SmartPictureSniff`).
        public var picture: SmartPictureSniff.Size? = nil
        public var duration: Double? { media.map { $0.total } }
        /// The sharpest variant a master states, else the picture its bytes state.
        public var best: SmartQuality? { variants.first ?? picture.map { SmartQuality(tier: $0.tier) } }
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
        configuration.timeoutIntervalForResource = 30
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: configuration)
    }

    public func cached(_ url: URL, now: Date = Date()) -> Result? {
        guard let hit = cache[url.absoluteString], now.timeIntervalSince(hit.at) < Self.lifetime else { return nil }
        return hit.result
    }

    /// Why a probe came back empty, for the log: a standby that never answers says which way it failed.
    public enum Failure: Error, Sendable, Equatable, CustomStringConvertible {
        case timeout, notMedia, unsupportedScheme
        case http(Int)
        case unreachable(String)
        public var description: String {
            switch self {
            case .timeout: "timeout"
            case .notMedia: "not a stream (a web page)"
            case .unsupportedScheme: "not http"
            case .http(let code): "HTTP \(code)"
            case .unreachable(let why): why
            }
        }
    }

    public struct Outcome: Sendable {
        public var result: Result?
        public var failure: Failure?
    }

    /// Probes one stream; nil when it answered nothing usable within the time allowed.
    public func probe(_ url: URL, headers: [String: String] = [:], measureSpeed: Bool = true,
                      timeout: TimeInterval = SmartProbe.timeout) async -> Result? {
        await outcome(url, headers: headers, measureSpeed: measureSpeed, timeout: timeout).result
    }

    /// Probes one stream and says why when nothing usable came. The playlist (or the file's first bytes) has `timeout`
    /// to answer; timing a segment gets what time is left, and a slow segment only leaves the speed unknown: it never
    /// throws away the playlist already read.
    public func outcome(_ url: URL, headers: [String: String] = [:], measureSpeed: Bool = true,
                        timeout: TimeInterval = SmartProbe.timeout) async -> Outcome {
        if let hit = cached(url) { return Outcome(result: hit, failure: nil) }
        let deadline = Date().addingTimeInterval(timeout)
        let answer: Outcome = await withTaskGroup(of: Outcome?.self) { group in
            group.addTask {
                do { return Outcome(result: try await self.read(url, headers: headers, measureSpeed: measureSpeed, deadline: deadline, timeout: timeout), failure: nil) }
                catch let failure as Failure { return Outcome(result: nil, failure: failure) }
                catch { return Outcome(result: nil, failure: Self.failure(error)) }
            }
            // The read bounds itself (each request has `timeout`, the sample what is left); this is the backstop.
            group.addTask { try? await Task.sleep(for: .seconds(timeout * 2 + 1)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? Outcome(result: nil, failure: .timeout)
        }
        if let result = answer.result {
            let now = Date()
            // Signed addresses rarely repeat: drop what expired, and keep at most 100.
            cache = cache.filter { now.timeIntervalSince($0.value.at) < Self.lifetime }
            if cache.count >= 100, let oldest = cache.min(by: { $0.value.at < $1.value.at })?.key { cache[oldest] = nil }
            cache[url.absoluteString] = (now, result)
        }
        return answer
    }

    nonisolated static func failure(_ error: Error) -> Failure {
        if let failure = error as? Failure { return failure }
        if let code = (error as? URLError)?.code {
            if code == .timedOut { return .timeout }
            return .unreachable("URLError \(code.rawValue)")
        }
        if error is CancellationError { return .timeout }
        return .unreachable(String(describing: error).prefix(80).description)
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

    /// Addresses that are a whole file: only the first bytes are asked for, so a probe never downloads a film.
    static let fileExtensions: Set<String> = ["mp4", "mkv", "mov", "avi", "flv", "webm", "m4v", "rmvb", "wmv", "ts"]

    func read(_ url: URL, headers: [String: String], measureSpeed: Bool, deadline: Date,
              timeout: TimeInterval = SmartProbe.timeout) async throws -> Result {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw Failure.unsupportedScheme }
        let file = Self.fileExtensions.contains(url.pathExtension.lowercased())
        let (data, response) = try await fetch(url, headers: headers, limit: file ? Self.sampleBytes : 4_000_000, timeout: timeout)
        let base = response.url ?? url
        guard let text = HLSSanitizer.text(data), text.contains("#EXT") else {
            // A web page (a player page that needs sniffing, an error page) is nothing a player can open.
            if response.isPage || Self.looksLikePage(data) { throw Failure.notMedia }
            // Not a playlist: a file. Its first bytes time the connection; its picture is the player's to tell.
            let speed = measureSpeed ? Self.speed(bytes: data.count, seconds: response.seconds) : nil
            return Result(url: url, variants: [], media: nil, mediaBase: nil, adBreaks: 0, raw: nil, speed: speed,
                          picture: SmartPictureSniff.size(data))
        }
        var variants: [SmartQuality] = [], mediaText: String? = text, mediaBase = base
        if SmartHLS.isMaster(text) {
            let list = SmartHLS.variants(text)
            variants = list.map(\.quality)
            mediaText = nil
            if let first = list.first, let address = URL(string: first.uri, relativeTo: base)?.absoluteURL,
               let (body, answer) = try? await fetch(address, headers: headers, limit: 8_000_000, timeout: max(1, deadline.timeIntervalSinceNow + timeout / 2)) {
                mediaText = HLSSanitizer.text(body); mediaBase = answer.url ?? address
            }
        }
        let media = mediaText.flatMap(SmartHLS.media)
        let ads = media.map { SmartHLS.adRuns($0, base: mediaBase).count } ?? 0
        var speed: Double?
        var picture: SmartPictureSniff.Size?
        let left = deadline.timeIntervalSinceNow
        if measureSpeed, let media, left > 0.3 {
            let content = SmartHLS.content(media, base: mediaBase).segments
            // The second segment: the first is often a short intro card or served from a warmer cache.
            if let segment = content.dropFirst().first ?? content.first, let address = URL(string: segment.uri, relativeTo: mediaBase)?.absoluteURL {
                let sampled = await sample(address, headers: headers, within: left)
                speed = sampled.speed
                // Its first bytes also state the picture (an MPEG-TS sequence header, an fMP4 fragment rarely does).
                if let body = sampled.data { picture = SmartPictureSniff.size(body) }
            }
        }
        // fMP4: the picture is in the initialisation segment (EXT-X-MAP), a few kilobytes.
        if picture == nil, let text = mediaText, let initURI = Self.mapURI(text),
           let address = URL(string: initURI, relativeTo: mediaBase)?.absoluteURL, deadline.timeIntervalSinceNow > 0.3,
           let (body, _) = try? await fetch(address, headers: headers, limit: 256_000, timeout: max(0.5, deadline.timeIntervalSinceNow)) {
            picture = SmartPictureSniff.size(body)
        }
        return Result(url: url, variants: variants, media: media.map { SmartHLS.content($0, base: mediaBase) }, mediaBase: mediaBase,
                      adBreaks: ads, raw: media, speed: speed, picture: picture)
    }

    /// The URI of a media playlist's EXT-X-MAP (the fMP4 initialisation segment).
    static func mapURI(_ text: String) -> String? {
        guard let line = text.split(whereSeparator: \.isNewline).first(where: { $0.hasPrefix("#EXT-X-MAP:") }),
              let range = line.range(of: #"URI="([^"]+)""#, options: .regularExpression) else { return nil }
        let quoted = line[range].dropFirst(5).dropLast()
        return String(quoted)
    }

    /// One segment's first bytes, timed, and the bytes; nil speed when they don't all come within `seconds` (the
    /// playlist still counts).
    func sample(_ url: URL, headers: [String: String], within seconds: TimeInterval) async -> (speed: Double?, data: Data?) {
        typealias Sampled = (speed: Double?, data: Data?)
        return await withTaskGroup(of: Sampled?.self) { group in
            group.addTask {
                guard let (body, answer) = try? await self.fetch(url, headers: headers, limit: Self.sampleBytes, timeout: seconds) else { return (nil, nil) }
                return (Self.speed(bytes: body.count, seconds: answer.seconds), body)
            }
            group.addTask { try? await Task.sleep(for: .seconds(seconds)); return nil }
            let first: Sampled?? = await group.next()
            group.cancelAll()
            return (first ?? nil) ?? (nil, nil)
        }
    }

    static func looksLikePage(_ data: Data) -> Bool {
        let head = String(decoding: data.prefix(512), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return head.hasPrefix("<!doctype html") || head.hasPrefix("<html") || head.hasPrefix("<head") || head.hasPrefix("{")
    }

    struct Answer {
        var url: URL?
        var seconds: Double
        /// Served as HTML.
        var isPage = false
    }

    /// A host that turns the range away (416) is asked again without one.
    nonisolated func fetch(_ url: URL, headers: [String: String], limit: Int, timeout: TimeInterval = SmartProbe.timeout) async throws -> (Data, Answer) {
        do { return try await fetch(url, headers: headers, limit: limit, timeout: timeout, ranged: true) }
        catch Failure.http(416) { return try await fetch(url, headers: headers, limit: limit, timeout: timeout, ranged: false) }
    }

    /// Reads at most `limit` bytes, timing from the request to the end of the answer. `ranged`: only the first `limit`
    /// bytes are asked for, so an address that turns out to be a whole file (no extension says so) isn't downloaded.
    /// A host that ignores the range sends the whole file, which the time limit cuts off.
    nonisolated func fetch(_ url: URL, headers: [String: String], limit: Int, timeout: TimeInterval, ranged: Bool) async throws -> (Data, Answer) {
        var request = URLRequest(url: url, timeoutInterval: max(0.5, timeout))
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if ranged, headers.keys.allSatisfy({ $0.lowercased() != "range" }) { request.setValue("bytes=0-\(limit - 1)", forHTTPHeaderField: "Range") }
        let started = Date()
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { throw Failure.http(http.statusCode) }
        let page = (response.mimeType ?? "").lowercased().contains("html")
        return (data.count > limit ? data.prefix(limit) : data, Answer(url: response.url, seconds: Date().timeIntervalSince(started), isPage: page))
    }

    /// Bits per second; nil for too little data to judge (under 64 KB, where latency dominates).
    static func speed(bytes: Int, seconds: Double) -> Double? {
        guard bytes >= 64_000, seconds > 0 else { return nil }
        return Double(bytes) * 8 / seconds
    }
}
