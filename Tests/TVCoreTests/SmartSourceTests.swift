import XCTest
@testable import TVCore

final class SmartSourceTests: XCTestCase {
    let now = Date(timeIntervalSinceReferenceDate: 820_000_000)
    let wifi = SmartContext(network: .wifi, dayPart: .offPeak)

    // MARK: Quality

    func testTierFromResolution() {
        XCTAssertEqual(SmartQuality.Tier(width: 3840, height: 2160), .uhd4k)
        XCTAssertEqual(SmartQuality.Tier(width: 3840, height: 1600), .uhd4k)
        XCTAssertEqual(SmartQuality.Tier(width: 1920, height: 800), .fhd1080)
        XCTAssertEqual(SmartQuality.Tier(width: 2560, height: 1440), .qhd2k)
        XCTAssertEqual(SmartQuality.Tier(width: 1280, height: 720), .hd720)
        XCTAssertEqual(SmartQuality.Tier(width: 854, height: 480), .sd)
        XCTAssertEqual(SmartQuality.Tier(width: nil, height: nil), .unknown)
        XCTAssertEqual(SmartQuality(tier: .uhd4k, range: .hdr).points, 100)
        XCTAssertEqual(SmartQuality(tier: .fhd1080, range: .dolbyVision).points, 80)
        XCTAssertEqual(SmartQuality(tier: .uhd4k, range: .hdr).label, "4K HDR")
        XCTAssertTrue(SmartQuality(tier: .uhd4k) > SmartQuality(tier: .fhd1080, range: .hdr))
        XCTAssertTrue(SmartQuality(tier: .fhd1080, range: .hdr) > SmartQuality(tier: .fhd1080, bitrate: 9e6))
        XCTAssertEqual(SmartQuality.Tier(hintRank: 9), .uhd4k)
        XCTAssertEqual(SmartQuality.Tier(hintRank: 6), .fhd1080)
    }

    // MARK: Score and class

    func record(days: Int = 10, perDay: Int = 3, failures: Int = 0, starts: Int = 2, startSeconds: Double = 1.5,
                stalls: Int = 0, playHours: Double = 1, speedRatio: Double? = 2) -> SmartSourceRecord {
        var r = SmartSourceRecord()
        for d in 0..<days {
            let date = now.addingTimeInterval(-Double(d) * 86400)
            r.update(on: date, context: wifi) { day in
                day.searches = perDay; day.searchFailures = failures
                day.starts = starts; day.startSeconds = startSeconds * Double(starts)
                day.stalls = stalls; day.playSeconds = playHours * 3600
                if let speedRatio { day.speedRatioSum = speedRatio; day.speedSamples = 1 }
            }
        }
        r.outcome(true, at: now)
        return r
    }

    func testScoreOfAGood4KSource() {
        var r = record()
        r.measured(SmartQuality(tier: .uhd4k, range: .hdr, bitrate: 15e6), at: now)
        let s = SmartScore.compute(record: r, context: wifi, now: now)
        XCTAssertEqual(s.quality, 100)
        XCTAssertEqual(s.speed, 100)
        XCTAssertGreaterThan(s.start, 90)
        XCTAssertEqual(s.stability, 100)
        XCTAssertFalse(s.littleData)
        XCTAssertGreaterThan(s.total, 95)
    }

    func testNewSourceHasLittleDataAndDefaultStability() {
        let s = SmartScore.compute(record: SmartSourceRecord(), hint: SmartQuality(tier: .fhd1080), context: wifi, now: now)
        XCTAssertTrue(s.littleData)
        XCTAssertEqual(s.stability, 70)
        XCTAssertEqual(s.speed, 60)
        XCTAssertEqual(s.quality, 75)
    }

