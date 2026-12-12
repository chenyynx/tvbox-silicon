import XCTest
@testable import TVCore

/// The fixes after the first device run (Docs/smart-source.md, "after the first device test").
final class SmartSourceFixesTests: XCTestCase {
    let now = Date(timeIntervalSinceReferenceDate: 820_000_000)

    // MARK: Tier without measurements

    func testTierFromNames() {
        XCTAssertEqual(SmartTierGuess.tier(inName: "蓝光4K"), .uhd4k)
        XCTAssertEqual(SmartTierGuess.tier(inName: "4K超清"), .uhd4k)
        XCTAssertEqual(SmartTierGuess.tier(inName: "2160P"), .uhd4k)
        XCTAssertEqual(SmartTierGuess.tier(inName: "UHD"), .uhd4k)
        XCTAssertEqual(SmartTierGuess.tier(inName: "超高清"), .uhd4k)
        XCTAssertEqual(SmartTierGuess.tier(inName: "神话蓝光"), .fhd1080)
        XCTAssertEqual(SmartTierGuess.tier(inName: "1080P"), .fhd1080)
        XCTAssertEqual(SmartTierGuess.tier(inName: "FHD"), .fhd1080)
        XCTAssertEqual(SmartTierGuess.tier(inName: "第04集 1080i"), .fhd1080)
        XCTAssertEqual(SmartTierGuess.tier(inName: "1440p"), .qhd2k)
        XCTAssertEqual(SmartTierGuess.tier(inName: "HD"), .hd720)
        XCTAssertEqual(SmartTierGuess.tier(inName: "高清线路"), .hd720)
        XCTAssertEqual(SmartTierGuess.tier(inName: "720p"), .hd720)
        XCTAssertEqual(SmartTierGuess.tier(inName: "标清"), .sd)
        // Words that only look like one.
        XCTAssertEqual(SmartTierGuess.tier(inName: "HDR"), .unknown)
        XCTAssertEqual(SmartTierGuess.tier(inName: "量子资源"), .unknown)
        XCTAssertEqual(SmartTierGuess.tier(inName: "第1080集"), .unknown)
        XCTAssertEqual(SmartTierGuess.tier(inName: "4K HDR"), .uhd4k)
        XCTAssertEqual(SmartTierGuess.tier(inNames: ["高清", "蓝光", "量子"]), .fhd1080)
        XCTAssertEqual(SmartTierGuess.tier(inNames: []), .unknown)
    }

    func testTierFromPlaylist() {
        let master = """
        #EXTM3U
        #EXT-X-STREAM-INF:BANDWIDTH=2000000,RESOLUTION=1280x720
        720/index.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=1920x1080
        1080/index.m3u8
        """
        XCTAssertEqual(SmartTierGuess.tier(inPlaylist: master), .fhd1080)
        XCTAssertEqual(SmartTierGuess.tier(inPlaylist: "#EXTM3U\n#EXTINF:10,\na.ts\n"), .unknown)
        XCTAssertEqual(SmartTierGuess.tier(inPlaylist: "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1\nx.m3u8\n"), .unknown)
    }

    func testMeasuredBeatsGuess() {
        let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=8000000,RESOLUTION=3840x2160\nx.m3u8\n"
        XCTAssertEqual(SmartTierGuess.resolve(measured: .hd720, playlist: master, names: ["4K"]),
                       .init(tier: .hd720, basis: .measured))
        XCTAssertEqual(SmartTierGuess.resolve(measured: .unknown, playlist: master, names: ["720P"]),
                       .init(tier: .uhd4k, basis: .playlist))
        XCTAssertEqual(SmartTierGuess.resolve(playlist: "#EXTM3U\n#EXTINF:4,\na.ts\n", names: ["神话蓝光"]),
                       .init(tier: .fhd1080, basis: .name))
        XCTAssertEqual(SmartTierGuess.resolve(names: ["量子"], sourceRecord: .uhd4k), .init(tier: .uhd4k, basis: .sourceRecord))
        XCTAssertEqual(SmartTierGuess.resolve(names: ["量子"]), .unknown)
    }

    func testQualityOptions() {
        let options = SmartQualityOptions.group([
            .init(id: "a", tier: .fhd1080, score: 60), .init(id: "b", tier: .uhd4k, score: 50),
            .init(id: "c", tier: .fhd1080, score: 80), .init(id: "d", tier: .unknown, score: 99),
            .init(id: "e", tier: .uhd4k, score: 50),
        ])
        XCTAssertEqual(options.map(\.tier), [.uhd4k, .fhd1080])
        XCTAssertEqual(options.map(\.count), [2, 2])
        // The best-scored plays; a tie keeps the first given.
        XCTAssertEqual(options.map(\.best), ["b", "c"])
        XCTAssertEqual(SmartQualityOptions.choice(for: .uhd4k), .uhd4k)
        XCTAssertNil(SmartQualityOptions.choice(for: .qhd2k))
    }

    // MARK: Upgrades and the lock

