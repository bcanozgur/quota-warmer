import Foundation

/// Pure rules for Keep Awake's lid-closed mode, which runs
/// `pmset -a disablesleep 1` (root, one admin prompt) so a closed lid doesn't
/// sleep the Mac even on battery. Unlike an IOKit assertion, that setting
/// outlives the app, so QuotaWarmer records that it set it
/// (`AppSettings.lidSleepDisabledByApp`) and undoes it on turn-off, on quit and,
/// after a crash, on the next launch.
enum LidSleep {
    static let disableCommand = "/usr/bin/pmset -a disablesleep 1"
    static let restoreCommand = "/usr/bin/pmset -a disablesleep 0"

    /// The first admin prompt also installs this sudoers drop-in, so every later
    /// toggle runs `sudo -n` without a password. It allows exactly the two
    /// commands above, for the current user only — nothing else.
    static let sudoersPath = "/private/etc/sudoers.d/quotawarmer-lidsleep"

    /// The drop-in for `user`, or nil when the name isn't a plain account name
    /// (it goes into a root-owned file, so nothing unusual is accepted).
    static func sudoersRule(user: String) -> String? {
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        guard !user.isEmpty, user.count <= 64, user.first != "-", user.allSatisfy(allowed.contains) else {
            return nil
        }
        return "\(user) ALL=(root) NOPASSWD: \(disableCommand), \(restoreCommand)\n"
    }

    /// Reads `SleepDisabled` from `pmset -g`. macOS prints the line only while
    /// it is set, so a readable output without it means sleep is allowed.
    /// Returns nil for an empty/unreadable output.
    static func isSleepDisabled(pmsetOutput: String) -> Bool? {
        guard pmsetOutput.contains("System-wide power settings") || pmsetOutput.contains("Currently in use") else {
            return nil
        }
        for line in pmsetOutput.split(separator: "\n") {
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count >= 2, parts[0] == "SleepDisabled" else { continue }
            return parts[1] == "1"
        }
        return false
    }

    enum LaunchAction: Equatable {
        /// Nothing of ours to undo.
        case none
        /// Our marker is set and sleep is (or may be) still disabled: restore it.
        case restore
        /// Our marker is set but sleep is already allowed: just drop the marker.
        case forgetMarker
    }

    /// What to do at launch. Only a setting QuotaWarmer made is ever undone —
    /// a user who ran `pmset disablesleep 1` themselves is left alone.
    static func launchAction(markerSet: Bool, sleepDisabled: Bool?) -> LaunchAction {
        guard markerSet else { return .none }
        return sleepDisabled == false ? .forgetMarker : .restore
    }
}
