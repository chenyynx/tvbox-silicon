#if !os(tvOS)
import SwiftUI
import TVCore

/// Copies matched by name only, offered over the picture when smart source needed a copy and found no sure match
/// (Docs/smart-source.md: "没把握时弹候选"). Choosing one plays the episode from it, from here.
struct SmartChoicesView: View {
    let session: PlaybackSession
    private var center: SmartPlaybackCenter { .shared }

    var body: some View {
        if let choices = center.choices {
            VStack(alignment: .leading, spacing: 10) {
                Text(choices.prompt).font(.subheadline.weight(.semibold))
                ForEach(choices.candidates) { candidate in
                    row(candidate)
                }
                Button(L10n.text("Cancel")) { center.choices = nil }
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .accessibilityIdentifier("player.smartChoices.cancel")
            }
            .buttonStyle(.plain)
            .padding(14)
            .frame(maxWidth: 360, alignment: .leading)
            .playerSurface(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16), backed: true)
            .foregroundStyle(.white)
            .padding(.leading, 20).padding(.top, 110)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .transition(.opacity)
            .accessibilityIdentifier("player.smartChoices")
        }
    }

    private func row(_ candidate: SourceTitleMatch.Candidate) -> some View {
        let note: String? = center.choices?.notes[candidate.id]
        let detail: String = note ?? [candidate.video.name, candidate.video.remarks].filter { !$0.isEmpty }.joined(separator: " · ")
        return Button {
            center.engine?.choose(candidate)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(candidate.site.name).font(.subheadline).lineLimit(1)
                if !detail.isEmpty { Text(detail).font(.caption).opacity(0.75).lineLimit(1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("player.smartChoices.option")
    }
}

/// Settings › Smart Source › Test Mode: what smart source knows about this playback (the tier playing and where that
/// came from, the standby and its tier, the lock, how long the last search and probes took) and buttons that act out a
/// stall or a failure through the real move. Glass like the player's other chips, and folds to one small chip; it
/// steps aside while a move loads, so the waiting card is the only status then.
struct SmartDebugOverlay: View {
    let session: PlaybackSession
    @AppStorage(SmartSourceSettings.debugKey) private var debug = false
    @AppStorage(SmartSourceSettings.enabledKey) private var enabled = true
    @AppStorage("smartSource.debugCollapsed") private var collapsed = false

    var body: some View {
        if debug && enabled && SmartPlaybackCenter.shared.switching == nil {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                panel
            }
            .padding(.trailing, 16).padding(.top, 110)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .accessibilityIdentifier("player.smartDebug")
        }
    }

    @ViewBuilder private var panel: some View {
        if let engine = SmartPlaybackCenter.shared.engine {
            let shot = engine.snapshot
            if collapsed {
                Button { collapsed = false } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "wand.and.stars")
                        Text(Self.tierText(shot.tier))
                        Image(systemName: "chevron.down").font(.caption2.weight(.bold))
                    }
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .playerSurface(.regular.interactive(), in: Capsule(), backed: true)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .accessibilityIdentifier("player.smartDebug.expand")
            } else {
                expanded(shot, engine: engine)
            }
        } else {
            Text(L10n.text("Smart source isn't active for this video."))
                .font(.caption)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .playerSurface(.regular, in: Capsule(), backed: true)
                .foregroundStyle(.white)
        }
    }

    private func expanded(_ shot: SmartPlayback.Snapshot, engine: SmartPlayback) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(L10n.text("Smart Source Test Mode"), systemImage: "wand.and.stars")
                    .font(.caption.weight(.semibold))
                Spacer(minLength: 8)
                Button { collapsed = true } label: { Image(systemName: "chevron.up").font(.caption.weight(.bold)) }
                    .accessibilityIdentifier("player.smartDebug.collapse")
            }
            row(L10n.text("Now Playing"), Self.playingValue(shot))
            row(L10n.text("Quality From"), Self.basisLabel(shot.basis))
            row(L10n.text("Standby Source"), Self.standbyValue(shot))
            row(L10n.text("Quality Lock"), Self.lockValue(shot))
            if let timings = shot.timings { row(L10n.text("Timing"), timings) }
            HStack(spacing: 8) {
                Button(L10n.text("Simulate Stall")) { engine.simulate(.stall) }
                    .accessibilityIdentifier("player.smartDebug.stall")
                Button(L10n.text("Simulate Failure")) { engine.simulate(.failure) }
                    .accessibilityIdentifier("player.smartDebug.failure")
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.orange)
            .padding(.top, 2)
        }
        .buttonStyle(.plain)
        .padding(12)
        .frame(width: 250, alignment: .leading)
        .playerSurface(.regular.interactive(), in: RoundedRectangle(cornerRadius: 16, style: .continuous), backed: true)
        .foregroundStyle(.white)
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).font(.caption).opacity(0.65).frame(width: 64, alignment: .leading)
            Text(value).font(.caption.monospacedDigit()).lineLimit(2)
        }
    }

    private static func tierText(_ tier: SmartQuality.Tier) -> String {
        tier == .unknown ? L10n.text("Checking quality…") : tier.label
    }

    static func basisLabel(_ basis: SmartTierGuess.Basis) -> String {
        switch basis {
        case .measured: L10n.text("Measured")
        case .probed: L10n.text("Stream probe")
        case .playlist: L10n.text("Playlist")
        case .fileName: L10n.text("File name")
        case .name: L10n.text("Line name")
        case .lineHistory: L10n.text("Line history")
        case .sourceRecord: L10n.text("Guess")
        case .none: L10n.text("Unknown")
        }
    }

    private static func playingValue(_ shot: SmartPlayback.Snapshot) -> String {
        let name = SmartSourceLabel.split(shot.source).name
        return "\(name) · \(tierText(shot.tier))"
    }

    private static func standbyValue(_ shot: SmartPlayback.Snapshot) -> String {
        guard let name = shot.standby else { return shot.ranking ? L10n.text("Looking…") : L10n.text("No standby") }
        let tier = shot.standbyTier == .unknown ? "?" : shot.standbyTier.label
        return "\(SmartSourceLabel.split(name).name) · \(tier)"
    }

    private static func lockValue(_ shot: SmartPlayback.Snapshot) -> String {
        let lock = shot.lock.tier.map { $0.label } ?? L10n.text("Automatic")
        let switches = L10n.text("Auto switches %@/%@", String(shot.switches), String(SmartSwitchPolicy.maxAutomatic))
        return "\(lock) · \(switches)"
    }
}
/// Settings › Smart Source › Test Mode on the iPhone watch page: a thin bar under the player, above the title, so it
/// covers none of the picture or its controls. Folded it is one line ("虎斑 · 4K · 备用：XX · 4K"); a tap opens the
/// details and the buttons that act out a stall or a failure. Not shown in Full Screen (the page hides it).
struct SmartDebugStrip: View {
    @AppStorage(SmartSourceSettings.debugKey) private var debug = false
    @AppStorage(SmartSourceSettings.enabledKey) private var enabled = true
    @State private var open = false

