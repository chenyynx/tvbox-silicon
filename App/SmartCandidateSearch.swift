#if !os(tvOS)
import Foundation
import TVCore

/// Smart source's own search for a title's other copies (Docs/smart-source.md, phase 3): only for a standby, after
/// 30 s of stable playback or when the viewer locks a quality. Unlike Change Source's search of every source, it asks
/// the best-scored sources first, a few at a time, leaves out drives and sources whose searches keep failing, and stops
/// once enough copies match decisively (`SmartCandidateSearchPlan`).
@MainActor enum SmartCandidateSearch {
    struct Outcome {
        var matches: [SourceTitleMatch.Candidate]
        var asked: Int
        var answered: Int
        var skippedDrives: Int
        var skippedCooling: Int
        var stoppedEarly: Bool
    }

    private struct Answer: Sendable {
        let key: String
        let found: [SourceTitleMatch.Candidate]
        let failed: Bool
    }

    /// One source's search, matched to the title; a failure is an empty answer (its record already counts it).
    nonisolated private static func ask(_ site: Site, origin: URL, jarURL: URL?, keyword: String,
                                        wanted: SourceTitleMatch.Wanted, seconds: TimeInterval, urgent: Bool) async -> Answer {
        // Background: the viewer's own search goes first.
        if !urgent { await SmartPluginGate.shared.waitForUser() }
        let client = CatalogClient(site: site, origin: origin, jarURL: jarURL)
        // A slow source is left behind (its answer would come too late to matter).
        // Marked as smart source's own call: it doesn't read as the viewer acting (`SmartPluginGate.smartCall`).
        let page: CatalogPage? = await SmartPluginGate.$smartCall.withValue(true) {
            await SmartPlayback.withDeadline(seconds) {
                try await client.list(category: nil, query: keyword, page: 1)
            }
        }
        guard let page else { return Answer(key: site.key, found: [], failed: true) }
        let more = SourceTitleMatch.candidates(page.videos, site: site, wanted: wanted)
        return Answer(key: site.key, found: more, failed: false)
    }

    static func run(_ store: Store, name: String, year: String?, playing: String,
                    plan: SmartCandidateSearchPlan) async -> Outcome {
        let empty = Outcome(matches: [], asked: 0, answered: 0, skippedDrives: 0, skippedCooling: 0, stoppedEarly: false)
        guard let config = store.subscription else { return empty }
        let origin = config.origin
        let jarURL = config.spiderURL
        let wanted = SourceTitleMatch.Wanted(names: [name], year: year.flatMap { Int($0.prefix(4)) })
        let keyword = SearchModel.sourceKeyword(name)
        guard !keyword.isEmpty else { return empty }

        // The viewer's order breaks near-ties; built in a loop (a Dictionary(...) one-liner defeats the type checker).
        var positions: [String: Int] = [:]
        for (index, site) in store.recommendationSites(config).enumerated() where positions[site.key] == nil {
            positions[site.key] = index
        }
        var byKey: [String: Site] = [:]
        var planned: [SmartCandidateSearchPlan.Source] = []
        let now = Date()
        // Why sources sit out: their answers failed twice running (`SourceHealth`), or their searches three times.
        var healthPaused = 0
        var searchCooling = 0
        for site in config.sites {
            guard byKey[site.key] == nil, site.key != playing, site.searchable, site.canBrowse(jarURL: jarURL) else { continue }
            guard !store.leftOutOfSearch(site, origin: origin), !AudioSources.isCandidate(site, origin: origin) else { continue }
            byKey[site.key] = site
            let key = SmartSourceStore.key(site, origin: origin)
            let score: Double = SmartSourceStore.shared.score(key, now: now).total
            let paused: Bool = SourceHealth.shared.paused(site, origin: origin, now: now)
            let searchCool: Bool = SmartSourceStore.shared.searchCoolingDown(key, now: now)
            let cooling: Bool = paused || searchCool
            let drive: Bool = SmartDrive.isDrive(key: site.key, name: site.name, api: site.api)
            if !drive, paused { healthPaused += 1 } else if !drive, searchCool { searchCooling += 1 }
            let position: Int = positions[site.key] ?? Int.max
            planned.append(SmartCandidateSearchPlan.Source(key: site.key, score: score, position: position,
                                                           isDrive: drive, coolingDown: cooling))
        }
        let order = plan.order(planned)
        let sites: [Site] = order.keys.compactMap { byKey[$0] }
        Diagnostics.shared.record(.info, "smart", "search begin asked=\(sites.count) of=\(planned.count) skippedDrives=\(order.skippedDrives) skippedCooling=\(order.skippedCooling) (health=\(healthPaused) search=\(searchCooling)) width=\(plan.concurrency) enough=\(plan.enough)")

        var found: [SourceTitleMatch.Candidate] = []
        var answered = 0
        var decisive = 0
        var stoppedEarly = false
        // Answers come through a stream from tasks this search doesn't wait for: a plugin that ignores cancellation
        // can't hold the standby back past the deadline (a task group waits for every child before it returns).
        let (stream, continuation) = AsyncStream.makeStream(of: Answer?.self)
        var running: [Task<Void, Never>] = []
        var next = 0
        let perSource = plan.perSource
        let urgent = plan.urgent
        func launch() {
            guard next < sites.count else { return }
            let site = sites[next]
            next += 1
            let task = Task.detached(priority: .utility) { () async -> Void in
                let answer = await SmartCandidateSearch.ask(site, origin: origin, jarURL: jarURL, keyword: keyword, wanted: wanted,
                                                            seconds: perSource, urgent: urgent)
                continuation.yield(answer)
            }
            running.append(task)
        }
        let seconds = plan.deadline
        let began = Date()
        let timer = Task.detached { () async -> Void in
            try? await Task.sleep(for: .seconds(seconds))
            continuation.yield(nil)
        }
        for _ in 0..<max(1, plan.concurrency) { launch() }
        if sites.isEmpty { continuation.yield(nil) }
        for await result in stream {
            guard !Task.isCancelled, let answer = result else { break }
            answered += 1
            found += answer.found
            decisive += answer.found.filter { $0.decisive }.count
            if plan.shouldStop(decisive: decisive, matches: found.count) { stoppedEarly = true; break }
            if answered >= sites.count { break }
            launch()
        }
        timer.cancel()
        for task in running { task.cancel() }
        continuation.finish()
        let score = SmartRanking.score(origin: origin)
        let ranked = SourceTitleMatch.ranked(found, sourceOrder: positions, score: score)
        Diagnostics.shared.record(.info, "smart", "search end answered=\(answered) matches=\(ranked.count) decisive=\(decisive) early=\(stoppedEarly) cancelled=\(Task.isCancelled) urgent=\(urgent) ms=\(Int(Date().timeIntervalSince(began) * 1000))")
        return Outcome(matches: ranked, asked: sites.count, answered: answered, skippedDrives: order.skippedDrives,
                       skippedCooling: order.skippedCooling, stoppedEarly: stoppedEarly)
    }
}
#endif
