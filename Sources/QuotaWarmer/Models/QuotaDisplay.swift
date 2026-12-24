import Foundation

/// Whether quota is presented as what's left (bar drains from 100% toward 0%)
/// or what's been spent (bar fills from 0% toward 100%). Display-only: warm-up
/// gating, dedup keys and pace math always work on the remaining fraction.
enum QuotaDisplayMode: String, CaseIterable {
    case remaining
    case used

    var toggled: QuotaDisplayMode { self == .remaining ? .used : .remaining }

    static func stored(for tool: ToolID, defaults: UserDefaults = .standard) -> QuotaDisplayMode {
        stored(storageKey: tool.rawValue, defaults: defaults)
    }

    /// `storageKey` is a tool or account key (`claude`, `claude.work`).
    static func stored(storageKey: String, defaults: UserDefaults = .standard) -> QuotaDisplayMode {
        defaults.string(forKey: defaultsKey(storageKey: storageKey)).flatMap(QuotaDisplayMode.init(rawValue:)) ?? .remaining
    }

    static func defaultsKey(for tool: ToolID) -> String { defaultsKey(storageKey: tool.rawValue) }
    static func defaultsKey(storageKey: String) -> String { AppSettings.Key.quotaDisplayMode(storageKey) }
}

/// Claude-style severity of a quota window, driven by how much has been used.
/// Independent of the display mode, so flipping the mode never recolors a bar.
enum QuotaUsageLevel: Equatable {
    case normal     // blue
    case warning    // orange
    case critical   // red

    /// Whole used-percent thresholds (Int, so 0.7 * 100 float error can't
    /// push exactly 50% into the wrong band).
    static let warningUsedPercent = 50
    static let criticalUsedPercent = 80

    init(remainingFraction: Double) {
        // Compare on whole percents so the color always agrees with the number
        // shown next to the bar (50% used is orange, 49% is still blue).
        let usedPercent = QuotaDisplay.usedPercent(remainingFraction: remainingFraction)
        if usedPercent >= Self.criticalUsedPercent {
            self = .critical
        } else if usedPercent >= Self.warningUsedPercent {
            self = .warning
        } else {
            self = .normal
        }
    }
}

/// Pure presentation math for quota bars and the menu-bar label, kept free of
/// SwiftUI/AppKit so the regression script can exercise it directly.
enum QuotaDisplay {
    /// Settings → "Colorful Quota Bars". On (default): bars are blue / orange /
    /// red by usage. Off: the original single-color (ink) bars.
    static let colorfulBarsKey = AppSettings.Key.colorfulQuotaBars

    /// Severity to color a row with, or nil for the plain single-color style.
    /// A row with no data, or one still settling after a rollover, stays in the
    /// calm `.normal` band rather than flashing a warning color.
    static func colorLevel(remainingFraction: Double, hasMetric: Bool, settling: Bool, colorful: Bool) -> QuotaUsageLevel? {
        guard colorful else { return nil }
        guard hasMetric, !settling else { return .normal }
        return QuotaUsageLevel(remainingFraction: remainingFraction)
    }

    /// Whole percent left. Truncates (0.999 → 99%) so a window is never shown
    /// as fully available until it really is. The tiny epsilon absorbs binary
    /// float error: 1 - 0.29 is 0.71000…, but 0.29 * 100 is 28.999…, and plain
    /// truncation would show a provider's exact 29% as 28%.
    static func remainingPercent(remainingFraction: Double) -> Int {
        let clamped = min(max(remainingFraction, 0), 1)
        return min(100, Int((clamped * 100 + 1e-9).rounded(.down)))
    }

    /// Whole percent used, defined as the complement of `remainingPercent` so the
    /// two modes always add up to exactly 100.
    static func usedPercent(remainingFraction: Double) -> Int {
        100 - remainingPercent(remainingFraction: remainingFraction)
    }

    static func percent(remainingFraction: Double, mode: QuotaDisplayMode) -> Int {
        mode == .remaining
            ? remainingPercent(remainingFraction: remainingFraction)
            : usedPercent(remainingFraction: remainingFraction)
    }

