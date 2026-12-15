import XCTest
@testable import TVCore

/// After the third on-device test: a lock or a stall never lands on a lower or unknown tier, line names that lied are
/// learnt across titles, a file's own name beats the title's, probes read the picture from the stream's bytes, and
/// dated variety episodes match exactly or not at all.
final class SmartSourceRound4Tests: XCTestCase {
    // MARK: Probe tier from the stream's own bytes

    func testSniffReadsThePictureOfEachContainer() {
        XCTAssertEqual(SmartPictureSniff.size(SmartSniffFixtures.h264TS720), .init(width: 1280, height: 720))
        XCTAssertEqual(SmartPictureSniff.size(SmartSniffFixtures.hevcTS4K), .init(width: 3840, height: 2160))
        XCTAssertEqual(SmartPictureSniff.size(SmartSniffFixtures.h264MKV1080), .init(width: 1920, height: 1080))
        XCTAssertEqual(SmartPictureSniff.size(SmartSniffFixtures.hevcMKV3840x1600)?.tier, .uhd4k)
        XCTAssertEqual(SmartPictureSniff.size(SmartSniffFixtures.h264FMP42560), .init(width: 2560, height: 1080))
    }

    func testSniffFindsASegmentBehindAPictureHeaderAndRefusesNoise() {
        // Some hosts serve segments as ".png" with a picture header in front of the transport stream.
        var disguised = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + [UInt8](repeating: 0, count: 120))
        disguised.append(SmartSniffFixtures.h264TS720)
        XCTAssertEqual(SmartPictureSniff.size(disguised)?.tier, .hd720)
        var rng = SystemRandomNumberGenerator()
        let noise = Data((0..<200_000).map { _ in UInt8.random(in: 0...255, using: &rng) })
        _ = SmartPictureSniff.size(noise) // never crashes; may or may not find something plausible
        XCTAssertNil(SmartPictureSniff.size(Data(repeating: 0x47, count: 50_000)), "a run of sync bytes says nothing")
        XCTAssertNil(SmartPictureSniff.size(SmartSniffFixtures.h264MKV1080.prefix(40)))
        XCTAssertNil(SmartPictureSniff.size(SmartSniffFixtures.h264TS720.prefix(300)))
    }

    // MARK: Tiers: file name over title, line names that lied

    func testFileNameBeatsTitleNamesAndSourceHistory() {
        var e = SmartTierGuess.Evidence()
        e.episodeName = "Stranger.Things.2017.S02E08.V2.1080p.NF.WEB-DL.H265.DDP5.1 [1.96GB]"
        e.titleNames = ["怪奇物语第二季 4K 杜比视界"]
        XCTAssertEqual(SmartTierGuess.resolve(e), .init(tier: .fhd1080, basis: .fileName))
        // An episode called 高清 says nothing about resolution: the line's name decides.
        var film = SmartTierGuess.Evidence()
        film.episodeName = "英语高清正片"
        film.lineName = "VIP4K"
        XCTAssertEqual(SmartTierGuess.resolve(film), .init(tier: .uhd4k, basis: .name))
        // The stream's own bytes beat every name.
        e.probed = .uhd4k
        XCTAssertEqual(SmartTierGuess.resolve(e).tier, .uhd4k)
        // What the player showed on this line beats the bytes of a probe.
        e.measuredLine = .fhd1080
        XCTAssertEqual(SmartTierGuess.resolve(e), .init(tier: .fhd1080, basis: .measured))
        XCTAssertEqual(SmartTierGuess.resolutionToken(in: "第1080集"), .unknown)
        XCTAssertEqual(SmartTierGuess.resolutionToken(in: "Interstellar.2014.2160p.UHD"), .uhd4k)
    }

    func testALineNameThatLiedIsLearntAcrossTitles() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "smart.round4.\(UUID().uuidString)"))
        let tiers = SmartMeasuredTiers(defaults: defaults)
        let source = "x|nodejs_xiaopingguo"
        tiers.record(source: source, title: SmartQualityLock.scope(forTitle: "此刻的生活"), line: "超级无敌4k", width: 1280, height: 640)
        // Another title, the same line name (spelt a little differently).
        XCTAssertEqual(tiers.lineTier(source: source, line: "超级无敌 4K"), .hd720)
        XCTAssertNil(tiers.lineTier(source: "x|nodejs_other", line: "超级无敌4k"))
        XCTAssertNil(tiers.tier(source: source, title: SmartQualityLock.scope(forTitle: "怪奇物语第二季")),
                     "another title's picture is not this title's")
        var e = SmartTierGuess.Evidence()
        e.lineName = "超级无敌4k"
        e.lineHistory = tiers.lineTier(source: source, line: "超级无敌4k")
        XCTAssertEqual(SmartTierGuess.resolve(e), .init(tier: .hd720, basis: .lineHistory))
        // A line that kept its word keeps its name.
        tiers.record(source: "x|nodejs_juzhi", title: "a", line: "VIP4K", width: 3840, height: 1620)
        var honest = SmartTierGuess.Evidence()
        honest.lineName = "VIP4K"
        honest.lineHistory = tiers.lineTier(source: "x|nodejs_juzhi", line: "VIP4K")
        XCTAssertEqual(SmartTierGuess.resolve(honest).tier, .uhd4k)
        // Persisted.
        XCTAssertEqual(SmartMeasuredTiers(defaults: defaults).lineTier(source: source, line: "超级无敌4k"), .hd720)
    }

    // MARK: Moves under a lock and on a stall

    func testAStallNeverLandsLowerOrUnknown() {
        let now = Date()
        func check(_ playing: SmartQuality.Tier, _ candidate: SmartQuality.Tier, lock: SmartQuality.Tier? = nil) -> SmartNoOp? {
            SmartMoveGuard.check(.stall, playing: playing, candidate: candidate, leftAt: nil, rejectedAt: nil, now: now, lock: lock)
        }
        // 05:12:32: playing 4K under the 4K lock, a stall: 热播影视 1080P refused, nodejs_ouge (tier unknown) refused too.
        XCTAssertEqual(check(.uhd4k, .fhd1080, lock: .uhd4k), .lowerTier)
        XCTAssertEqual(check(.uhd4k, .unknown, lock: .uhd4k), .unknownTier)
        // 05:13:56: playing 1080P, xiaopingguo 720P refused.
        XCTAssertEqual(check(.fhd1080, .hd720, lock: .uhd4k), .lowerTier)
        XCTAssertNil(check(.fhd1080, .fhd1080, lock: .uhd4k), "the same tier is no downgrade")
        XCTAssertNil(check(.fhd1080, .uhd4k))
        XCTAssertEqual(check(.fhd1080, .unknown), .unknownTier)
        XCTAssertNil(check(.unknown, .unknown), "nothing known on either side, no lock: a stall may try")
        XCTAssertEqual(check(.unknown, .hd720, lock: .uhd4k), .lowerTier)
        // 画质铁律 (round 5): not even a failure goes lower.
        XCTAssertEqual(SmartMoveGuard.check(.failure, playing: .uhd4k, candidate: .hd720, leftAt: nil, rejectedAt: nil, now: now, lock: .uhd4k), .lowerTier)
        XCTAssertNil(SmartMoveGuard.check(.failure, playing: .uhd4k, candidate: .uhd4k, leftAt: nil, rejectedAt: nil, now: now, lock: nil))
    }

    func testAFailureTriesOnlySameOrHigher() {
        let tiers: [SmartQuality.Tier] = [.fhd1080, .unknown, .hd720, .uhd4k, .unknown, .qhd2k]
        XCTAssertEqual(SmartMoveGuard.failureOrder(tiers, playing: .uhd4k, lock: .uhd4k), [3])
        XCTAssertEqual(SmartMoveGuard.failureOrder(tiers, playing: .fhd1080, lock: nil), [0, 3, 5])
        XCTAssertEqual(SmartMoveGuard.failureOrder(tiers, playing: .unknown, lock: nil), Array(tiers.indices))
    }

    // MARK: Dated variety episodes

    typealias Item = SmartEpisodeMatch.Item

    func testDatedEpisodeKeys() {
        let k = SmartEpisodeMatch.key("20261211.沉浸版上")
        XCTAssertEqual(k.date, "20261211"); XCTAssertEqual(k.part, 1); XCTAssertEqual(k.cuts, ["沉浸"]); XCTAssertNil(k.number)
        XCTAssertEqual(SmartEpisodeMatch.key("20261210下").part, 3)
        XCTAssertEqual(SmartEpisodeMatch.key("20261030加更版").cuts, ["加更"])
        XCTAssertEqual(SmartEpisodeMatch.key("2026-12-10 下").date, "20261210")
        let numbered = SmartEpisodeMatch.key("14-第08期（下）：厉娜许飞相互仰望 青稚白小纯赛场竞技 [6.27GB]")
        XCTAssertNil(numbered.date); XCTAssertEqual(numbered.number, 8); XCTAssertEqual(numbered.part, 3)
        XCTAssertNil(SmartEpisodeMatch.key("第08期").part)
    }

    func testDatedEpisodesMatchExactlyOrNotAtAll() {
        let mine = ["20261211.沉浸版上", "20261211.沉浸版下", "20261211加更", "20261210上", "20261210下", "20261030加更版"]
            .map { Item(name: $0, flag: "线路一") }
        // 05:05:33: huajuan's list numbers by 期: "20261210下" is none of them (it matched "14-第08期（下）" by place).
        let huajuan = ["11-第07期（上）", "12-第07期（下）", "13-第08期（上）", "14-第08期（下）：厉娜许飞相互仰望"]
            .map { Item(name: $0, flag: "夸克") }
        XCTAssertNil(SmartEpisodeMatch.index(current: mine[4], playing: mine, theirs: huajuan))
        XCTAssertNil(SmartEpisodeMatch.index(current: mine[0], playing: mine, theirs: huajuan))
        // A dated list: the same date, part and cut only.
        let dated = ["20261210上", "20261210下", "20261211上", "20261211下", "20261211.沉浸版上", "2026-12-11 加更"]
            .map { Item(name: $0, flag: "线路二") }
        XCTAssertEqual(SmartEpisodeMatch.index(current: mine[4], playing: mine, theirs: dated), 1)
        XCTAssertEqual(SmartEpisodeMatch.index(current: mine[0], playing: mine, theirs: dated), 4)
        XCTAssertNil(SmartEpisodeMatch.index(current: mine[1], playing: mine, theirs: dated), "沉浸版下 isn't 20261211下")
        XCTAssertEqual(SmartEpisodeMatch.index(current: mine[2], playing: mine, theirs: dated), 5)
        XCTAssertNil(SmartEpisodeMatch.index(current: mine[5], playing: mine, theirs: dated))
        XCTAssertEqual(SmartEpisodeMatch.holds("20261210下", in: dated.map(\.name)), true)
        XCTAssertEqual(SmartEpisodeMatch.holds("20261030加更版", in: dated.map(\.name)), false)
        XCTAssertNil(SmartEpisodeMatch.holds("20261210下", in: huajuan.map(\.name)), "nothing to compare: unknown, not a match")
    }

    func testNumberedEpisodesKeepTheirPartAndPlaceNeedsTheSameList() {
        let mine = ["第07期（上）", "第07期（下）", "第08期（上）", "第08期（下）"].map { Item(name: $0, flag: "a") }
        let theirs = ["第08期（上）", "第08期（下）", "第07期（上）", "第07期（下）"].map { Item(name: $0, flag: "b") }
        XCTAssertEqual(SmartEpisodeMatch.index(current: mine[3], playing: mine, theirs: theirs), 1)
        XCTAssertEqual(SmartEpisodeMatch.index(current: mine[0], playing: mine, theirs: theirs), 2)
        // Drive files by SxxEyy.
        let shows = (1...9).map { Item(name: "第0\($0)集", flag: "a") }
        let files = (1...9).map { Item(name: "Stranger.Things.2017.S02E0\($0).V2.1080p.NF.WEB-DL [1.9GB]", flag: "夸克") }
        XCTAssertEqual(SmartEpisodeMatch.index(current: shows[7], playing: shows, theirs: files), 7)
        // Unnumbered names: the same place only in a list of the same length.
        let a = ["甲", "乙", "丙"].map { Item(name: $0, flag: "a") }
        XCTAssertEqual(SmartEpisodeMatch.index(current: a[1], playing: a, theirs: ["子", "丑", "寅"].map { Item(name: $0, flag: "b") }), 1)
        XCTAssertNil(SmartEpisodeMatch.index(current: a[1], playing: a, theirs: ["子", "丑"].map { Item(name: $0, flag: "b") }))
        // A film still maps to their one feature.
        let film = [Item(name: "英语高清正片", flag: "VIP4K"), Item(name: "国语高清正片", flag: "VIP4K")]
        XCTAssertEqual(SmartEpisodeMatch.index(current: film[0], playing: film, theirs: [Item(name: "正片", flag: "x")]), 0)
    }
}

