import Foundation
import Observation
#if canImport(Network)
import Network
#endif

/// What each source has done over the last 90 days, for smart source picking (Docs/smart-source.md): searches,
/// details, starts, stalls, measured speed and the pictures it really played, per connection and time of day. Kept on
/// this device only, as rows of `LookupDatabase` (`source_stats`), one per source, keyed like `SourceHealth`
/// (subscription and original key). Nothing here names what was watched.
@MainActor @Observable public final class SmartSourceStore {
    public static let shared = SmartSourceStore(database: LookupDatabase.shared)

    public enum Request: Sendable {
        case search, detail
        /// Check Sources' home-page request: an answer shows the source is alive; a failure says nothing about its
        /// search, so it isn't counted.
        case checkup
    }

    /// Changes as records are saved (every few seconds at most): views that show scores observe this, not every update.
    public private(set) var revision = 0
    @ObservationIgnored private(set) var records: [String: SmartSourceRecord] = [:]
    private let database: Database?
    @ObservationIgnored private var changed = Set<String>()
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// The connection and time of day measurements are filed under; the app keeps `network` current.
    public var network: SmartNetwork = .unknown

    public convenience init(file: URL?) { self.init(database: file.flatMap { LookupDatabase.open(url: $0) }) }

    init(database: Database?, now: Date = Date()) {
        self.database = database
        guard let database else { return }
        let cutoff = now.addingTimeInterval(-Double(SmartSourceRecord.keptDays) * 86400).timeIntervalSinceReferenceDate
        let decoder = JSONDecoder()
        let rows = try? database.read { db in
            try db.query("SELECT key, record FROM source_stats WHERE saved > ?", [.real(cutoff)]) { row in
                (row.string(0) ?? "", row.data(1).flatMap { try? decoder.decode(SmartSourceRecord.self, from: $0) })
            }
        }
        for (key, record) in rows ?? [] { if let record { records[key] = record } }
    }

    public nonisolated static func key(_ site: Site, origin: URL) -> String { SourceHealth.key(site, origin: origin) }

    public func context(now: Date = Date()) -> SmartContext { SmartContext(network: network, dayPart: SmartDayPart(date: now)) }

    public func record(_ key: String) -> SmartSourceRecord { records[key] ?? SmartSourceRecord() }

    // MARK: Feeding

    /// A source's answer to a search or a detail page (`Catalog.request`). Cancellations and this device's own
    /// failures (offline, the plugin queue) are not the source's and change nothing.
    public func request(_ kind: Request, key: String, error: Error?, now: Date = Date()) {
        if let error, !SourceHealth.counts(error) { return }
        let failed = error != nil
        if kind == .checkup {
            guard !failed else { return }
            update(key, now: now) { record, _ in record.outcome(true, at: now); record.lastProbe = now }
            return
        }
        update(key, now: now) { record, context in
            record.update(on: now, context: context) { day in
                switch kind {
                case .search: day.searches += 1; if failed { day.searchFailures += 1 }
                case .detail: day.details += 1; if failed { day.detailFailures += 1 }
                case .checkup: break
                }
            }
            record.outcome(!failed, at: now)
            if kind == .search { SmartSearchCooldown.recordSearch(&record, failed: failed, at: now) }
            if let error {
                let text = error.localizedDescription + " " + String(describing: error)
                record.noteFailure(kind == .search ? .search : .detail, reason: SmartFailureReason.classify(text), at: now)
            }
        }
    }

    /// Whether search leaves this source out for now: its searches failed `SmartSearchCooldown.threshold` times in a
    /// row lately. It stays in the source lists and opens as usual; a retry of the paused sources still asks it.
    public func searchCoolingDown(_ key: String, now: Date = Date()) -> Bool {
        records[key].map { SmartSearchCooldown.coolingDown($0, now: now) } ?? false
    }

    /// Check Sources started by the viewer: every source held back for failed searches is asked again.
    public func clearSearchCooldowns() {
        for (key, record) in records where record.searchFailStreak != nil {
            var cleared = record
            SmartSearchCooldown.clear(&cleared)
            records[key] = cleared
            changed.insert(key)
        }
        scheduleSave()
    }

    /// A line asked to play: `seconds` from asking to the first picture, or a failure.
    public func started(key: String, seconds: Double?, failed: Bool, now: Date = Date()) {
        update(key, now: now) { record, context in
            record.update(on: now, context: context) { day in
                day.starts += 1
                if failed { day.startFailures += 1 } else { day.startSeconds += min(max(0, seconds ?? 0), 60) }
            }
            record.outcome(!failed, at: now)
            if failed { record.noteFailure(.start, reason: SmartFailureReason(category: .noPicture), at: now) } else { record.lastPlayed = now }
        }
    }

    /// Playback waited for data, or was left for another source for a stall or slow download.
    public func stalled(key: String, now: Date = Date()) {
        update(key, now: now) { record, context in record.update(on: now, context: context) { $0.stalls += 1 } }
    }

    /// Seconds played since the last report, with the download speed over the stream's bitrate when both are known.
    public func played(key: String, seconds: Double, speedRatio: Double? = nil, now: Date = Date()) {
        guard seconds > 0 || speedRatio != nil else { return }
        update(key, now: now) { record, context in
            record.update(on: now, context: context) { day in
                day.playSeconds += max(0, seconds)
                if let speedRatio, speedRatio.isFinite, speedRatio >= 0 { day.speedRatioSum += min(speedRatio, 10); day.speedSamples += 1 }
            }
        }
    }