    /// Bar fill in 0...1 for the chosen mode. With no metric the bar is empty in
    /// both modes — "used" must not paint a full bar just because nothing is known.
    static func barFraction(remainingFraction: Double, hasMetric: Bool, mode: QuotaDisplayMode) -> Double {
        guard hasMetric else { return 0 }
        let remaining = min(max(remainingFraction, 0), 1)
        return mode == .remaining ? remaining : 1 - remaining
    }

    /// Pace knob position. It marks time *left* when the bar shows quota left,
    /// and time *elapsed* when the bar shows quota used, so in both modes "the
    /// bar is on the wrong side of the knob" means behind pace.
    static func thumbFraction(timeLeftFraction: Double?, mode: QuotaDisplayMode) -> Double? {
        guard let timeLeftFraction else { return nil }
        let clamped = min(max(timeLeftFraction, 0), 1)
        return mode == .remaining ? clamped : 1 - clamped
    }

    /// Row label: `83% left` / `17% used`, or the `last known` variant. Each
    /// phrase is one localized string because Turkish puts the number first
    /// with its `%` (`%83 kaldı`).
    static func quotaText(remainingFraction: Double?, isLive: Bool, mode: QuotaDisplayMode) -> String {
        guard let remainingFraction else {
            return mode == .remaining
                ? String(localized: "-- left") : String(localized: "-- used")
        }
        let value = percent(remainingFraction: remainingFraction, mode: mode)
        if !isLive { return String(localized: "\(value)% last known") }
        return mode == .remaining
            ? String(localized: "\(value)% left") : String(localized: "\(value)% used")
    }

    /// Collapsed model-group line: `5h 64% · 7d 90%` in the chosen mode
    /// (Turkish: `5sa %64 · 7g %90`). A missing window shows `--`.
    static func groupSummary(fiveHour: Double?, weekly: Double?, mode: QuotaDisplayMode) -> String {
        let session = fiveHour.map { String(localized: "5h \(percent(remainingFraction: $0, mode: mode))%") }
            ?? String(localized: "5h --")
        let week = weekly.map { String(localized: "7d \(percent(remainingFraction: $0, mode: mode))%") }
            ?? String(localized: "7d --")
        return "\(session) · \(week)"
    }

    /// Menu-bar countdown: `3h05m`, `42m`, `2d4h` (Turkish: `3sa05dk`, `42dk`, `2g4sa`).
    static func compactTime(_ secs: TimeInterval) -> String {
        let total = max(0, Int(secs))
        let d = total / 86_400
        let h = (total % 86_400) / 3600
        let m = (total % 3600) / 60
        if d > 0 { return String(localized: "\(d)d\(h)h") }
        return h > 0
            ? String(localized: "\(h)h\(String(format: "%02d", m))m")
            : String(localized: "\(m)m")
    }

    /// Inputs of the menu-bar text for one tool (the 5-hour window only).
    struct MenuBarInput {
        var isWarming = false
        var sessionSettling = false
        var timeUntilReset: TimeInterval?
        var isIdleFiveHourWindow = false
        var primaryWindowRolledOver = false
        /// nil when there is no 5h metric at all.
        var remainingFraction: Double?
    }

    static func menuBarText(_ input: MenuBarInput, mode: QuotaDisplayMode) -> String {
        if input.isWarming { return String(localized: "warming") }
        if input.sessionSettling, let reset = input.timeUntilReset {
            // Window just opened; the percentage is a not-yet-settled rollover
            // artifact, so show only the countdown (no misleading "0%").
            return compactTime(reset)
        }
        if input.isIdleFiveHourWindow {
            // No active window yet: quota is full, and the only "reset" is a
            // sliding projection, so no countdown.
            return "\(percent(remainingFraction: input.remainingFraction ?? 1, mode: mode))%"
        }
        if let reset = input.timeUntilReset {
            let value = percent(remainingFraction: input.remainingFraction ?? 0, mode: mode)
            return String(localized: "\(compactTime(reset)) - \(value)%")
        }
        if input.primaryWindowRolledOver {
            // The known reset passed while polling was blocked: the window rolled
            // over and quota is (approximately) restored.
            return "~\(percent(remainingFraction: 1, mode: mode))%"
        }
        if let remaining = input.remainingFraction {
            return "\(percent(remainingFraction: remaining, mode: mode))%"
        }
        // Auth/setup problems are conveyed by the status dot and the popover.
        return ""
    }
}

