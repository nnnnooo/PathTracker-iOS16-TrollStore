import Foundation

/// How long somewhere has to be stayed at before it counts as a visit.
/// Supports independent per-mode thresholds (省电 / 均衡 / 精细 / 持续) plus imported GPX/CSV tracks.
/// Value `0` means "自动" (use each mode's built-in default).
enum VisitRule {
    /// Legacy shared key (kept for backward compatibility when per-mode keys are unset).
    static let key = "wt16.visit.minimumMinutes"
    static let importedKey = "wt16.visit.minimumMinutes.imported"

    /// 0 means "自动" (default).
    static let choices = [0, 2, 3, 5, 10, 15, 20, 30]

    static func modeKey(for modeRaw: String) -> String {
        "wt16.visit.minimumMinutes.\(modeRaw)"
    }

    static func defaultMinutes(for modeRaw: String) -> Int {
        switch modeRaw {
        case "stayOnly": return 3
        case "battery": return 3
        case "balanced": return 4
        case "precise": return 4
        case "continuous": return 4
        case "imported": return 10
        default: return 4
        }
    }

    static var legacyMinutes: Int {
        let chosen = UserDefaults.standard.integer(forKey: key)
        return choices.contains(chosen) ? chosen : 0
    }

    static func minutes(forModeRaw modeRaw: String) -> Int {
        let storageKey = (modeRaw == "imported") ? importedKey : modeKey(for: modeRaw)
        if UserDefaults.standard.object(forKey: storageKey) != nil {
            let val = UserDefaults.standard.integer(forKey: storageKey)
            return choices.contains(val) ? val : 0
        }
        return legacyMinutes
    }

    static func setMinutes(_ minutes: Int, forModeRaw modeRaw: String) {
        let sanitized = choices.contains(minutes) ? minutes : 0
        let storageKey = (modeRaw == "imported") ? importedKey : modeKey(for: modeRaw)
        UserDefaults.standard.set(sanitized, forKey: storageKey)
    }

    static func dwellDuration(forModeRaw modeRaw: String) -> TimeInterval {
        let chosen = minutes(forModeRaw: modeRaw)
        let effective = chosen > 0 ? chosen : defaultMinutes(for: modeRaw)
        return TimeInterval(effective * 60)
    }

    static func resetAllToAuto() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: importedKey)
        for raw in ["stayOnly", "battery", "balanced", "precise", "continuous"] {
            defaults.removeObject(forKey: modeKey(for: raw))
        }
    }

    /// Minimum dwell duration for stays extracted from imported GPX / CSV tracks.
    static var imported: TimeInterval {
        dwellDuration(forModeRaw: "imported")
    }

    /// Convenience label for Settings summary row.
    static func summaryLabel(forModeRaw modeRaw: String) -> String {
        let chosen = minutes(forModeRaw: modeRaw)
        if chosen == 0 {
            return "自动（\(defaultMinutes(for: modeRaw)) 分钟）"
        }
        return "\(chosen) 分钟"
    }
}