    func testLockDecisions() {
        typealias D = SmartUpgradeDecision
        XCTAssertEqual(D.decide(playing: .fhd1080, playingHasLock: false, standby: .uhd4k, lock: .uhd4k, upgrades: false, fits: false, alreadyUpgraded: true),
                       .switchTo(.lock))
        XCTAssertEqual(D.decide(playing: .uhd4k, playingHasLock: false, standby: .uhd4k, lock: .uhd4k, upgrades: true, fits: true, alreadyUpgraded: false),
                       .stay(.lockSatisfied))
        XCTAssertEqual(D.decide(playing: .fhd1080, playingHasLock: false, standby: nil, lock: .uhd4k, upgrades: true, fits: true, alreadyUpgraded: false),
                       .stay(.noStandby))
        XCTAssertEqual(D.decide(playing: .fhd1080, playingHasLock: false, standby: .fhd1080, lock: .uhd4k, upgrades: true, fits: true, alreadyUpgraded: false),
                       .stay(.lockNotFound))
    }

    func testUpgradeDecisions() {
        typealias D = SmartUpgradeDecision
        XCTAssertEqual(D.decide(playing: .fhd1080, playingHasLock: false, standby: .uhd4k, lock: .automatic, upgrades: true, fits: true, alreadyUpgraded: false),
                       .switchTo(.sharper))
        XCTAssertEqual(D.decide(playing: .unknown, playingHasLock: false, standby: .uhd4k, lock: .automatic, upgrades: true, fits: true, alreadyUpgraded: false),
                       .stay(.playingTierUnknown))
        XCTAssertEqual(D.decide(playing: .uhd4k, playingHasLock: false, standby: .uhd4k, lock: .automatic, upgrades: true, fits: true, alreadyUpgraded: false),
                       .stay(.notSharper))
        XCTAssertEqual(D.decide(playing: .hd720, playingHasLock: false, standby: .uhd4k, lock: .automatic, upgrades: true, fits: false, alreadyUpgraded: false),
                       .stay(.doesNotFit))
        XCTAssertEqual(D.decide(playing: .hd720, playingHasLock: false, standby: .uhd4k, lock: .automatic, upgrades: false, fits: true, alreadyUpgraded: false),
                       .stay(.upgradesOff))
        XCTAssertEqual(D.decide(playing: .hd720, playingHasLock: false, standby: .uhd4k, lock: .automatic, upgrades: true, fits: true, alreadyUpgraded: true),
                       .stay(.alreadyUpgraded))
    }

    // MARK: Moving

    func testResumePoint() {
        // A failure: the live reading after the reload is 0, the captured one counts.
        XCTAssertEqual(SmartResumePoint.choose(captured: 1846, live: 0, advancing: false), 1846)
        // Still playing on a slow source: the later reading is the truer one.
        XCTAssertEqual(SmartResumePoint.choose(captured: 100, live: 112, advancing: true), 112)
        // Stalled: the reading may have moved back with a restore.
        XCTAssertEqual(SmartResumePoint.choose(captured: 100, live: 90, advancing: false), 100)
        XCTAssertEqual(SmartResumePoint.choose(captured: nil, live: 42, advancing: false), 42)
        XCTAssertEqual(SmartResumePoint.choose(captured: nil, live: .nan, advancing: false), 0)
    }

    func testStandbyAge() {
        XCTAssertFalse(SmartStandbyAge.isStale(preparedAt: now, now: now.addingTimeInterval(599)))
        XCTAssertTrue(SmartStandbyAge.isStale(preparedAt: now, now: now.addingTimeInterval(601)))
    }

    func testDrives() {
        XCTAssertTrue(SmartDrive.isDrive(key: "builtin.files.quark"))
        XCTAssertTrue(SmartDrive.isDrive(key: "builtin.telegram.abc"))
        XCTAssertTrue(SmartDrive.isDrive(key: "csp_Wogg", name: "玩偶哥哥|夸克网盘"))
        XCTAssertTrue(SmartDrive.isDrive(key: "alist1", name: "我的AList"))
        XCTAssertTrue(SmartDrive.isDrive(key: "x", name: "影视", api: "", flag: "百度原画"))
        XCTAssertTrue(SmartDrive.isDrive(key: "emby_home", name: "Emby"))
        XCTAssertFalse(SmartDrive.isDrive(key: "nodejs_wanou", name: "神话影视", api: "https://example.com/api.php/provide/vod"))
    }

    func testFailureOwner() {
        typealias O = SmartFailureOwner
        XCTAssertEqual(O.decide(smartMoveInFlight: true, sameSourceLineAvailable: true, smartCanMove: true), .waitForSmartMove)
        XCTAssertEqual(O.decide(smartMoveInFlight: false, sameSourceLineAvailable: true, smartCanMove: true), .sameSourceLine)
        XCTAssertEqual(O.decide(smartMoveInFlight: false, sameSourceLineAvailable: false, smartCanMove: true), .smartSource)
        XCTAssertEqual(O.decide(smartMoveInFlight: false, sameSourceLineAvailable: false, smartCanMove: false), .nobody)
        XCTAssertFalse(O.smartMayMoveOnStall(lineSwitchInFlight: true, episodeResolving: false, sourceSwitchInFlight: false))
        XCTAssertFalse(O.smartMayMoveOnStall(lineSwitchInFlight: false, episodeResolving: true, sourceSwitchInFlight: false))
        XCTAssertTrue(O.smartMayMoveOnStall(lineSwitchInFlight: false, episodeResolving: false, sourceSwitchInFlight: false))
    }

