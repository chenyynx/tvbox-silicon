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
        let detail: String = [candidate.video.name, candidate.video.remarks].filter { !$0.isEmpty }.joined(separator: " · ")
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
/// came from, the standby and its tier, the lock) and buttons that act out a stall or a failure through the real move.
struct SmartDebugOverlay: View {
    let session: PlaybackSession
    @AppStorage(SmartSourceSettings.debugKey) private var debug = false
    @AppStorage(SmartSourceSettings.enabledKey) private var enabled = true

    var body: some View {
        if debug && enabled {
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
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.text("Smart Source Test Mode")).font(.caption.weight(.bold))
                Text(Self.playingLine(shot)).font(.caption2.monospaced())
                Text(Self.standbyLine(shot)).font(.caption2.monospaced())
                Text(Self.lockLine(shot)).font(.caption2.monospaced())
                HStack(spacing: 8) {
                    Button(L10n.text("Simulate Stall")) { engine.simulate(.stall) }
                        .accessibilityIdentifier("player.smartDebug.stall")
                    Button(L10n.text("Simulate Failure")) { engine.simulate(.failure) }
                        .accessibilityIdentifier("player.smartDebug.failure")
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.orange)
                .buttonStyle(.plain)
            }
            .padding(10)
            .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
            .foregroundStyle(.white)
        } else {
            Text(L10n.text("Smart source isn't active for this video."))
                .font(.caption2)
                .padding(8)
                .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                .foregroundStyle(.white)
        }
    }

    private static func label(_ tier: SmartQuality.Tier) -> String { tier == .unknown ? "?" : tier.label }

    private static func playingLine(_ shot: SmartPlayback.Snapshot) -> String {
        let tier = label(shot.tier)
        let basis = String(describing: shot.basis)
        return L10n.text("Playing: %@", "\(shot.source) · \(tier) (\(basis)) · \(shot.stableSeconds)s")
    }

    private static func standbyLine(_ shot: SmartPlayback.Snapshot) -> String {
        guard let name = shot.standby else {
            let text = shot.ranking ? L10n.text("Looking…") : L10n.text("No standby")
            return L10n.text("Standby: %@", text)
        }
        let age = shot.standbyAge.map { "\($0)s" } ?? "-"
        return L10n.text("Standby: %@", "\(name) · \(label(shot.standbyTier)) · \(age)")
    }

    private static func lockLine(_ shot: SmartPlayback.Snapshot) -> String {
        let lock = shot.lock.tier.map { $0.label } ?? L10n.text("Automatic")
        return L10n.text("Lock: %@", "\(lock) · \(shot.switches)/\(SmartSwitchPolicy.maxAutomatic)")
    }
}
#endif
