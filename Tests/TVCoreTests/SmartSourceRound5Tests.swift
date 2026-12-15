import XCTest
@testable import TVCore

/// Round 5: the quality floor, films told apart by year or length, the hot standby's search, pre-stall moves.
final class SmartSourceRound5Tests: XCTestCase {
    typealias E = SmartEligibility

    func testQualityFloorNeverGoesLowerOrUnknown() {
        XCTAssertEqual(SmartQualityFloor.floor(playing: .uhd4k, lock: nil), .uhd4k)
        XCTAssertEqual(SmartQualityFloor.floor(playing: .fhd1080, lock: .uhd4k), .fhd1080)
        XCTAssertEqual(SmartQualityFloor.floor(playing: .unknown, lock: .uhd4k), .uhd4k)
        XCTAssertNil(SmartQualityFloor.floor(playing: .unknown, lock: nil))
        XCTAssertTrue(SmartQualityFloor.allows(.uhd4k, floor: .uhd4k))
        XCTAssertFalse(SmartQualityFloor.allows(.fhd1080, floor: .uhd4k))
        XCTAssertFalse(SmartQualityFloor.allows(.unknown, floor: .uhd4k))
        XCTAssertTrue(SmartQualityFloor.allows(.unknown, floor: nil))
        let now = Date()
        for kind in [SmartMoveGuard.Kind.stall, .failure, .upgrade] {
            XCTAssertEqual(SmartMoveGuard.check(kind, playing: .uhd4k, candidate: .fhd1080, leftAt: nil, rejectedAt: nil, now: now), .lowerTier)
            XCTAssertEqual(SmartMoveGuard.check(kind, playing: .uhd4k, candidate: .unknown, leftAt: nil, rejectedAt: nil, now: now), .unknownTier)
        }
        XCTAssertEqual(SmartMoveGuard.failureOrder([.unknown, .fhd1080], playing: .uhd4k, lock: nil), [])
    }

    func testFilmWithNoYearMatchesByLength() {
        // diag5 欢迎来龙餐馆: a film, no year anywhere.
        XCTAssertEqual(E.classify(.init(year: .unknown, myEpisodeCount: 1, theirEpisodeCounts: [1])).bucket, .filmNoYear)
        let same = E.classify(.init(year: .unknown, myEpisodeCount: 1, theirEpisodeCounts: [1], durationsAgree: true))
        XCTAssertEqual(same.bucket, .nameDuration)
        XCTAssertTrue(same.level.automatic)
        // Details unread but the probe's length agrees: still the film.
        XCTAssertEqual(E.classify(.init(year: .unknown, myEpisodeCount: 1, theirEpisodeCounts: nil, durationsAgree: true)).bucket, .nameDuration)
        let far = E.classify(.init(year: .unknown, myEpisodeCount: 1, theirEpisodeCounts: [1], durationsAgree: false))
        XCTAssertEqual(far.bucket, .durationMismatch)
        XCTAssertFalse(far.level.automatic)
        // A year that differs still rules it out, whatever the length.
        XCTAssertEqual(E.classify(.init(year: .other, myEpisodeCount: 1, theirEpisodeCounts: [1], durationsAgree: true)).bucket, .yearMismatch)
        // A show isn't judged by length.
        XCTAssertEqual(E.classify(.init(year: .unknown, myEpisodeCount: 10, theirEpisodeCounts: [10], durationsAgree: false)).bucket, .nameEpisodes)
    }

    func testDurationsAgreeWithinThreeMinutes() {
        XCTAssertEqual(SmartDuration.agree(6000, 6170), true)
        XCTAssertEqual(SmartDuration.agree(6000, 6200), false)
        XCTAssertNil(SmartDuration.agree(6000, nil))
        XCTAssertNil(SmartDuration.agree(6000, 120), "a trailer-length answer says nothing")
    }

    func testOneDistinctYearAmongCopies() {
        XCTAssertEqual(SmartYearInference.single(["2023", nil, "2023-05-01", ""]), "2023")
        XCTAssertNil(SmartYearInference.single(["2023", "1999"]))
        XCTAssertNil(SmartYearInference.single([nil, "未知"]))
    }

    func testNoStandbyBacksOffUnlessCandidatesChange() {
        var backoff = SmartNoStandbyBackoff()
        let now = Date()
        XCTAssertTrue(backoff.mayRank(candidates: 10, now: now))
        backoff.failed(candidates: 10, at: now)
        XCTAssertFalse(backoff.mayRank(candidates: 10, now: now.addingTimeInterval(1)))
        XCTAssertFalse(backoff.mayRank(candidates: 10, now: now.addingTimeInterval(29)))
        XCTAssertTrue(backoff.mayRank(candidates: 11, now: now.addingTimeInterval(2)))
        XCTAssertTrue(backoff.mayRank(candidates: 10, now: now.addingTimeInterval(30)))
        backoff.clear()
        XCTAssertTrue(backoff.mayRank(candidates: 10, now: now))
    }

    func testPreStallFiresBeforeTheBufferRunsOut() {
        var watch = SmartPreStall()
        // Plenty buffered: a slow download doesn't matter yet.
        XCTAssertFalse(watch.tick(ahead: 30, received: 1, required: 2))
        // Low and slow: three seconds running.
        XCTAssertFalse(watch.tick(ahead: 9, received: 1, required: 2))
        XCTAssertFalse(watch.tick(ahead: 8, received: 1, required: 2))
        XCTAssertTrue(watch.tick(ahead: 7, received: 1, required: 2))
        watch.reset()
        // Fast enough: never.
        for _ in 0..<5 { XCTAssertFalse(watch.tick(ahead: 6, received: 3, required: 2)) }
        // Almost empty and slow: at once.
        XCTAssertTrue(watch.tick(ahead: 3, received: 1, required: 2))
        var fresh = SmartPreStall()
        XCTAssertFalse(fresh.tick(ahead: nil, received: 1, required: 2))
    }

    func testStandbySearchAsksDrivesAndTheWideSearchIsCapped() {
        let sources: [SmartCandidateSearchPlan.Source] = [.init(key: "drive", score: 90, position: 0, isDrive: true),
                                                          .init(key: "site", score: 50, position: 1)]
        XCTAssertEqual(SmartCandidateSearchPlan.background.order(sources).keys, ["drive", "site"])
        XCTAssertEqual(SmartCandidateSearchPlan.urgent.order(sources).skippedDrives, 0)
        XCTAssertLessThanOrEqual(SmartCandidateSearchPlan.requested.deadline, 12)
        XCTAssertLessThanOrEqual(SmartCandidateSearchPlan.requested.perSource, 5)
        XCTAssertEqual(SmartCandidateSearchPlan.requested.enough, 3)
    }

    func testSmartCallsAreMarkedAndKeepASlotForTheViewer() async throws {
        let gate = SmartPluginGate()
        XCTAssertFalse(SmartPluginGate.smartCall)
        let marked = try await gate.run(urgent: true) { SmartPluginGate.smartCall }
        XCTAssertTrue(marked)
        gate.userActed()
        XCTAssertTrue(gate.tryEnter(urgent: true))
        XCTAssertFalse(gate.tryEnter(urgent: true), "the viewer is busy: a move holds one slot only")
        gate.leave()
    }
}