    /// A probe or the player measured the picture a source serves.
    public func measured(key: String, quality: SmartQuality, now: Date = Date()) {
        guard quality.tier != .unknown else { return }
        update(key, now: now) { record, _ in record.measured(quality, at: now) }
    }

    /// A playlist was read: how many ad breaks it carried (`SmartHLS.adRuns`).
    public func playlist(key: String, adBreaks: Int, now: Date = Date()) {
        update(key, now: now) { record, context in
            record.update(on: now, context: context) { $0.playlistsRead += 1; $0.adBreaks += adBreaks }
        }
    }

    /// A drive source's account state: signed out, or served transcoded copies.
    public func drive(key: String, needsLogin: Bool? = nil, transcoded: Bool? = nil, now: Date = Date()) {
        update(key, now: now) { record, _ in
            if let needsLogin { record.needsLogin = needsLogin }
            if let transcoded { record.transcoded = transcoded }
        }
    }

    public func probed(key: String, now: Date = Date()) { update(key, now: now) { record, _ in record.lastProbe = now } }

    // MARK: Reading

    public func score(_ key: String, hint: SmartQuality? = nil, now: Date = Date()) -> SmartScore {
        _ = revision
        return SmartScore.compute(record: record(key), hint: hint, context: context(now: now), now: now)
    }

    /// Scores read off a copy of the records, for sorting off the main actor or inside a sort.
    public func scorer(origin: URL, now: Date = Date()) -> @Sendable (Site) -> Double {
        let records = self.records, context = context(now: now)
        return { site in
            let record = records[SmartSourceStore.key(site, origin: origin)] ?? SmartSourceRecord()
            return SmartScore.compute(record: record, context: context, now: now).total
        }
    }

    public func sourceClass(_ key: String, now: Date = Date()) -> SmartSourceClass {
        _ = revision
        return SmartSourceClass.classify(record: record(key), now: now)
    }

    public func isDead(_ key: String, now: Date = Date()) -> Bool { SmartSourceClass.isDead(record(key), now: now) }

    /// The records of a subscription's sources, moved to its new address. A newer record there stays.
    public func moveOrigin(from old: URL, to new: URL) {
        let prefix = old.absoluteString + "|"
        for (key, record) in records where key.hasPrefix(prefix) {
            records[key] = nil; changed.insert(key)
            let target = new.absoluteString + "|" + String(key.dropFirst(prefix.count))
            if records[target] == nil { records[target] = record; changed.insert(target) }
        }
        scheduleSave()
    }

    /// Every source with a record (Source Scores).
    public var keys: [String] { _ = revision; return Array(records.keys) }

    /// Forgets one source's record (Source Scores › Reset).
    public func remove(_ key: String) {
        guard records[key] != nil else { return }
        records[key] = nil; changed.insert(key); revision &+= 1; scheduleSave()
    }

    /// Forgets every record (Settings › Smart source › Reset).
    public func removeAll() {
        changed.formUnion(records.keys); records = [:]; revision &+= 1; scheduleSave()
    }

    // MARK: Saving

    private func update(_ key: String, now: Date, _ change: (inout SmartSourceRecord, SmartContext) -> Void) {
        var record = records[key] ?? SmartSourceRecord()
        change(&record, context(now: now))
        records[key] = record
        changed.insert(key)
        scheduleSave()
    }

    private func scheduleSave() {
        guard database != nil, saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self else { return }
            self.saveTask = nil
            self.save()
        }
    }

    func save(now: Date = Date()) {
        guard let database, !changed.isEmpty else { return }
        let encoder = JSONEncoder()
        let rows: [(String, Data?)] = changed.map { key in (key, records[key].flatMap { try? encoder.encode($0) }) }
        changed = []
        revision &+= 1
        let saved = now.timeIntervalSinceReferenceDate
        let cutoff = now.addingTimeInterval(-Double(SmartSourceRecord.keptDays) * 86400).timeIntervalSinceReferenceDate
        database.writeLater({ db in
            for (key, data) in rows {
                guard let data else { try db.execute("DELETE FROM source_stats WHERE key = ?", [.text(key)]); continue }
                try db.execute("INSERT OR REPLACE INTO source_stats(key, saved, record) VALUES (?, ?, ?)", [.text(key), .real(saved), .blob(data)])
            }
            try db.execute("DELETE FROM source_stats WHERE saved <= ?", [.real(cutoff)])
        }, failed: { [weak self] _ in
            let keys = rows.map(\.0)
            Task { @MainActor in self?.changed.formUnion(keys); self?.scheduleSave() }
        })
    }

    /// Waits for the queued writes (tests).
    func flush() { _ = try? database?.read { _ in } }
}

#if canImport(Network)
/// Keeps `SmartSourceStore.network` on the connection in use, so measurements are filed by it.
@MainActor public final class SmartNetworkWatch {
    public static let shared = SmartNetworkWatch()
    private let monitor = NWPathMonitor()
    private var started = false

    public func start(store: SmartSourceStore = .shared) {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { @Sendable path in
            let kind: SmartNetwork = path.status != .satisfied ? .unknown
                : path.usesInterfaceType(.wifi) ? .wifi
                : path.usesInterfaceType(.cellular) ? .cellular
                : path.usesInterfaceType(.wiredEthernet) ? .wired : .unknown
            Task { @MainActor in store.network = kind }
        }
        monitor.start(queue: DispatchQueue(label: "SmartNetworkWatch"))
    }
}
#endif