    func testStallsAndSlowSpeedLowerTheScore() {
        let good = SmartScore.compute(record: record(), context: wifi, now: now)
        let bad = SmartScore.compute(record: record(failures: 1, stalls: 3, speedRatio: 0.8), context: wifi, now: now)
        XCTAssertLessThan(bad.stability, good.stability)
        XCTAssertLessThan(bad.speed, 40)
        XCTAssertLessThan(bad.total, good.total)
    }

    func testOldDaysWeighLess() {
        // Failing a month ago, fine this week: mostly fine.
        var r = SmartSourceRecord()
        for d in 30..<40 { r.update(on: now.addingTimeInterval(-Double(d) * 86400), context: wifi) { $0.searches = 5; $0.searchFailures = 5 } }
        for d in 0..<5 { r.update(on: now.addingTimeInterval(-Double(d) * 86400), context: wifi) { $0.searches = 5 } }
        let p = SmartSourceProfile(record: r, context: wifi, now: now)
        XCTAssertGreaterThan(p.successRate ?? 0, 0.6)
    }

    func testContextUsedAloneWhenItHasEnough() {
        var r = SmartSourceRecord()
        let cell = SmartContext(network: .cellular, dayPart: .peak)
        r.update(on: now, context: wifi) { $0.searches = 10; $0.speedRatioSum = 3; $0.speedSamples = 1 }
        r.update(on: now, context: cell) { $0.searches = 10; $0.speedRatioSum = 0.6; $0.speedSamples = 1 }
        XCTAssertEqual(SmartSourceProfile(record: r, context: cell, now: now).speedRatio, 0.6)
        XCTAssertEqual(SmartSourceProfile(record: r, context: wifi, now: now).speedRatio, 3)
        let unseen = SmartContext(network: .wired, dayPart: .offPeak)
        XCTAssertEqual(SmartSourceProfile(record: r, context: unseen, now: now).speedRatio ?? 0, 1.8, accuracy: 0.001)
    }

    func testRecordKeeps90Days() {
        var r = SmartSourceRecord()
        r.update(on: now.addingTimeInterval(-100 * 86400), context: wifi) { $0.searches = 1 }
        r.update(on: now, context: wifi) { $0.searches = 1 }
        XCTAssertEqual(r.days.count, 1)
    }

    func testDuller4KEpisodeDoesNotDemote() {
        var r = SmartSourceRecord()
        r.measured(SmartQuality(tier: .uhd4k), at: now)
        r.measured(SmartQuality(tier: .hd720), at: now.addingTimeInterval(86400))
        XCTAssertEqual(r.bestQuality?.tier, .uhd4k)
        r.measured(SmartQuality(tier: .hd720), at: now.addingTimeInterval(31 * 86400))
        XCTAssertEqual(r.bestQuality?.tier, .hd720)
    }

    func testClasses() {
        var dead = SmartSourceRecord()
        for _ in 0..<3 { dead.outcome(false, at: now) }
        XCTAssertEqual(SmartSourceClass.classify(record: dead, now: now), .dead)
        // Three failures but an answer yesterday: not dead.
        var flaky = dead
        flaky.lastSuccess = now.addingTimeInterval(-86400)
        XCTAssertNotEqual(SmartSourceClass.classify(record: flaky, now: now), .dead)
        // 80% failing over at least five requests.
        var failing = SmartSourceRecord()
        failing.update(on: now, context: wifi) { $0.searches = 10; $0.searchFailures = 9 }
        failing.outcome(true, at: now.addingTimeInterval(-3600)); failing.outcome(false, at: now)
        XCTAssertEqual(SmartSourceClass.classify(record: failing, now: now), .dead)

        var login = record(); login.needsLogin = true
        XCTAssertEqual(SmartSourceClass.classify(record: login, now: now), .needsLogin)
        var uhd = record(); uhd.measured(SmartQuality(tier: .uhd4k), at: now)
        XCTAssertEqual(SmartSourceClass.classify(record: uhd, now: now), .uhd4k)
        var fhd = record(); fhd.measured(SmartQuality(tier: .fhd1080), at: now)
        XCTAssertEqual(SmartSourceClass.classify(record: fhd, now: now), .fhd1080)
        XCTAssertEqual(SmartSourceClass.classify(record: record(), now: now), .stable)
        XCTAssertEqual(SmartSourceClass.classify(record: SmartSourceRecord(), now: now), .normal)
        // A successful answer clears "needs login".
        var back = login; back.outcome(true, at: now)
        XCTAssertFalse(back.needsLogin)
    }

