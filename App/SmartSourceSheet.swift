#if os(iOS)
import SwiftUI
import TVCore

/// An outlined badge like the detail page's media badges (4K, HDR, DD+), with a coloured dot in front: "● 热备 夸克".
struct SmartOutlineChip: View {
    let text: String
    var dot: Color? = nil
    var size: CGFloat = MediaBadgeMetrics.header

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.32, style: .continuous)
        HStack(spacing: size * 0.35) {
            if let dot { Circle().fill(dot).frame(width: size * 0.55, height: size * 0.55) }
            Text(verbatim: text).font(.system(size: size, weight: .bold)).lineLimit(1).fixedSize()
        }
        .padding(.horizontal, size * 0.4).padding(.vertical, size * 0.12)
        .overlay { shape.strokeBorder(.foreground.opacity(0.6), lineWidth: size > 14 ? 1.5 : 1) }
    }
}

/// How the hot standby stands, as a dot colour and a few words.
enum SmartStandbyState {
    case ready(String), looking, none, switching

    @MainActor static func current() -> SmartStandbyState? {
        let center = SmartPlaybackCenter.shared
        guard let engine = center.engine else { return nil }
        if center.switching != nil || center.handoff != nil && engine.moveInFlight { return .switching }
        let shot = engine.snapshot
        if let name = shot.standby, shot.standbyReady { return .ready(SmartSourceLabel.split(name).name) }
        if shot.ranking || shot.standby != nil { return .looking }
        return .none
    }

    var color: Color {
        switch self {
        case .ready: .green
        case .looking, .switching: .orange
        case .none: .gray
        }
    }

    var text: String {
        switch self {
        case .ready(let name): L10n.text("Hot standby %@", name)
        case .looking: L10n.text("Finding a standby…")
        case .none: L10n.text("No hot standby")
        case .switching: L10n.text("Switching…")
        }
    }
}

/// Smart Source › Test Mode on the watch page: one more outlined badge at the end of the media badge row
/// ("● 热备 夸克"). A tap opens the sheet with what smart source did for this title.
struct SmartStatusBadge: View {
    var size: CGFloat = MediaBadgeMetrics.header
    @AppStorage(SmartSourceSettings.debugKey) private var debug = false
    @AppStorage(SmartSourceSettings.enabledKey) private var enabled = true
    @State private var showsSheet = false

    var body: some View {
        if debug && enabled, SmartPlaybackCenter.shared.engine != nil {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                if let state = SmartStandbyState.current() {
                    Button { showsSheet = true } label: { SmartOutlineChip(text: state.text, dot: state.color, size: size) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("watch.smartStatus")
                }
            }
            .sheet(isPresented: $showsSheet) { SmartSourceSheet() }
        }
    }
}

/// 智能选源: the title's story as a timeline (started, the standby, each move), the candidates' count, and the test
/// buttons in the "…" menu.
struct SmartSourceSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        let events = SmartPlaybackCenter.shared.timeline
                        ForEach(events) { event in
                            node(color: .green, title: event.title, detail: event.detail, last: false)
                        }
                        standbyNode
                        if let counts = SmartPlaybackCenter.shared.lastCounts {
                            Text(L10n.text("%@ copies of this title, %@ sure enough to switch to by themselves", String(counts.candidates), String(counts.automatic)))
                                .font(.footnote).foregroundStyle(.secondary)
                                .padding(.top, 16)
                        }
                    }
                    .padding(.horizontal, 20).padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .navigationTitle(L10n.text("Smart Source"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L10n.text("Done")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button(L10n.text("Simulate Stall"), menuIcon: "pause.circle") { simulate(.stall) }
                            .accessibilityIdentifier("smartSheet.stall")
                        Button(L10n.text("Simulate Failure"), menuIcon: "exclamationmark.triangle") { simulate(.failure) }
                            .accessibilityIdentifier("smartSheet.failure")
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityIdentifier("smartSheet.more")
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func simulate(_ kind: SmartPlayback.Simulation) {
        SmartPlaybackCenter.shared.engine?.simulate(kind)
        dismiss()
    }

    @ViewBuilder private var standbyNode: some View {
        if let state = SmartStandbyState.current(), let engine = SmartPlaybackCenter.shared.engine {
            let shot = engine.snapshot
            let detail: String = {
                switch state {
                case .ready:
                    let tier = shot.standbyTier == .unknown ? "" : shot.standbyTier.label + " · "
                    return tier + L10n.text("Connected, ready")
                case .looking: return L10n.text("Looking…")
                case .switching: return L10n.text("Switching…")
                case .none: return SmartPlaybackCenter.shared.standbyNote ?? L10n.text("No standby as sharp")
                }
            }()
            let title: String = shot.standby.map { L10n.text("Hot standby %@", SmartSourceLabel.split($0).name) } ?? L10n.text("Hot Standby")
            node(color: state.color, title: title, detail: detail, last: true)
        }
    }

    /// One step: a dot on a thin line, its title, and what it says.
    private func node(color: Color, title: String, detail: String, last: Bool) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 0) {
                Circle().fill(color).frame(width: 10, height: 10).padding(.top, 5)
                if !last { Rectangle().fill(Color.secondary.opacity(0.3)).frame(width: 1.5).frame(maxHeight: .infinity) }
            }
            .frame(width: 10)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.body.weight(.semibold))
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
            .padding(.bottom, last ? 0 : 18)
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}
#endif
