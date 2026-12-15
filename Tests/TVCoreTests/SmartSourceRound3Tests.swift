import XCTest
@testable import TVCore

/// After the second on-device test: measured tiers over names, who is eligible to move to, episode mapping for drive
/// files and films, no downgrade or ping-pong on a stall, one move decision at a time.
final class SmartSourceRound3Tests: XCTestCase {
    func testExplicit4KInALineNameBeatsGenericHD() {
        XCTAssertEqual(SmartTierGuess.tier(inName: "VIP4K"), .uhd4k)
        XCTAssertEqual(SmartTierGuess.tier(inNames: ["英语高清正片", "VIP4K", "星际穿越"]), .uhd4k)
        XCTAssertEqual(SmartTierGuess.tier(inName: "4KHQHDR60FPS"), .uhd4k)
        XCTAssertEqual(SmartTierGuess.tier(inName: "HD1080P"), .fhd1080)
        XCTAssertEqual(SmartTierGuess.tier(inName: "Stranger.Things.2017.S02E01.V2.1080p.NF.WEB-DL.H265"), .fhd1080)
        XCTAssertEqual(SmartTierGuess.tier(inName: "Movie.2160p.UHD.BluRay.x265"), .uhd4k)
        XCTAssertEqual(SmartTierGuess.tier(inName: "14K"), .unknown)
        XCTAssertEqual(SmartTierGuess.tier(inName: "HDR"), .unknown)
        XCTAssertEqual(SmartTierGuess.tier(inName: "第1080集"), .unknown)
        XCTAssertEqual(SmartTierGuess.tier(inName: "x264"), .unknown)
    }

    func testCinemascope4KIsMeasuredAs4K() {
        XCTAssertEqual(SmartQuality.Tier(width: 3840, height: 1620), .uhd4k)
        XCTAssertEqual(SmartQuality.Tier(width: 1280, height: 720), .hd720)
        XCTAssertEqual(SmartQuality.Tier(width: 1920, height: 800), .fhd1080)
    }