    func testTranscodedDriveCappedAt1080() {
        var r = record(); r.measured(SmartQuality(tier: .uhd4k), at: now); r.transcoded = true
        XCTAssertEqual(SmartScore.compute(record: r, context: wifi, now: now).quality, 75)
    }

    func testExplorationPicksStalest() {
        let picks = SmartExploration.pick([("a", now), ("b", nil), ("c", now.addingTimeInterval(-4 * 86400)), ("d", now.addingTimeInterval(-10 * 86400))], now: now)
        XCTAssertEqual(picks, ["b", "d"])
    }

    // MARK: HLS

    let master = """
    #EXTM3U
    #EXT-X-STREAM-INF:BANDWIDTH=2500000,RESOLUTION=1280x720,CODECS="avc1.64001f,mp4a.40.2"
    720/index.m3u8
    #EXT-X-STREAM-INF:BANDWIDTH=16000000,AVERAGE-BANDWIDTH=12000000,RESOLUTION=3840x2160,CODECS="hvc1.2.4.L150,mp4a.40.2",VIDEO-RANGE=PQ
    2160/index.m3u8
    #EXT-X-STREAM-INF:BANDWIDTH=6000000,RESOLUTION=1920x1080,CODECS="avc1.640028,mp4a.40.2"
    1080/index.m3u8
    """

    func testMasterVariants() {
        let v = SmartHLS.variants(master)
        XCTAssertEqual(v.map(\.uri), ["2160/index.m3u8", "1080/index.m3u8", "720/index.m3u8"])
        XCTAssertEqual(v[0].quality.tier, .uhd4k)
        XCTAssertEqual(v[0].quality.range, .hdr)
        XCTAssertEqual(v[0].quality.bitrate, 12e6)
        XCTAssertEqual(v[0].quality.codec, "HEVC")
        XCTAssertTrue(SmartHLS.isMaster(master))
        XCTAssertNil(SmartHLS.media(master))
    }

    func testDolbyVisionFromCodecs() {
        let text = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=20000000,RESOLUTION=3840x2160,CODECS=\"dvh1.08.06\"\nv.m3u8\n"
        XCTAssertEqual(SmartHLS.variants(text).first?.quality.range, .dolbyVision)
    }