    // MARK: Search cooldown

    func testSearchCooldown() {
        var r = SmartSourceRecord()
        SmartSearchCooldown.recordSearch(&r, failed: true, at: now)
        SmartSearchCooldown.recordSearch(&r, failed: true, at: now)
        XCTAssertFalse(SmartSearchCooldown.coolingDown(r, now: now))
        SmartSearchCooldown.recordSearch(&r, failed: true, at: now)
        XCTAssertTrue(SmartSearchCooldown.coolingDown(r, now: now.addingTimeInterval(60)))
        XCTAssertFalse(SmartSearchCooldown.coolingDown(r, now: now.addingTimeInterval(31 * 60)))
        // Each further failure doubles it, up to 6 hours.
        SmartSearchCooldown.recordSearch(&r, failed: true, at: now)
        XCTAssertTrue(SmartSearchCooldown.coolingDown(r, now: now.addingTimeInterval(59 * 60)))
        for _ in 0..<10 { SmartSearchCooldown.recordSearch(&r, failed: true, at: now) }
        XCTAssertEqual(SmartSearchCooldown.until(r, now: now), now.addingTimeInterval(6 * 3600))
        // A search that answers ends it; so does a checkup.
        var answered = r
        SmartSearchCooldown.recordSearch(&answered, failed: false, at: now)
        XCTAssertFalse(SmartSearchCooldown.coolingDown(answered, now: now))
        SmartSearchCooldown.clear(&r)
        XCTAssertFalse(SmartSearchCooldown.coolingDown(r, now: now))
    }

    func testOldRecordsStillDecode() throws {
        // A record saved before the search streak existed.
        var old = SmartSourceRecord()
        old.recent = [true, false]
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as! [String: Any]
        json["searchFailStreak"] = nil; json["lastSearchFailure"] = nil
        let data = try JSONSerialization.data(withJSONObject: json)
        let decoded = try JSONDecoder().decode(SmartSourceRecord.self, from: data)
        XCTAssertEqual(decoded.recent, [true, false])
        XCTAssertNil(decoded.searchFailStreak)
    }

    // MARK: Standby search

    func testCandidateSearchPlan() {
        let plan = SmartCandidateSearchPlan(limit: 3, concurrency: 2, enough: 2)
        let order = plan.order([
            .init(key: "slow", score: 40, position: 0),
            .init(key: "drive", score: 99, position: 1, isDrive: true),
            .init(key: "crash", score: 90, position: 2, coolingDown: true),
            .init(key: "good", score: 79, position: 5),
            .init(key: "alsoGood", score: 76, position: 3),
            .init(key: "mid", score: 60, position: 4),
        ])
        // 76 and 79 fall in one 5-point step: the viewer's order decides between them.
        XCTAssertEqual(order.keys, ["alsoGood", "good", "mid"])
        XCTAssertEqual(order.skippedDrives, 1)
        XCTAssertEqual(order.skippedCooling, 1)
        XCTAssertFalse(plan.shouldStop(decisive: 1))
        XCTAssertTrue(plan.shouldStop(decisive: 2))
    }

    func testLockScopeIsSharedAcrossSources() {
        XCTAssertEqual(SmartQualityLock.scope(forTitle: "怪奇物语第二季"), SmartQualityLock.scope(forTitle: "怪奇物语 第二季 4K"))
        XCTAssertNotEqual(SmartQualityLock.scope(forTitle: "怪奇物语第二季"), SmartQualityLock.scope(forTitle: "怪奇物语"))
        let defaults = UserDefaults(suiteName: "smart-lock-test")!
        defaults.removePersistentDomain(forName: "smart-lock-test")
        XCTAssertFalse(SmartSourceSettings.debug(defaults))
        defaults.set(true, forKey: SmartSourceSettings.debugKey)
        XCTAssertTrue(SmartSourceSettings.debug(defaults))
    }

    func testNextEpisodePreselect() {
        XCTAssertFalse(SmartNextEpisode.shouldPrepare(position: 100, duration: 2700))
        XCTAssertTrue(SmartNextEpisode.shouldPrepare(position: 2590, duration: 2700))
        XCTAssertTrue(SmartNextEpisode.shouldPrepare(position: 2440, duration: 2700))
        XCTAssertFalse(SmartNextEpisode.shouldPrepare(position: 170, duration: 180))
        XCTAssertFalse(SmartNextEpisode.shouldPrepare(position: 10, duration: .nan))
    }
}
