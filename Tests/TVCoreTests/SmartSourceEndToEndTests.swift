import XCTest
@testable import TVCore

/// The whole smart source chain against the fault-injection sources of Tools/smart-source-faults/server.py: probe the
/// real playlists over HTTP, score and pick, align copies, then fail over with the switch policy and resume mapping.
/// Runs when SMART_FAULT_SERVER names the server (CI starts it); skipped otherwise.
final class SmartSourceEndToEndTests: XCTestCase {
    var server: URL!

    override func setUpWithError() throws {
        guard let address = ProcessInfo.processInfo.environment["SMART_FAULT_SERVER"], let url = URL(string: address) else {
            throw XCTSkip("SMART_FAULT_SERVER not set")
        }
        server = url
    }

    func url(_ source: String) -> URL { server.appending(path: "\(source)/master.m3u8") }

    func probeAll(_ names: [String]) async -> [String: SmartProbe.Result] {
        let probe = SmartProbe()
        let results = await probe.probe(names.map { (url($0), [:]) }, width: 4)
        var out: [String: SmartProbe.Result] = [:]
        for (name, result) in zip(names, results) { if let result { out[name] = result } }
        return out
    }

    func testProbeReadsRealPictureSpeedAndAds() async throws {
        let found = await probeAll(["good4k", "slow4k", "dead", "ads1080", "intro1080", "other720"])
        XCTAssertNil(found["dead"], "a source answering 503 gives no probe")
        let good = try XCTUnwrap(found["good4k"])
        XCTAssertEqual(good.best?.tier, .uhd4k)
        XCTAssertEqual(good.best?.range, .hdr)
        XCTAssertEqual(good.variants.count, 2)
        XCTAssertGreaterThan(good.speed ?? 0, 20e6, "loopback is fast")
        let slow = try XCTUnwrap(found["slow4k"])
        XCTAssertLessThan(slow.speed ?? .infinity, 8e6, "throttled to 3 Mbps")
        XCTAssertEqual(found["ads1080"]?.adBreaks, 1)
        XCTAssertEqual(found["ads1080"]?.media?.segments.count, 80, "the ad run is left out of the content")
        XCTAssertEqual(found["intro1080"]?.adBreaks, 0)
        XCTAssertEqual(found["other720"]?.best?.tier, .hd720)
    }

    func testProbeReadsTheTierFromASegmentWhenThePlaylistStatesNone() async throws {
        let out = await SmartProbe().outcome(server.appending(path: "plain720/720/index.m3u8"), timeout: 4)
        let result = try XCTUnwrap(out.result, "failure: \(String(describing: out.failure))")
        XCTAssertTrue(result.variants.isEmpty, "a media playlist states no RESOLUTION")
        XCTAssertEqual(result.picture, .init(width: 1280, height: 720), "read from the segment's sequence header")
        XCTAssertEqual(result.best?.tier, .hd720)
    }

    func testProbeKeepsThePlaylistWhenTheSegmentIsSlow() async throws {
        let started = Date()
        let out = await SmartProbe().outcome(url("slowseg1080"), timeout: 3)
        let result = try XCTUnwrap(out.result, "failure: \(String(describing: out.failure))")
        XCTAssertEqual(result.best?.tier, .fhd1080, "the playlist read counts")
        XCTAssertNil(result.speed, "a segment that didn't come in time leaves only the speed unknown")
        XCTAssertLessThan(Date().timeIntervalSince(started), 6)
    }