    func media(_ durations: [Double], ads: [Int: [Double]] = [:], host: String = "cdn.a") -> String {
        var lines = ["#EXTM3U", "#EXT-X-TARGETDURATION:10"]
        for (i, d) in durations.enumerated() {
            if let ad = ads[i] {
                lines.append("#EXT-X-DISCONTINUITY")
                for (k, a) in ad.enumerated() { lines.append("#EXTINF:\(a),"); lines.append("https://ads.example/x/\(k).ts") }
                lines.append("#EXT-X-DISCONTINUITY")
            }
            lines.append("#EXTINF:\(d),"); lines.append("https://\(host)/film/\(i).ts")
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n")
    }

    func film(_ n: Int, seed: Int = 7) -> [Double] {
        var x = UInt64(seed), out: [Double] = []
        for _ in 0..<n { x = x &* 6364136223846793005 &+ 1442695040888963407; out.append(4 + Double((x >> 33) % 600) / 100) }
        return out
    }

    func testMediaAndAds() throws {
        let durations = film(50)
        let text = media(durations, ads: [20: [5, 5, 5]])
        let m = try XCTUnwrap(SmartHLS.media(text))
        XCTAssertEqual(m.segments.count, 53)
        XCTAssertTrue(m.ended)
        let runs = SmartHLS.adRuns(m, base: nil)
        XCTAssertEqual(runs, [20..<23])
        XCTAssertEqual(SmartHLS.content(m, base: nil).segments.count, 50)
        // No discontinuities: no ads.
        XCTAssertEqual(SmartHLS.adRuns(try XCTUnwrap(SmartHLS.media(media(durations))), base: nil), [])
    }

    // MARK: Alignment

    func testAlignmentWithDifferentIntroAndAd() throws {
        let body = film(80)
        // B has a 12.5 s intro card the A copy lacks, and A has an ad break B lacks.
        let a = try XCTUnwrap(SmartHLS.media(media(body, ads: [10: [6, 6]])))
        let b = try XCTUnwrap(SmartHLS.media(media([12.5] + body, host: "cdn.b")))
        let startsBody = SegmentAlignment.starts(body)
        // A moment 3 s into body segment 40: in A after the 12 s ad, in B after the 12.5 s intro.
        let tA = startsBody[40] + 3 + 12
        guard case .exact(let tB) = SegmentAlignment.map(tA, from: a, to: b) else { return XCTFail("no exact match") }
        XCTAssertEqual(tB, startsBody[40] + 3 + 12.5, accuracy: 0.001)
        XCTAssertTrue(SegmentAlignment.sameEncode(a, b))
    }

    func testAlignmentRefusesDifferentEncodes() throws {
        let a = try XCTUnwrap(SmartHLS.media(media(film(60, seed: 1))))
        let b = try XCTUnwrap(SmartHLS.media(media(film(60, seed: 2))))
        XCTAssertEqual(SegmentAlignment.map(100, from: a, to: b), .none)
        XCTAssertFalse(SegmentAlignment.sameEncode(a, b))
    }

    func testUniformSegments() throws {
        let a = try XCTUnwrap(SmartHLS.media(media(Array(repeating: 10, count: 30))))
        let b = try XCTUnwrap(SmartHLS.media(media(Array(repeating: 10, count: 30), host: "b")))
        let c = try XCTUnwrap(SmartHLS.media(media(Array(repeating: 10, count: 31), host: "c")))
        XCTAssertEqual(SegmentAlignment.map(123, from: a, to: b), .exact(123))
        XCTAssertEqual(SegmentAlignment.map(123, from: a, to: c), .none)
    }

    // MARK: Title match and episodes

    func testMatchLevels() {
        let a = SmartWork(title: "繁花 4K 国语", year: 2023, doubanID: "35411888", episodeCount: 30)
        XCTAssertEqual(SmartTitleMatch.level(a, SmartWork(title: "Blossoms", doubanID: "35411888")), .identity)
        XCTAssertEqual(SmartTitleMatch.level(a, SmartWork(title: "繁花", doubanID: "1")), .none)
        let plain = SmartWork(title: "繁花[更新至30集]", year: 2023, episodeCount: 30)
        XCTAssertEqual(SmartTitleMatch.level(SmartWork(title: "繁花 1080P", year: 2023, episodeCount: 29), plain), .nameYear)
        XCTAssertEqual(SmartTitleMatch.level(SmartWork(title: "繁花", year: 2023, episodeCount: 24), plain), .nameOnly)
        XCTAssertEqual(SmartTitleMatch.level(SmartWork(title: "繁花"), plain), .nameOnly)
        XCTAssertEqual(SmartTitleMatch.level(SmartWork(title: "繁花", year: 2010), plain), .none)
        XCTAssertEqual(SmartTitleMatch.level(SmartWork(title: "繁花", year: 2023, duration: 2700), SmartWork(title: "繁花", year: 2023, duration: 2400)), .nameOnly)
        // Seasons differ: not the same work, even with one Douban id written on both.
        XCTAssertEqual(SmartTitleMatch.level(SmartWork(title: "庆余年 第二季", doubanID: "x"), SmartWork(title: "庆余年 第一季", doubanID: "x")), .none)
        XCTAssertEqual(SmartTitleMatch.season(in: "庆余年 第二季"), 2)
        XCTAssertEqual(SmartTitleMatch.season(in: "The Bear S03"), 3)
        XCTAssertEqual(SmartTitleMatch.normalize("庆余年 第二季 4K"), SmartTitleMatch.normalize("庆余年"))
        XCTAssertTrue(SmartMatchLevel.nameYear.automatic)
        XCTAssertFalse(SmartMatchLevel.nameOnly.automatic)
    }

    func testEpisodes() {
        XCTAssertEqual(SmartEpisode.episode("第3集"), 3)
        XCTAssertEqual(SmartEpisode.episode("第十二集"), 12)
        XCTAssertEqual(SmartEpisode.episode("第二十三话"), 23)
        XCTAssertEqual(SmartEpisode.episode("EP03"), 3)
        XCTAssertEqual(SmartEpisode.episode("S01E07"), 7)
        XCTAssertEqual(SmartEpisode.episode("Show.S02E10.2160p.mkv"), 10)
        XCTAssertEqual(SmartEpisode.episode("03"), 3)
        XCTAssertEqual(SmartEpisode.episode("12.mp4"), 12)
        XCTAssertNil(SmartEpisode.episode("预告片"))
        XCTAssertNil(SmartEpisode.episode("第3集 花絮"))
        XCTAssertEqual(SmartEpisode.number("一百零五"), 105)
        XCTAssertEqual(SmartEpisode.counterpart(of: 2, in: ["第1集", "第2集", "第3集"], among: ["预告", "EP01", "EP02", "EP03"]), 3)
        XCTAssertEqual(SmartEpisode.counterpart(of: 1, in: ["A", "B", "C"], among: ["x", "y", "z"]), 1)
        XCTAssertNil(SmartEpisode.counterpart(of: 1, in: ["A", "B", "C"], among: ["x", "y"]))
    }

    // MARK: Picker

    func score(_ total: Double, speed: Double = 80, start: Double = 80, stability: Double = 80) -> SmartScore {
        SmartScore(total: total, quality: 0, speed: speed, start: start, stability: stability, littleData: false)
    }

    func testAdaptivePicksSharpestThatFits() {
        let uhd = SmartQuality(tier: .uhd4k, bitrate: 15e6), fhd = SmartQuality(tier: .fhd1080, bitrate: 5e6)
        let a = SmartCandidate(id: "a", match: .identity, score: score(80), variants: [uhd, fhd], measuredSpeed: 10e6)
        let b = SmartCandidate(id: "b", match: .nameYear, score: score(70), variants: [uhd], measuredSpeed: 30e6)
        let c = SmartCandidate(id: "c", match: .nameOnly, score: score(99), variants: [uhd], measuredSpeed: 90e6)
        let r = SmartPicker.rank([a, b, c], mode: .adaptive)
        XCTAssertEqual(r.ranked.map(\.candidate.id), ["b", "a"])
        XCTAssertEqual(r.ranked[0].variant?.tier, .uhd4k)
        XCTAssertEqual(r.ranked[1].variant?.tier, .fhd1080)
        XCTAssertEqual(r.uncertain.map(\.id), ["c"])
    }

    func testAdaptiveFallsBackWhenNothingFits() {
        let uhd = SmartQuality(tier: .uhd4k, bitrate: 15e6), fhd = SmartQuality(tier: .fhd1080, bitrate: 5e6)
        let a = SmartCandidate(id: "a", match: .identity, score: score(80), variants: [uhd], measuredSpeed: 3e6)
        let b = SmartCandidate(id: "b", match: .identity, score: score(60), variants: [fhd], measuredSpeed: 7e6)
        let r = SmartPicker.rank([a, b], mode: .adaptive)
        XCTAssertEqual(r.chosen?.candidate.id, "b")
    }

    func testQualityAndSmoothModes() {
        let a = SmartCandidate(id: "a", match: .identity, score: score(60, speed: 30, stability: 40), variants: [SmartQuality(tier: .uhd4k, bitrate: 20e6)], measuredSpeed: 5e6)
        let b = SmartCandidate(id: "b", match: .identity, score: score(85, speed: 95, stability: 95), variants: [SmartQuality(tier: .fhd1080, bitrate: 5e6)])
        XCTAssertEqual(SmartPicker.rank([a, b], mode: .quality).chosen?.candidate.id, "a")
        XCTAssertEqual(SmartPicker.rank([a, b], mode: .smooth).chosen?.candidate.id, "b")
    }

    func testLockedQuality() {
        let a = SmartCandidate(id: "a", match: .identity, score: score(90), variants: [SmartQuality(tier: .fhd1080, bitrate: 5e6)])
        let b = SmartCandidate(id: "b", match: .identity, score: score(50), variants: [SmartQuality(tier: .uhd4k, bitrate: 15e6), SmartQuality(tier: .fhd1080, bitrate: 5e6)])
        let c = SmartCandidate(id: "c", match: .identity, score: score(40), hint: SmartQuality(tier: .uhd4k))
        let r = SmartPicker.rank([a, b, c], mode: .adaptive, choice: .uhd4k, bandwidth: 1e6)
        XCTAssertEqual(r.ranked.map(\.candidate.id), ["b", "c"])
        XCTAssertEqual(r.ranked[0].variant?.tier, .uhd4k)
        XCTAssertNil(r.ranked[1].variant)
        let none = SmartPicker.rank([a], mode: .adaptive, choice: .uhd4k)
        XCTAssertTrue(none.lockUnavailable)
        XCTAssertEqual(none.chosen?.candidate.id, "a")
    }

    func testDeadAndLoginSourcesNotPicked() {
        let a = SmartCandidate(id: "a", match: .identity, score: score(90), unavailable: true)
        let b = SmartCandidate(id: "b", match: .identity, score: score(10), isDrive: true)
        XCTAssertEqual(SmartPicker.rank([a, b], mode: .adaptive).ranked.map(\.candidate.id), ["b"])
    }

    // MARK: Switching

    func testSwitchPolicy() {
        var p = SmartSwitchPolicy()
        p.started(at: now)
        XCTAssertEqual(p.stallBegan(at: now.addingTimeInterval(5)), .stay)
        p.stallEnded(at: now.addingTimeInterval(6))
        XCTAssertEqual(p.stallBegan(at: now.addingTimeInterval(40)), .switchNow(.stalls))
        p.started(at: now.addingTimeInterval(41))
        // A stall that lasts over 8 s.
        _ = p.stallBegan(at: now.addingTimeInterval(100))
        XCTAssertEqual(p.tick(at: now.addingTimeInterval(105), throughput: nil, bitrate: nil), .stay)
        XCTAssertEqual(p.tick(at: now.addingTimeInterval(109), throughput: nil, bitrate: nil), .switchNow(.longStall))
        p.started(at: now.addingTimeInterval(110))
        XCTAssertEqual(p.failed(), .switchNow(.failed))
        XCTAssertEqual(p.switches, 3)
        XCTAssertEqual(p.failed(), .askUser(.failed))
        p.undone()
        XCTAssertEqual(p.failed(), .switchNow(.failed))
        p.reset()
        XCTAssertEqual(p.switches, 0)
    }

    /// A decision that moved nothing gives its switch back and watches the source again from then.
    func testSwitchPolicyNotSwitched() {
        var p = SmartSwitchPolicy()
        p.started(at: now)
        for i in 0..<5 {
            XCTAssertEqual(p.failed(), .switchNow(.failed), "attempt \(i)")
            p.notSwitched(at: now.addingTimeInterval(Double(i)))
        }
        XCTAssertEqual(p.switches, 0)
        // Watched again: a standby is prepared once it has played steadily.
        XCTAssertEqual(p.tick(at: now.addingTimeInterval(40), throughput: nil, bitrate: nil), .prepareStandby)
        // Zero buffer is a stall like any other: two in the window move.
        XCTAssertEqual(p.stallBegan(at: now.addingTimeInterval(50)), .stay)
        p.stallEnded(at: now.addingTimeInterval(51))
        XCTAssertEqual(p.stallBegan(at: now.addingTimeInterval(60)), .switchNow(.stalls))
        XCTAssertEqual(p.switches, 1)
    }

    func testPredictiveAndStandby() {
        var p = SmartSwitchPolicy()
        p.started(at: now)
        XCTAssertEqual(p.tick(at: now.addingTimeInterval(10), throughput: 9e6, bitrate: 5e6), .stay)
        XCTAssertEqual(p.tick(at: now.addingTimeInterval(31), throughput: 9e6, bitrate: 5e6), .prepareStandby)
        XCTAssertEqual(p.tick(at: now.addingTimeInterval(60), throughput: 9e6, bitrate: 5e6), .stay)
        XCTAssertEqual(p.tick(at: now.addingTimeInterval(632), throughput: 9e6, bitrate: 5e6), .prepareStandby)
        XCTAssertEqual(p.tick(at: now.addingTimeInterval(640), throughput: 4e6, bitrate: 5e6), .stay)
        XCTAssertEqual(p.tick(at: now.addingTimeInterval(650), throughput: 4e6, bitrate: 5e6), .stay)
        XCTAssertEqual(p.tick(at: now.addingTimeInterval(661), throughput: 4e6, bitrate: 5e6), .switchNow(.slowDownload))
        // Speed recovering resets the clock.
        var q = SmartSwitchPolicy(); q.started(at: now)
        _ = q.tick(at: now.addingTimeInterval(1), throughput: 1, bitrate: 5)
        _ = q.tick(at: now.addingTimeInterval(15), throughput: 9, bitrate: 5)
        XCTAssertEqual(q.tick(at: now.addingTimeInterval(25), throughput: 1, bitrate: 5), .stay)
    }

    func testResumeMapping() {
        XCTAssertEqual(ResumeMapping.position(600, from: 2700, to: 2700), .seek(597, estimated: false))
        XCTAssertEqual(ResumeMapping.position(600, from: 2700, to: 2710), .seek(597, estimated: false))
        guard case .seek(let t, true) = ResumeMapping.position(600, from: 2700, to: 2750) else { return XCTFail() }
        XCTAssertEqual(t, 600 * 2750 / 2700 - 8, accuracy: 0.01)
        XCTAssertEqual(ResumeMapping.position(600, from: 2700, to: 3000), .ask)
        XCTAssertEqual(ResumeMapping.position(600, from: 2700, to: 3000, alignment: .exact(612)), .seek(611, estimated: false))
        XCTAssertEqual(ResumeMapping.position(2, from: nil, to: nil), .seek(0, estimated: false))
    }

    // MARK: Stitching

    func testStitchPairsSameEncodeSegments() throws {
        let body = film(40)
        let a = try XCTUnwrap(SmartHLS.media(media(body)))
        let b = try XCTUnwrap(SmartHLS.media(media([12.5] + body, host: "cdn.b")))
        let stitch = SmartStitch()
        XCTAssertEqual(stitch.register(from: a, base: nil, to: b, toBase: nil), 40)
        XCTAssertEqual(stitch.alternate(for: URL(string: "https://cdn.a/film/7.ts")!)?.url, URL(string: "https://cdn.b/film/8.ts")!)
        let c = try XCTUnwrap(SmartHLS.media(media(film(40, seed: 3), host: "cdn.c")))
        XCTAssertEqual(SmartStitch().register(from: a, base: nil, to: c, toBase: nil), 0)
    }

    // MARK: Review round 1

    func testStitchRefusesUniformProtectedAndMismatched() throws {
        let uniformA = try XCTUnwrap(SmartHLS.media(media(Array(repeating: 6, count: 30))))
        let uniformB = try XCTUnwrap(SmartHLS.media(media(Array(repeating: 6, count: 30), host: "b")))
        XCTAssertEqual(SmartStitch().register(from: uniformA, base: nil, to: uniformB, toBase: nil), 0, "fixed-length segments prove nothing")
        XCTAssertFalse(SegmentAlignment.sameEncode(uniformA, uniformB, uniform: false))
        let body = film(40)
        let plain = try XCTUnwrap(SmartHLS.media(media(body)))
        let keyed = try XCTUnwrap(SmartHLS.media("#EXT-X-KEY:METHOD=AES-128,URI=\"k\"\n" + media(body, host: "k")))
        XCTAssertTrue(keyed.protected)
        XCTAssertEqual(SmartStitch().register(from: plain, base: nil, to: keyed, toBase: nil), 0)
        let none = try XCTUnwrap(SmartHLS.media("#EXT-X-KEY:METHOD=NONE\n" + media(body, host: "n")))
        XCTAssertFalse(none.protected)
        let stitch = SmartStitch()
        XCTAssertEqual(stitch.register(from: plain, base: nil, to: none, toBase: nil, headers: ["Referer": "x"]), 40)
        XCTAssertEqual(stitch.alternate(for: URL(string: "https://cdn.a/film/3.ts")!)?.headers["Referer"], "x")
        XCTAssertEqual(SegmentAlignment.indexOffset(plain, try XCTUnwrap(SmartHLS.media(media([12.5, 3] + body)))), 2)
    }

    func testNormalizeKeepsBracketedNames() {
        XCTAssertFalse(SmartTitleMatch.normalize("《三体》").isEmpty)
        XCTAssertEqual(SmartTitleMatch.normalize("《三体》"), SmartTitleMatch.normalize("三体"))
        XCTAssertEqual(SmartTitleMatch.normalize("Watchmen"), "watchmen")
        XCTAssertEqual(SmartTitleMatch.normalize("Hdtv Show HD"), "hdtvshow")
        XCTAssertEqual(SmartTitleMatch.normalize("繁花[更新至30集]"), "繁花")
    }

    func testOneSuccessClearsDead() {
        var r = SmartSourceRecord()
        r.update(on: now, context: wifi) { $0.searches = 10; $0.searchFailures = 9 }
        for _ in 0..<3 { r.outcome(false, at: now) }
        XCTAssertTrue(SmartSourceClass.isDead(r, now: now))
        r.outcome(true, at: now)
        XCTAssertFalse(SmartSourceClass.isDead(r, now: now))
    }

    func testSmoothOrderIsConsistent() {
        // Scores 2.5 apart in a chain: a strict weak order never says a < b < c < a.
        var picks: [SmartCandidate] = []
        for i in 0..<12 {
            let step = Double(i)
            let tier: SmartQuality.Tier = i % 2 == 0 ? .uhd4k : .fhd1080
            let value: SmartScore = score(50 + step, speed: 40 + 2 * step, stability: 40 + 2 * step)
            picks.append(SmartCandidate(id: String(i), match: .identity, score: value, variants: [SmartQuality(tier: tier)]))
        }
        let ranked = SmartPicker.rank(picks.shuffled(), mode: .smooth).ranked.map(\.candidate.id)
        let again = SmartPicker.rank(picks.reversed(), mode: .smooth).ranked.map(\.candidate.id)
        XCTAssertEqual(Set(ranked), Set(again))
        XCTAssertEqual(ranked.first, again.first)
    }
}