    func testMeasuredTierIsRememberedAndBeatsTheName() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "smart.round3.\(UUID().uuidString)"))
        let tiers = SmartMeasuredTiers(defaults: defaults)
        let title = SmartQualityLock.scope(forTitle: "怪奇物语第二季")
        XCTAssertNil(tiers.tier(source: "x|nodejs_xiaopingguo", title: title, line: "超级无敌4k"))
        tiers.record(source: "x|nodejs_xiaopingguo", title: title, line: "超级无敌4k", width: 1280, height: 720)
        XCTAssertEqual(tiers.tier(source: "x|nodejs_xiaopingguo", title: title, line: "超级无敌4k"), .hd720)
        XCTAssertEqual(tiers.tier(source: "x|nodejs_xiaopingguo", title: title), .hd720, "the title at that source, any line")
        XCTAssertEqual(tiers.tier(source: "x|nodejs_xiaopingguo", title: title, line: "其他线路"), .hd720, "another line falls back to the title's")
        XCTAssertNil(tiers.tier(source: "x|nodejs_mino", title: title))
        XCTAssertNil(tiers.tier(source: "x|nodejs_xiaopingguo", title: title, line: "其他线路", exactLine: true))
        // Persisted: a new instance on the same defaults reads it.
        let again = SmartMeasuredTiers(defaults: defaults)
        XCTAssertEqual(again.tier(source: "x|nodejs_xiaopingguo", title: title, line: "超级无敌4k"), .hd720)
        let guess = SmartTierGuess.resolve(measured: again.tier(source: "x|nodejs_xiaopingguo", title: title), names: ["超级无敌4k"])
        XCTAssertEqual(guess, SmartTierGuess.Guess(tier: .hd720, basis: .measured))
        // Expired.
        XCTAssertNil(again.tier(source: "x|nodejs_xiaopingguo", title: title, now: Date().addingTimeInterval(SmartMeasuredTiers.lifetime + 60)))
        // A cinemascope 4K line.
        tiers.record(source: "x|nodejs_juzhi", title: SmartQualityLock.scope(forTitle: "星际穿越"), line: "VIP4K", width: 3840, height: 1620)
        XCTAssertEqual(tiers.tier(source: "x|nodejs_juzhi", title: SmartQualityLock.scope(forTitle: "星际穿越"), line: "VIP4K"), .uhd4k)
    }

    func testEligibilityBuckets() {
        typealias E = SmartEligibility
        // Same name and year.
        XCTAssertEqual(E.classify(.init(mySeason: 2, theirSeason: 2, year: .same, myEpisodeCount: 9)).bucket, .nameYear)
        // Search results carry no episodes: their details decide.
        let unread = E.classify(.init(mySeason: 2, theirSeason: 2, year: .unknown, myEpisodeCount: 9))
        XCTAssertEqual(unread.level, .nameOnly); XCTAssertEqual(unread.bucket, .needsEpisodes)
        let agree = E.classify(.init(mySeason: 2, theirSeason: 2, year: .unknown, myEpisodeCount: 9, theirEpisodeCounts: [9, 9]))
        XCTAssertTrue(agree.level.automatic); XCTAssertEqual(agree.bucket, .nameEpisodes)
        // A drive's line holds every season's files: holding the playing episode's number is enough.
        let drive = E.classify(.init(mySeason: 2, theirSeason: 2, year: .unknown, myEpisodeCount: 34, theirEpisodeCounts: [9], hasCurrentEpisode: true))
        XCTAssertTrue(drive.level.automatic)
        // Their copy lacks the episode.
        XCTAssertEqual(E.classify(.init(year: .same, myEpisodeCount: 9, theirEpisodeCounts: [5], hasCurrentEpisode: false)).bucket, .episodeMismatch)
        // Other seasons and works.
        XCTAssertEqual(E.classify(.init(mySeason: 2, theirSeason: nil, year: .same, myEpisodeCount: 9)).bucket, .seasonMismatch)
        XCTAssertEqual(E.classify(.init(mySeason: 2, laterSeason: 3, year: .same, myEpisodeCount: 9)).bucket, .seasonMismatch)
        XCTAssertEqual(E.classify(.init(myDouban: "1", theirDouban: "2", year: .same)).bucket, .doubanMismatch)
        XCTAssertEqual(E.classify(.init(myDouban: "1", theirDouban: "1", year: .other)).bucket, .identity)
        XCTAssertEqual(E.classify(.init(year: .other, myEpisodeCount: 1)).bucket, .yearMismatch)
        // A later season listed under the show's first year somewhere: its episodes decide.
        XCTAssertTrue(E.classify(.init(mySeason: 4, theirSeason: 4, year: .other, myEpisodeCount: 9, theirEpisodeCounts: [9])).level.automatic)
        // A film with no year: a remake shares its name.
        XCTAssertEqual(E.classify(.init(year: .unknown, myEpisodeCount: 1, theirEpisodeCounts: [1])).bucket, .filmNoYear)
        XCTAssertEqual(E.summary([.nameYear: 3, .seasonMismatch: 20, .needsEpisodes: 0]), "nameYear:3,seasonMismatch:20")
    }

    func testDriveFileEpisodesMapBySxxEyy() {
        XCTAssertEqual(SmartEpisode.episode("Stranger.Things.2017.S02E01.V2.1080p.NF.WEB-DL.H265.DDP5.1 [2.08GB]"), 1)
        XCTAssertEqual(SmartEpisode.episode("Stranger.Things.S02E06.2160p.mkv"), 6)
        typealias I = SmartEpisodeMap.Item
        let drive = (1...9).map { I(name: "Stranger.Things.2017.S02E0\($0).1080p.mkv", flag: "夸克") }
        let theirs = (1...9).map { I(name: String(format: "第%02d集", $0), flag: "蓝光") }
        XCTAssertEqual(SmartEpisodeMap.counterpart(current: drive[5], playing: drive, theirs: theirs), 5)
        XCTAssertEqual(SmartEpisodeMap.holds(drive[5].name, in: theirs.map(\.name)), true)
        XCTAssertEqual(SmartEpisodeMap.holds(drive[5].name, in: ["第01集", "第02集"]), false)
        // A show's episode is its number or nothing: never the first episode of a copy that lacks it.
        XCTAssertNil(SmartEpisodeMap.counterpart(current: theirs[5], playing: theirs, theirs: [I(name: "正片", flag: "a")]))
    }

    func testFilmVersionsMapToTheOtherCopysFeature() {
        typealias I = SmartEpisodeMap.Item
        let mine = [I(name: "国语高清正片", flag: "VIP4K"), I(name: "英语高清正片", flag: "VIP4K")]
        let theirs = [I(name: "HD", flag: "线路1"), I(name: "HD", flag: "线路2")]
        XCTAssertEqual(SmartEpisodeMap.counterpart(current: mine[1], playing: mine, theirs: theirs), 0)
        XCTAssertEqual(SmartEpisodeMap.counterpart(current: I(name: "正片", flag: "a"), playing: [I(name: "正片", flag: "a")],
                                                   theirs: [I(name: "预告", flag: "b"), I(name: "正片", flag: "b")]), 1)
    }

    func testNoDowngradeOrPingPongOnAStall() {
        let now = Date()
        // mino 1080P stalls: hanxiaoquan 720P is not moved to.
        XCTAssertEqual(SmartMoveGuard.check(.stall, playing: .fhd1080, candidate: .hd720, leftAt: nil, rejectedAt: nil, now: now), .lowerTier)
        // A failure ignores ping-pong, but (round 5, 画质铁律) never goes lower.
        XCTAssertEqual(SmartMoveGuard.check(.failure, playing: .fhd1080, candidate: .hd720, leftAt: now, rejectedAt: now, now: now), .lowerTier)
        XCTAssertNil(SmartMoveGuard.check(.failure, playing: .fhd1080, candidate: .fhd1080, leftAt: now, rejectedAt: now, now: now))
        XCTAssertNil(SmartMoveGuard.check(.stall, playing: .fhd1080, candidate: .fhd1080, leftAt: nil, rejectedAt: nil, now: now))
        // Round 4: a stall no longer gambles on a copy of unknown tier when what plays is known.
        XCTAssertEqual(SmartMoveGuard.check(.stall, playing: .fhd1080, candidate: .unknown, leftAt: nil, rejectedAt: nil, now: now), .unknownTier)
        XCTAssertEqual(SmartMoveGuard.check(.stall, playing: .hd720, candidate: .fhd1080, leftAt: now.addingTimeInterval(-60), rejectedAt: nil, now: now), .recentlyLeft)
        XCTAssertNil(SmartMoveGuard.check(.stall, playing: .hd720, candidate: .fhd1080, leftAt: now.addingTimeInterval(-SmartMoveGuard.recentlyLeft - 1), rejectedAt: nil, now: now))
        XCTAssertEqual(SmartMoveGuard.check(.upgrade, playing: .hd720, candidate: .uhd4k, leftAt: nil, rejectedAt: now.addingTimeInterval(-60), now: now), .userRejected)
    }

    func testGoingBackByHandTurnsTheMoveDown() {
        var moves = SmartRecentMoves()
        let now = Date()
        moves.moved(title: "t", from: "mino", to: "hanxiaoquan", at: now)
        XCTAssertNotNil(moves.leftAt(title: "t", source: "mino"))
        moves.playedByHand(title: "t", source: "mino", at: now.addingTimeInterval(60))
        XCTAssertNotNil(moves.rejectedAt(title: "t", source: "hanxiaoquan"))
        XCTAssertNil(moves.leftAt(title: "t", source: "mino"), "chosen by hand: not 'just left' any more")
        // Long after a move, a hand pick says nothing about it.
        var later = SmartRecentMoves()
        later.moved(title: "t", from: "a", to: "b", at: now)
        later.playedByHand(title: "t", source: "a", at: now.addingTimeInterval(SmartRecentMoves.manualWindow + 1))
        XCTAssertNil(later.rejectedAt(title: "t", source: "b"))
    }

    func testOneMoveDecisionAtATime() {
        var gate = SmartMoveGate()
        let now = Date()
        XCTAssertTrue(gate.begin(at: now))
        XCTAssertFalse(gate.begin(at: now.addingTimeInterval(0.2)), "one in flight")
        gate.end()
        XCTAssertFalse(gate.begin(at: now.addingTimeInterval(1)), "too soon after the last")
        XCTAssertTrue(gate.begin(at: now.addingTimeInterval(1), failure: true), "a failure isn't held back by the spacing")
        gate.end()
        XCTAssertTrue(gate.begin(at: now.addingTimeInterval(5)))
    }
}

final class SmartSourceDecodedPictureTests: XCTestCase {
    func testTheRemuxReportsTheFilesOwnPicture() {
        let start = Date()
        SmartDecodedPicture.report(width: 3840, height: 2160, at: start.addingTimeInterval(1))
        XCTAssertEqual(SmartDecodedPicture.latest(since: start)?.tier, .uhd4k)
        XCTAssertNil(SmartDecodedPicture.latest(since: start.addingTimeInterval(2)), "a report from before this copy started isn't its")
    }
}