    func testProbeTellsAPageADeadLineAndAFile() async throws {
        let page = await SmartProbe().outcome(url("page"))
        XCTAssertNil(page.result)
        XCTAssertEqual(page.failure, .notMedia)
        let dead = await SmartProbe().outcome(url("dead"))
        XCTAssertEqual(dead.failure, .http(503))
        let started = Date()
        let file = await SmartProbe().outcome(server.appending(path: "bigfile/movie"), timeout: 4)
        let result = try XCTUnwrap(file.result, "failure: \(String(describing: file.failure))")
        XCTAssertTrue(result.variants.isEmpty)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "only the first bytes of a file are read")
    }

    func candidate(_ name: String, _ result: SmartProbe.Result?, score: Double = 70) -> SmartCandidate {
        SmartCandidate(id: name, match: .identity,
                       score: SmartScore(total: score, quality: result?.best?.points ?? 20, speed: 70, start: 70, stability: 70, littleData: true),
                       variants: result?.variants ?? [], measuredSpeed: result?.speed, unavailable: result == nil)
    }

    func testPickingAcrossModes() async throws {
        let names = ["good4k", "slow4k", "dead", "ads1080", "other720"]
        let found = await probeAll(names)
        let candidates = names.map { candidate($0, found[$0]) }

        let adaptive = SmartPicker.rank(candidates, mode: .adaptive)
        XCTAssertEqual(adaptive.chosen?.candidate.id, "good4k")
        XCTAssertEqual(adaptive.chosen?.variant?.tier, .uhd4k)
        XCTAssertFalse(adaptive.ranked.contains { $0.candidate.id == "dead" })
        // The throttled 4K can't carry 16 Mbps: adaptive puts it behind every source that fits.
        let slowRank = try XCTUnwrap(adaptive.ranked.firstIndex { $0.candidate.id == "slow4k" })
        XCTAssertEqual(slowRank, adaptive.ranked.count - 1)

        let quality = SmartPicker.rank(candidates, mode: .quality)
        XCTAssertEqual(quality.ranked.prefix(2).map(\.candidate.id).sorted(), ["good4k", "slow4k"])

        let locked = SmartPicker.rank(candidates, mode: .adaptive, choice: .fhd1080)
        XCTAssertEqual(Set(locked.ranked.map(\.candidate.id)), ["good4k", "ads1080"])
        XCTAssertEqual(locked.ranked.first { $0.candidate.id == "good4k" }?.variant?.tier, .fhd1080)
    }

    func testFailoverResumesAtTheSameFrame() async throws {
        let found = await probeAll(["ads1080", "intro1080", "other720"])
        let a = try XCTUnwrap(found["ads1080"]?.media), b = try XCTUnwrap(found["intro1080"]?.media)
        let c = try XCTUnwrap(found["other720"]?.media)
        XCTAssertTrue(SegmentAlignment.sameEncode(a, b))
        XCTAssertFalse(SegmentAlignment.sameEncode(a, c))

        // Playing ads1080 (ads already cut from its content) 25 minutes in; it fails.
        var policy = SmartSwitchPolicy()
        let start = Date()
        policy.started(at: start)
        XCTAssertEqual(policy.tick(at: start.addingTimeInterval(31), throughput: 20e6, bitrate: 5e6), .prepareStandby)
        XCTAssertEqual(policy.failed(), .switchNow(.failed))

        let position = 1500.0
        let alignment = SegmentAlignment.map(position, from: a, to: b)
        guard case .exact(let mapped) = alignment else { return XCTFail("same encode must align exactly") }
        XCTAssertEqual(mapped, position + 12.5, accuracy: 0.01, "the intro card shifts the copy by 12.5 s")
        XCTAssertEqual(ResumeMapping.position(position, from: a.total, to: b.total, alignment: alignment), .seek(mapped - 1, estimated: false))

        // A different encode: no exact match, durations decide.
        let other = SegmentAlignment.map(position, from: a, to: c)
        XCTAssertEqual(other, .none)
        if case .seek(_, let estimated) = ResumeMapping.position(position, from: a.total, to: c.total, alignment: other) {
            XCTAssertTrue(estimated || abs(a.total - c.total) / max(a.total, c.total) < 0.01)
        }
    }

    func testDyingLineIsCaughtBySwitchPolicy() async throws {
        // flaky1080's playlist reads fine but its segments stop at 30: the player stalls twice, the policy switches.
        let found = await probeAll(["flaky1080"])
        XCTAssertNotNil(found["flaky1080"], "the probe reads segment 1, which still answers")
        var policy = SmartSwitchPolicy()
        let t = Date()
        policy.started(at: t)
        XCTAssertEqual(policy.stallBegan(at: t.addingTimeInterval(200)), .stay)
        policy.stallEnded(at: t.addingTimeInterval(203))
        XCTAssertEqual(policy.stallBegan(at: t.addingTimeInterval(230)), .switchNow(.stalls))
    }
}