/// Source Scores' data: failure reasons in plain words, lines whose names lied, titles measured, exclusions, labels.
final class SmartSourceScoresDataTests: XCTestCase {
    func testFailureReasonsFromTheLog() {
        typealias R = SmartFailureReason
        XCTAssertEqual(R.classify("java.lang.NoClassDefFoundError: Could not initialize class com.github.catvod.spider.merge.T.G").category, .pluginIncompatible)
        XCTAssertEqual(R.classify("Invalid URL").category, .invalidAddress)
        XCTAssertEqual(R.classify("stream: HTTP 405"), R(category: .serverError, code: 405))
        XCTAssertEqual(R.classify("The source failed (HTTP 500): 此移动资源需要登录后读取原画文件").code, 500)
        XCTAssertEqual(R.classify("The source took too long to respond.").category, .timeout)
        XCTAssertEqual(R.classify("嗅探超时，没有拿到可播放的地址。").category, .timeout)
        XCTAssertEqual(R.classify("socket hang up").category, .network)
        XCTAssertEqual(R.classify("something odd").category, .other)
        var record = SmartSourceRecord()
        for i in 0..<8 { record.noteFailure(.search, reason: R(category: .timeout), at: Date(timeIntervalSince1970: Double(i))) }
        XCTAssertEqual(record.failureNotes?.count, 6)
        XCTAssertEqual(record.failureNotes?.last?.at, Date(timeIntervalSince1970: 7))
        // Older records without the field still decode.
        let old = try? JSONDecoder().decode(SmartSourceRecord.self, from: Data(#"{"days":[],"recent":[true],"needsLogin":false,"transcoded":false}"#.utf8))
        XCTAssertNotNil(old)
        XCTAssertNil(old?.failureNotes)
    }

    func testLinesAndTitlesPerSource() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "smart.scores.\(UUID().uuidString)"))
        let tiers = SmartMeasuredTiers(defaults: defaults)
        let s = "x|nodejs_xiaopingguo"
        tiers.record(source: s, title: SmartQualityLock.scope(forTitle: "此刻的生活"), line: "超级无敌4k", width: 1280, height: 640)
        tiers.record(source: s, title: SmartQualityLock.scope(forTitle: "怪奇物语第二季"), line: "高清", width: 1920, height: 1080,
                     now: Date().addingTimeInterval(5))
        let lines = tiers.lines(source: s)
        XCTAssertEqual(lines.count, 2)
        let lying = try XCTUnwrap(lines.first { $0.name == "超级无敌4k" })
        XCTAssertEqual(lying.claimed, .uhd4k); XCTAssertEqual(lying.measured, .hd720)
        let titles = tiers.titles(source: s)
        XCTAssertEqual(titles.count, 2)
        XCTAssertEqual(titles.first?.tier, .fhd1080)
        tiers.remove(source: s)
        XCTAssertTrue(tiers.lines(source: s).isEmpty)
        XCTAssertNil(tiers.lineTier(source: s, line: "超级无敌4k"))
    }

    func testExclusionsAndLabels() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "smart.excl.\(UUID().uuidString)"))
        XCTAssertFalse(SmartSourceExclusions.isExcluded("a", defaults: defaults))
        SmartSourceExclusions.set("a", excluded: true, defaults: defaults)
        XCTAssertTrue(SmartSourceExclusions.isExcluded("a", defaults: defaults))
        SmartSourceExclusions.set("a", excluded: false, defaults: defaults)
        XCTAssertFalse(SmartSourceExclusions.isExcluded("a", defaults: defaults))
        XCTAssertEqual(SmartSourceLabel.split("「盘」虎斑").badge, "盘")
        XCTAssertEqual(SmartSourceLabel.split("「盘」虎斑").name, "虎斑")
        XCTAssertEqual(SmartSourceLabel.split("【4K】 剧集").name, "剧集")
        XCTAssertNil(SmartSourceLabel.split("热播影视").badge)
        XCTAssertEqual(SmartSourceLabel.split("「只有标签」").name, "「只有标签」")
    }

    func testPluginGateKeepsTheViewerFirst() {
        let gate = SmartPluginGate()
        let now = Date()
        XCTAssertTrue(gate.tryEnter(urgent: false, now: now))
        XCTAssertFalse(gate.tryEnter(urgent: false, now: now), "background holds one slot")
        XCTAssertTrue(gate.tryEnter(urgent: true, now: now))
        gate.leave(); gate.leave()
        gate.userSearchBegan(now: now)
        XCTAssertFalse(gate.tryEnter(urgent: false, now: now), "the viewer is searching")
        XCTAssertTrue(gate.tryEnter(urgent: true, now: now), "a move waiting still goes")
        gate.leave()
        gate.userSearchEnded(now: now)
        XCTAssertFalse(gate.tryEnter(urgent: false, now: now.addingTimeInterval(2)), "a moment after the search")
        XCTAssertTrue(gate.tryEnter(urgent: false, now: now.addingTimeInterval(SmartPluginGate.userQuiet + 1)))
        XCTAssertTrue(SmartCandidateSearchPlan.urgent.shouldStop(decisive: 0, matches: 6))
        XCTAssertFalse(SmartCandidateSearchPlan.background.shouldStop(decisive: 0, matches: 30))
    }
}
