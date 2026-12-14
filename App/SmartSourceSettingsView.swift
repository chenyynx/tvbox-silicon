import SwiftUI
import TVCore

/// Settings › Playback › Smart Source (Docs/smart-source.md): picking the best copy of a title across sources, moving
/// to another when one fails, the quality picked by default, and leaving dead sources out of search.
struct SmartSourceSettingsView: View {
    @Environment(Store.self) private var store
    @AppStorage(SmartSourceSettings.enabledKey) private var enabled = true
    @AppStorage(SmartSourceSettings.modeKey) private var mode = SmartPickMode.adaptive.rawValue
    @AppStorage(SmartSourceSettings.autoSwitchKey) private var autoSwitch = true
    @AppStorage(SmartSourceSettings.upgradeKey) private var upgrades = true
    @AppStorage(SmartSourceSettings.hideDeadKey) private var hidesDead = true
    @AppStorage(SmartSourceSettings.checkupKey) private var checkupDays = 7
    @AppStorage(SmartSourceSettings.debugKey) private var debug = false
    @State private var confirmsReset = false

    var body: some View {
        SettingsPage(title: L10n.text("Smart Source"), symbol: "sparkles", glassCards: true) {
            SettingsGroup(footer: L10n.text("Learns how each source plays on this device (speed, stalls, real picture quality) and plays every title from its best copy. Nothing leaves this device.")) {
                Toggle(isOn: $enabled) {
                    FormLabel(symbol: "sparkles", tint: .purple, title: L10n.text("Smart Source"))
                }
                .settingsSwitch()
                .accessibilityIdentifier("settings.smartSource")
            }
            if enabled {
                SettingsGroup(footer: L10n.text("Adaptive plays the sharpest copy your connection carries. Best Quality always plays the sharpest. Smoothest plays the copy that starts fastest and stalls least.")) {
                    Picker(selection: $mode) {
                        Text(L10n.text("Adaptive")).tag(SmartPickMode.adaptive.rawValue)
                        Text(L10n.text("Best Quality")).tag(SmartPickMode.quality.rawValue)
                        Text(L10n.text("Smoothest")).tag(SmartPickMode.smooth.rawValue)
                    } label: {
                        FormLabel(symbol: "dial.medium", tint: .blue, title: L10n.text("Picking"))
                    }
                    .accessibilityIdentifier("settings.smartSource.mode")
                }
                SettingsGroup(footer: L10n.text("When a source fails, stalls twice in a minute, or downloads slower than it plays, the same episode goes on from another source at the same moment. Each move can be undone for 8 seconds, at most 3 per episode.")) {
                    Toggle(isOn: $autoSwitch) {
                        FormLabel(symbol: "arrow.triangle.swap", tint: .orange, title: L10n.text("Switch Sources Automatically"))
                    }
                    .settingsSwitch()
                    .accessibilityIdentifier("settings.smartSource.autoSwitch")
                    Toggle(isOn: $upgrades) {
                        FormLabel(symbol: "arrow.up.forward.circle", tint: .green, title: L10n.text("Play First, Then Upgrade"))
                    }
                    .settingsSwitch()
                    .accessibilityIdentifier("settings.smartSource.upgrade")
                }
                SettingsGroup(footer: L10n.text("A source that failed its last three answers and answered nothing for a week is left out of search until a checkup finds it working again.")) {
                    Toggle(isOn: $hidesDead) {
                        FormLabel(symbol: "eye.slash", tint: .gray, title: L10n.text("Leave Dead Sources Out of Search"))
                    }
                    .settingsSwitch()
                    .accessibilityIdentifier("settings.smartSource.hideDead")
                    Picker(selection: $checkupDays) {
                        ForEach(SmartSourceSettings.checkupChoices, id: \.self) { days in
                            Text(days == 0 ? L10n.text("Never") : L10n.text("Every %lld days", days)).tag(days)
                        }
                    } label: {
                        FormLabel(symbol: "stethoscope", tint: .teal, title: L10n.text("Automatic Checkup"))
                    }
                    .accessibilityIdentifier("settings.smartSource.checkup")
                    Button {
                        store.checkSourcesByHand()
                    } label: {
                        FormLabel(symbol: "waveform.path.ecg", tint: .pink, title: L10n.text("Check Every Source Now")).foregroundStyle(.primary)
                    }
                    .accessibilityIdentifier("settings.smartSource.checkNow")
                    RouteLink { SmartSourceScoresView() } label: {
                        FormLabel(symbol: "gauge.with.dots.needle.67percent", tint: .blue, title: L10n.text("Source Scores"),
                                  subtitle: SourceScoresRowValue.summary(store: store))
                            .foregroundStyle(.primary)
                    }
                    .accessibilityIdentifier("settings.smartSource.scores")
                }
                SettingsGroup(footer: L10n.text("Shows the tier playing, the standby source and the quality lock over the player, with buttons that act out a stall or a failure.")) {
                    Toggle(isOn: $debug) {
                        FormLabel(symbol: "ladybug", tint: .indigo, title: L10n.text("Test Mode"))
                    }
                    .settingsSwitch()
                    .accessibilityIdentifier("settings.smartSource.debug")
                }
                SettingsGroup {
                    Button(role: .destructive) { confirmsReset = true } label: {
                        Text(L10n.text("Forget What Smart Source Learned"))
                    }
                    .accessibilityIdentifier("settings.smartSource.reset")
                }
            }
        }
        .confirmationDialog(L10n.text("Forget What Smart Source Learned"), isPresented: $confirmsReset) {
            Button(L10n.text("Forget"), role: .destructive) {
                SmartSourceStore.shared.removeAll()
                SmartMeasuredTiers.shared.removeAll()
            }
        }
    }
}