/// Compact human duration: `46m`, `3h 30m`, `2d 8h`.
func quotaDurationText(_ seconds: Int) -> String {
    if seconds < 60 { return String(localized: "\(seconds)s") }
    if seconds < 3600 { return String(localized: "\(seconds / 60)m") }
    if seconds < 86_400 {
        return String(localized: "\(seconds / 3600)h \((seconds % 3600) / 60)m")
    }
    return String(localized: "\(seconds / 86_400)d \((seconds % 86_400) / 3600)h")
}

/// Pace model behind the usage bars: compares quota left against time left in the
/// window. When more time than quota remains, the quota will empty before the
/// window resets — we surface how far "behind" it is and a projected run-out time.
enum QuotaPace {
    struct Result {
        var timeLeftFraction: Double?   // thumb position; nil when no reset is known
        var resetText: String           // "Resets in 3h 30m" (or a fallback)
        var shortPercent: Int?          // deficit vs pace, only when behind
        var runsOutText: String?        // "Runs out in 46m", only when behind
        var runsOutIn: TimeInterval? = nil  // seconds behind `runsOutText`
        var isBehind: Bool { shortPercent != nil }
    }

    static let resetLeadTolerance: TimeInterval = 10 * 60
    /// Share of the window that must have passed before a run-out is projected.
    /// Earlier than this (15 min of 5h, ~8h of a week) providers' whole-percent
    /// steps swing the projection by hours.
    static let minElapsedFraction = 0.05

    /// `measuredAt` is when `quotaLeft` was read (nil = now). The burn rate is
    /// taken at that moment and the projection counts down from it; using `now`
    /// would treat the time since the last poll as idle and make it count *up*.
    static func compute(
        quotaLeft: Double,
        resetAt: Date?,
        windowDuration: TimeInterval,
        now: Date,
        measuredAt: Date? = nil,
        fallbackResetText: String
    ) -> Result {
        // No reset, or one that has already passed (an expired window whose
        // snapshot hasn't refreshed to the new window yet). Showing "Resets in 0s"
        // for a window that already ended is misleading, so fall back to the
        // neutral freshness text just like the no-reset case.
        // A reset further out than the window is long (plus clock slack) cannot
        // belong to this window — it is some other bucket's boundary, and "Resets
        // in 6h" on a 5h window is wrong either way — so treat it as unknown.
        guard let resetAt, resetAt > now,
              resetAt.timeIntervalSince(now) <= windowDuration + resetLeadTolerance else {
            return Result(timeLeftFraction: nil, resetText: fallbackResetText,
                          shortPercent: nil, runsOutText: nil)
        }
        let timeRemaining = resetAt.timeIntervalSince(now)
        let timeLeftFraction = min(max(timeRemaining / windowDuration, 0), 1)
        let resetText = String(localized: "Resets in \(quotaDurationText(Int(timeRemaining)))")

        // Behind pace: more of the window's time remains than quota does, so at
        // the current burn rate the quota empties before the window resets.
        guard timeLeftFraction > quotaLeft + 0.01 else {
            return Result(timeLeftFraction: timeLeftFraction, resetText: resetText,
                          shortPercent: nil, runsOutText: nil)
        }
        let shortPercent = Int(round((timeLeftFraction - quotaLeft) * 100))
        let readingAge = max(0, now.timeIntervalSince(measuredAt ?? now))
        let elapsed = windowDuration - timeRemaining - readingAge
        let quotaUsed = max(0, 1 - quotaLeft)
        var runsOutText: String?
        var runsOutIn: TimeInterval?
        if elapsed > 0, elapsed >= windowDuration * minElapsedFraction, quotaUsed > 0 {
            // An empty quota stays at 0; a projection that has already passed with
            // quota left is outdated (negative) and is not shown.
            let secondsToRunout = quotaLeft > 0 ? quotaLeft / (quotaUsed / elapsed) - readingAge : 0
            if secondsToRunout.isFinite, secondsToRunout >= 0, secondsToRunout < timeRemaining {
                runsOutText = String(localized: "Runs out in \(quotaDurationText(Int(secondsToRunout)))")
                runsOutIn = secondsToRunout
            }
        }
        return Result(timeLeftFraction: timeLeftFraction, resetText: resetText,
                      shortPercent: shortPercent, runsOutText: runsOutText, runsOutIn: runsOutIn)
    }
}