    var body: some View {
        if debug && enabled {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                content
            }
            .accessibilityIdentifier("player.smartDebugStrip")
        }
    }

    @ViewBuilder private var content: some View {
        if let engine = SmartPlaybackCenter.shared.engine {
            let shot = engine.snapshot
            VStack(alignment: .leading, spacing: 6) {
                Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "wand.and.stars").font(.caption2)
                        Text(Self.line(shot)).font(.caption.monospacedDigit()).lineLimit(1)
                        Spacer(minLength: 4)
                        Image(systemName: open ? "chevron.up" : "chevron.down").font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("player.smartDebugStrip.toggle")
                if open {
                    detail(SmartDebugOverlay.basisLabel(shot.basis), L10n.text("Quality From"))
                    if let timings = shot.timings { detail(timings, L10n.text("Timing")) }
                    detail(Self.lock(shot), L10n.text("Quality Lock"))
                    HStack(spacing: 16) {
                        Button(L10n.text("Simulate Stall")) { engine.simulate(.stall) }
                            .accessibilityIdentifier("player.smartDebug.stall")
                        Button(L10n.text("Simulate Failure")) { engine.simulate(.failure) }
                            .accessibilityIdentifier("player.smartDebug.failure")
                    }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.borderless)
                    .tint(.orange)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
        }
    }

    private func detail(_ value: String, _ label: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).font(.caption2).foregroundStyle(.secondary).frame(width: 60, alignment: .leading)
            Text(value).font(.caption2.monospacedDigit()).lineLimit(2)
        }
    }

    /// "虎斑 · 4K · 备用：XX · 4K"
    static func line(_ shot: SmartPlayback.Snapshot) -> String {
        let name = SmartSourceLabel.split(shot.source).name
        let tier = shot.tier == .unknown ? L10n.text("Checking quality…") : shot.tier.label
        let standby: String
        if let other = shot.standby {
            let otherTier = shot.standbyTier == .unknown ? "?" : shot.standbyTier.label
            standby = L10n.text("Standby: %@", "\(SmartSourceLabel.split(other).name) · \(otherTier)")
        } else {
            standby = shot.ranking ? L10n.text("Looking…") : L10n.text("No standby")
        }
        return "\(name) · \(tier) · \(standby)"
    }

    private static func lock(_ shot: SmartPlayback.Snapshot) -> String {
        let lock = shot.lock.tier.map { $0.label } ?? L10n.text("Automatic")
        return "\(lock) · " + L10n.text("Auto switches %@/%@", String(shot.switches), String(SmartSwitchPolicy.maxAutomatic))
    }
}
#endif