extension Store {
    /// Check Sources started by the viewer: sources held back from search for failing searches are asked again too
    /// (`SmartSearchCooldown`); the automatic checkup leaves them be.
    func checkSourcesByHand(_ only: [Site]? = nil) {
        SmartSourceStore.shared.clearSearchCooldowns()
        checkSources(only)
    }
}

/// Smart source's order for a title's copies on Discover's title page and Change Source: by their sources' scores.
@MainActor enum SmartRanking {
    static func score(origin: URL) -> @Sendable (SourceTitleMatch.Candidate) -> Double {
        let scorer = SmartSourceStore.shared.scorer(origin: origin)
        return { @Sendable candidate in scorer(candidate.site) }
    }
}

/// A source's smart source class (失效, 需登录, 4K, 1080P, 稳定) and score beside its name on the Sources page.
struct SmartClassTag: View {
    let site: Site
    @Environment(Store.self) private var store

    var body: some View {
        if SmartSourceSettings.enabled(), let origin = store.subscription?.origin {
            let key = SmartSourceStore.key(site, origin: origin)
            let kind = SmartSourceStore.shared.sourceClass(key)
            let score = SmartSourceStore.shared.score(key)
            HStack(spacing: 4) {
                if let label = kind.label {
                    Text(label).font(.caption2.weight(.semibold))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(kind.tint.opacity(0.18), in: Capsule())
                        .foregroundStyle(kind.tint)
                }
                if !score.littleData {
                    Text(String(Int(score.total.rounded()))).font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            .accessibilityIdentifier("sources.smartClass")
        }
    }
}

extension SmartSourceClass {
    var label: String? {
        switch self {
        case .dead: L10n.text("Dead")
        case .needsLogin: L10n.text("Sign In")
        case .uhd4k: "4K"
        case .fhd1080: "1080P"
        case .stable: L10n.text("Stable")
        case .normal: nil
        }
    }

    var tint: Color {
        switch self {
        case .dead: .red
        case .needsLogin: .orange
        case .uhd4k: .purple
        case .fhd1080: .blue
        case .stable: .green
        case .normal: .secondary
        }
    }
}
