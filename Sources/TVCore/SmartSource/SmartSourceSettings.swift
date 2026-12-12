import Foundation

/// Settings › Playback › Smart Source. Kept in the app's defaults on this device.
public enum SmartSourceSettings {
    public static let enabledKey = "smartSource.enabled"
    public static let modeKey = "smartSource.mode"
    public static let autoSwitchKey = "smartSource.autoSwitch"
    public static let hideDeadKey = "smartSource.hideDead"
    /// 先播后升: start on the first source that plays, then move to a sharper copy once one is found.
    public static let upgradeKey = "smartSource.upgradeAfterStart"
    public static let checkupKey = "smartSource.checkupDays"
    /// Test mode: an overlay in the player with the tier playing, the standby and the lock, and buttons that act out a
    /// stall or a failure through the same move as a real one. Off by default.
    public static let debugKey = "smartSource.debug"

    public static func enabled(_ defaults: UserDefaults = .standard) -> Bool { defaults.object(forKey: enabledKey) as? Bool ?? true }
    public static func mode(_ defaults: UserDefaults = .standard) -> SmartPickMode {
        defaults.string(forKey: modeKey).flatMap(SmartPickMode.init(rawValue:)) ?? .adaptive
    }
    public static func autoSwitch(_ defaults: UserDefaults = .standard) -> Bool {
        enabled(defaults) && (defaults.object(forKey: autoSwitchKey) as? Bool ?? true)
    }
    public static func hidesDead(_ defaults: UserDefaults = .standard) -> Bool {
        enabled(defaults) && (defaults.object(forKey: hideDeadKey) as? Bool ?? true)
    }
    public static func upgrades(_ defaults: UserDefaults = .standard) -> Bool {
        enabled(defaults) && (defaults.object(forKey: upgradeKey) as? Bool ?? true)
    }
    public static func debug(_ defaults: UserDefaults = .standard) -> Bool {
        enabled(defaults) && defaults.bool(forKey: debugKey)
    }
    /// Days between automatic checkups of every source; 0 for never (the checkup button still works).
    public static func checkupDays(_ defaults: UserDefaults = .standard) -> Int { defaults.object(forKey: checkupKey) as? Int ?? 7 }
    public static let checkupChoices = [0, 1, 3, 7, 14]
}

/// The tier the viewer locked for a title in the player's quality menu: kept per title (its normalized name and season,
/// whichever source plays it), so every episode and source of it plays in that tier. Automatic removes it.
public enum SmartQualityLock {
    static let key = "smartSource.qualityLocks"

    /// The scope a title's lock is kept under, from any source's name for it: normalized name and season, so
    /// "怪奇物语第二季" on one source and "怪奇物语 第二季 4K" on another share it.
    public static func scope(forTitle name: String) -> String {
        let key = SmartTitleMatch.normalize(name)
        return "title:" + (key.isEmpty ? name : key) + "#" + String(SmartTitleMatch.season(in: name) ?? 1)
    }

    public static func choice(for scope: String, defaults: UserDefaults = .standard) -> QualityChoice {
        (defaults.dictionary(forKey: key)?[scope] as? String).flatMap(QualityChoice.init(rawValue:)) ?? .automatic
    }

    public static func set(_ choice: QualityChoice, for scope: String, defaults: UserDefaults = .standard) {
        var all = defaults.dictionary(forKey: key) ?? [:]
        all[scope] = choice == .automatic ? nil : choice.rawValue
        // At most 500 titles: the oldest locks go first (dictionaries keep no order, so drop any).
        while all.count > 500, let first = all.keys.first { all[first] = nil }
        defaults.set(all, forKey: key)
    }
}
