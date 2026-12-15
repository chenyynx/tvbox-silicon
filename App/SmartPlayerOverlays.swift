#if !os(tvOS)
import SwiftUI
import TVCore

/// Copies matched by name only, offered over the picture when smart source needed a copy and found no sure match
/// (Docs/smart-source.md: "没把握时弹候选"). Choosing one plays the episode from it, from here.
struct SmartChoicesView: View {
    let session: PlaybackSession
    private var center: SmartPlaybackCenter { .shared }

    var body: some View {
        // Nothing over the picture: a plain list in a sheet. Read here, so the view follows `choices`.
        let current = center.choices
        Color.clear.frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .sheet(isPresented: Binding(get: { current != nil }, set: { if !$0 { SmartPlaybackCenter.shared.choices = nil } })) {
                if let current { list(current) }
            }
    }

    private func list(_ choices: SmartPlaybackCenter.Choices) -> some View {
        NavigationStack {
            List {
                Section {
                    ForEach(choices.candidates) { candidate in
                        row(candidate, note: choices.notes[candidate.id])
                    }
                } footer: {
                    Text(choices.prompt)
                }
            }
            .navigationTitle(L10n.text("Smart Source"))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.text("Cancel")) { center.choices = nil }
                        .accessibilityIdentifier("player.smartChoices.cancel")
                }
            }
        }
        .presentationDetents([.medium, .large])
        .accessibilityIdentifier("player.smartChoices")
    }

    private func row(_ candidate: SourceTitleMatch.Candidate, note: String?) -> some View {
        let detail: String = note ?? [candidate.video.name, candidate.video.remarks].filter { !$0.isEmpty }.joined(separator: " · ")
        return Button {
            center.engine?.choose(candidate)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(SmartSourceLabel.split(candidate.site.name).name).foregroundStyle(.primary).lineLimit(1)
                if !detail.isEmpty { Text(detail).font(.subheadline).foregroundStyle(.secondary).lineLimit(1) }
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
#endif
