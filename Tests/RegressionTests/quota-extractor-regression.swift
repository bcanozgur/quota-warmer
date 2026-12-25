import Foundation
import SQLite3
@testable import QuotaWarmerCore

struct QuotaExtractorRegression {
    static func main() async {
        // Keep fixture events out of the app's /tmp diagnostics log. This only
        // touches the test binary's own defaults domain.
        DebugLevel.current = .off
        // Price every test from the repo's catalog files (the same files the app
        // bundles and fetches), never the network or a user cache.
        for tool in ToolID.allCases {
            let store = ModelCatalogStore.shared(for: tool)
            store.remoteRefreshEnabled = false
            require(store.adopt(repoCatalog(tool), source: "repo"), "Repo \(tool) catalog should install into the shared store")
        }
        let provider = QuotaProvider()
        let formatter = ISO8601DateFormatter()
        let sessionReset = Date().addingTimeInterval((4 * 3600) + (57 * 60))
        let weeklyReset = Date().addingTimeInterval(5 * 24 * 3600)

        let loggedOutAuth = ClaudeCLIAuthSnapshot.parse("""
        {"loggedIn":false,"authMethod":"none","apiProvider":"firstParty"}
        """)
        require(loggedOutAuth?.loggedIn == false, "Claude auth status should parse logged-out JSON")
        require(loggedOutAuth?.authMethod == "none", "Claude auth status should parse auth method")

        let loggedInAuth = ClaudeCLIAuthSnapshot.parse("""
        {"loggedIn":true,"authMethod":"oauth","apiProvider":"firstParty"}
        """)
        require(loggedInAuth?.loggedIn == true, "Claude auth status should parse logged-in JSON")
        let claudeWarmup = ToolID.claude.warmupCommand
        require(
            claudeWarmup.contains("--max-turns 1")
                && claudeWarmup.contains("--tools ''")
                && claudeWarmup.contains("--model haiku")
                && claudeWarmup.contains("--effort low")
                && claudeWarmup.contains("--no-session-persistence"),
            "Claude warmup should pin Haiku at the lowest effort to one no-tool, unsaved turn"
        )
        require(
            claudeWarmup.contains("--safe-mode")
                && claudeWarmup.contains("--strict-mcp-config")
                && claudeWarmup.contains("--system-prompt ")
                && claudeWarmup.contains(#""alwaysThinkingEnabled":false"#),
            "Claude warmup should skip user CLAUDE.md/MCP/skills context and thinking so one `hi` stays ~400 tokens"
        )
        require(
            ToolID.claude.fallbackWarmupCommand?.contains("--model haiku") == true
                && ToolID.claude.fallbackWarmupCommand?.contains("--max-turns 1") == true,
            "Claude warmup fallback must stay pinned to Haiku, never the user's default model"
        )
        require(
            WarmupRunner.isUnsupportedOptionFailure("error: unknown option '--safe-mode'")
                && !WarmupRunner.isUnsupportedOptionFailure("API Error: 529 overloaded")
                && !WarmupRunner.isUnsupportedOptionFailure("Claude usage limit reached"),
            "Claude warmup fallback should trigger only for flags an older CLI rejects"
        )
        require(
            ToolID.codex.warmupCommand.contains("--model gpt-5.6-luna")
                && ToolID.codex.warmupCommand.contains(#"model_reasoning_effort="low""#)
                && ToolID.codex.warmupCommand.contains("--ignore-user-config"),
            "Codex warmup should pin Luna with low reasoning and isolate user config"
        )
        require(ToolID.codex.fallbackWarmupCommand == nil, "Codex warmup must not fall back to a retired or expensive default model")

        let sanitizedFailure = WarmupRunner.sanitizedFailureDetail(
            #"""
            invalid request
Authorization: Bearer secret-token
access_token=private-value
{"refresh_token":"json-private-value"}
"""#
        )
        require(
            sanitizedFailure.contains("invalid request")
                && sanitizedFailure.contains("[REDACTED]")
                && !sanitizedFailure.contains("secret-token")
                && !sanitizedFailure.contains("private-value")
                && !sanitizedFailure.contains("json-private-value"),
            "Warmup failures should preserve actionable bounded detail while redacting credentials"
        )
        require(
            WarmupRunner.sanitizedFailureDetail(String(repeating: "x", count: 1_000), limit: 100).count == 101,
            "Warmup failure detail should be bounded"
        )

        let cliRefreshError = QuotaProviderError.cliRefreshRequired("Claude needs its CLI refresh")
        require(
            cliRefreshError.errorDescription == "Claude needs its CLI refresh",
            "An expired Claude quota credential must be recoverable without reporting a false logout"
        )

        let codexPayload: [String: Any] = [
            "data": [
                "limits": [
                    [
                        "label": "5 hour usage limit",
                        "remaining": 99,
                        "limit": 100,
                        "resets_at": formatter.string(from: sessionReset)
                    ],
                    [
                        "label": "Weekly usage limit",
                        "remaining_percent": 60,
                        "resets_at": formatter.string(from: weeklyReset)
                    ]
                ]
            ]
        ]
        let codex = provider.snapshot(
            tool: .codex,
            source: "test",
            corroboratingSource: nil,
            payload: codexPayload,
            message: nil
        )
        requireClose(codex.fiveHour?.remainingFraction, 0.99, "Codex 5h remaining")
        requireClose(codex.weekly?.remainingFraction, 0.60, "Codex weekly remaining")
        require(codex.fiveHour?.resetAt != nil, "Codex 5h reset should be extracted")

        // Real Codex `wham/usage` shape: used_percent is on a 0–100 scale, so
        // 1 means 1% used (99% remaining). The generic extractor would mis-read
        // a value of 1 as 100% used; the dedicated parser must not.
        let whamPayload: [String: Any] = [
            "rate_limit": [
                "primary_window": [
                    "used_percent": 1,
                    "limit_window_seconds": 18000,
                    "reset_after_seconds": 13466,
                    "reset_at": Int(sessionReset.timeIntervalSince1970)
                ],
                "secondary_window": [
                    "used_percent": 0,
                    "limit_window_seconds": 604800,
                    "reset_at": Int(weeklyReset.timeIntervalSince1970)
                ]
            ]
        ]
        let wham = provider.codexSnapshot(payload: whamPayload, source: "test", message: nil)
        requireClose(wham.fiveHour?.remainingFraction, 0.99, "Codex wham 5h remaining (1% used)")
        requireClose(wham.weekly?.remainingFraction, 1.0, "Codex wham weekly remaining (0% used)")
        require(wham.fiveHour?.resetAt != nil, "Codex wham 5h reset should be extracted")
        require(wham.fiveHour?.name == "5h", "Codex wham primary window should be 5h")

        // Banked reset credits: only unredeemed + unexpired, soonest expiry first.
        let creditsPayload: [String: Any] = ["credits": [
            ["id": "b", "status": "available", "title": "Full reset", "expires_at": "2026-10-29T18:47:24.251038Z"],
            ["id": "a", "status": "available", "title": "Full reset", "expires_at": "2026-10-22T19:12:07.257940Z"],
            ["id": "c", "status": "redeemed", "title": "Full reset", "expires_at": "2026-10-30T00:00:00Z"],
            ["id": "d", "status": "available", "title": "Full reset", "expires_at": "2026-09-01T00:00:00Z"],
        ]]
        let credits = QuotaProvider.parseResetCredits(creditsPayload, now: Date(timeIntervalSince1970: 1_791_000_000)) // 2026-10-03
        require(credits.map(\.id) == ["a", "b"], "Reset credits should keep available+unexpired, soonest first")

        // Consume response: applied only when windows_reset > 0; `no_credit` is an error.
        require((try? QuotaProvider.parseConsumeResult(["code": "ok", "windows_reset": 2])) == 2,
                "Consume with windows_reset > 0 should succeed")
        require((try? QuotaProvider.parseConsumeResult(["code": "no_credit", "credit": NSNull(), "windows_reset": 0])) == nil,
                "Consume no_credit should throw")
        require(wham.weekly?.name == "Weekly", "Codex wham secondary window should be weekly")

        var whamLaterPayload = whamPayload
        var whamLaterRateLimit = whamLaterPayload["rate_limit"] as! [String: Any]
        var whamLaterPrimary = whamLaterRateLimit["primary_window"] as! [String: Any]
        whamLaterPrimary["used_percent"] = 5
        whamLaterRateLimit["primary_window"] = whamLaterPrimary
        whamLaterPayload["rate_limit"] = whamLaterRateLimit
        let whamLater = provider.codexSnapshot(payload: whamLaterPayload, source: "test", message: nil)
        require(wham.rawWindowKey == whamLater.rawWindowKey, "Codex window key should not change as usage changes")

        let now = Date()

        // Some Codex plans have no 5h window: `primary_window` is a 30-day window
        // (limit_window_seconds 2592000). Placing it by slot made the "5h"
        // countdown read ~720h. Windows are placed by their length, not their slot.
        let codexMonthlyOnlyPayload: [String: Any] = [
            "rate_limit": [
                "primary_window": [
                    "used_percent": 6,
                    "limit_window_seconds": 2_592_000,
                    "reset_after_seconds": 2_000_000,
                    "reset_at": Int(now.addingTimeInterval(2_000_000).timeIntervalSince1970)
                ],
                "secondary_window": NSNull()
            ]
        ]
        let codexMonthlyOnly = provider.codexSnapshot(payload: codexMonthlyOnlyPayload, source: "test", message: nil)
        require(codexMonthlyOnly.fiveHour == nil, "A 30-day Codex window must never be the 5h window")
        require(codexMonthlyOnly.weekly == nil, "A 30-day Codex window must not be the weekly window")
        require(codexMonthlyOnly.extras.count == 1, "A 30-day Codex window is kept as an extra")
        // A weekly window reported in the primary slot still lands in weekly.
        let codexWeeklyPrimaryPayload: [String: Any] = [
            "rate_limit": [
                "primary_window": [
                    "used_percent": 40,
                    "limit_window_seconds": 604_800,
                    "reset_at": Int(now.addingTimeInterval(3 * 86_400).timeIntervalSince1970)
                ]
            ]
        ]
        let codexWeeklyPrimary = provider.codexSnapshot(payload: codexWeeklyPrimaryPayload, source: "test", message: nil)
        require(codexWeeklyPrimary.fiveHour == nil, "A weekly Codex primary window must not be the 5h window")
        requireClose(codexWeeklyPrimary.weekly?.remainingFraction, 0.60, "A weekly Codex primary window lands in weekly")

        // Generic extractor: a 5h window can't reset 7h from now, so an unlabeled
        // metric resetting that far out must not be taken as the 5h window.
        let genericFarResetPayload: [String: Any] = [
            "limits": [
                ["used": 10, "limit": 100, "resets_at": formatter.string(from: now.addingTimeInterval(7 * 3600))]
            ]
        ]
        let genericFarReset = provider.snapshot(
            tool: .claude, source: "test", corroboratingSource: nil, payload: genericFarResetPayload, message: nil
        )
        require(genericFarReset.fiveHour == nil, "A metric resetting 7h out must not be picked as the 5h window")

        let freshWindowPayload: [String: Any] = [
            "rate_limit": [
                "primary_window": [
                    "used_percent": 1,
                    "limit_window_seconds": 18000,
                    "reset_at": Int(now.addingTimeInterval((5 * 3600) - 120).timeIntervalSince1970)
                ]
            ]
        ]
        let freshWindow = provider.codexSnapshot(payload: freshWindowPayload, source: "test", message: nil)
        require(
            freshWindow.canAutoWarm(now: now, windowDuration: 5 * 3600),
            "Fresh window should allow auto warmup"
        )

        let alreadyActiveWindowPayload: [String: Any] = [
            "rate_limit": [
                "primary_window": [
                    "used_percent": 5,
                    "limit_window_seconds": 18000,
                    "reset_at": Int(now.addingTimeInterval((4 * 3600) + (20 * 60)).timeIntervalSince1970)
                ]
            ]
        ]
        let alreadyActiveWindow = provider.codexSnapshot(payload: alreadyActiveWindowPayload, source: "test", message: nil)
        require(
            !alreadyActiveWindow.canAutoWarm(now: now, windowDuration: 5 * 3600),
            "Already-active window should not allow auto warmup just because remaining is high"
        )

        // An idle (not-yet-started) Codex 5h window reports the full window length
        // as `reset_after_seconds` and a `reset_at` of now + the full window — a
        // sliding "if you started now" projection. It is a genuine, claimable
        // window: warming it (sending `hi`) is exactly the point, so auto-warm IS
        // allowed. The stable "idle" key plus `lastAutoWarmWindowEndsAt` prevent the
        // re-warm-every-poll storm, not a blanket exclusion from auto-warm.
        let idleWindowPayload: [String: Any] = [
            "rate_limit": [
                "primary_window": [
                    "used_percent": 1,
                    "limit_window_seconds": 18000,
                    "reset_after_seconds": 18000,
                    "reset_at": Int(now.addingTimeInterval(5 * 3600).timeIntervalSince1970)
                ]
            ]
        ]
        let idleWindow = provider.codexSnapshot(payload: idleWindowPayload, source: "test", message: nil)
        // The projected reset is still surfaced for display (the web shows it too)…
        require(idleWindow.fiveHour?.resetAt != nil, "Idle Codex 5h window should still surface its projected reset for display")
        require(idleWindow.fiveHour?.isIdle == true, "Idle Codex 5h window must be flagged idle")
        require(idleWindow.fiveHour?.isIdleFiveHourWindow == true, "Idle Codex 5h window must read as an idle 5h window")
        // It IS claimable, so auto-warm is allowed (this is the whole point for
        // Codex — open the not-yet-started window)…
        require(
            idleWindow.canAutoWarm(now: now, windowDuration: 5 * 3600),
            "Idle (not-yet-started) Codex window must allow auto warmup"
        )
        // …but until the window actually opens, it must not *confirm* a claim.
        require(
            !idleWindow.showsActiveWindow(now: now),
            "Idle (sliding-reset) Codex window must not confirm a phantom warm-up claim"
        )
        require(idleWindow.rawWindowKey == "test|idle", "Idle Codex window key must be stable (not the sliding reset)")

        // Auto-warm dedup for idle windows must ignore the stable "idle" key and
        // gate purely on the just-warmed window's end time. Otherwise a stored
        // "…|idle" key (e.g. left by an older build, or the previous idle period)
        // would permanently block claiming every later idle window.
        require(
            AutoWarmDedup.shouldWarm(
                currentWindowKey: "test|idle",
                lastWarmedWindowKey: "test|idle",
                lastWarmedWindowEndsAt: nil,
                currentWindowIsIdle: true,
                now: now
            ),
            "Idle window with a stale matching key but no live warmed-window end must be claimable"
        )
        require(
            !AutoWarmDedup.shouldWarm(
                currentWindowKey: "test|idle",
                lastWarmedWindowKey: "test|idle",
                lastWarmedWindowEndsAt: now.addingTimeInterval(3600),
                currentWindowIsIdle: true,
                now: now
            ),
            "Idle window must not re-warm while the just-claimed window is still open"
        )
        // A non-idle window keeps the strict key dedup (same active window key blocks).
        require(
            !AutoWarmDedup.shouldWarm(
                currentWindowKey: "test|2026-01-01T00:00:00Z",
                lastWarmedWindowKey: "test|2026-01-01T00:00:00Z",
                lastWarmedWindowEndsAt: nil,
                currentWindowIsIdle: false,
                now: now
            ),
            "Active window with a matching key must remain deduped"
        )

        let scheduledAt = Date(timeIntervalSince1970: 1_780_560_000)
        let scheduledDayKey = "2026-6-4"
        let catchUpNow = scheduledAt.addingTimeInterval(3 * 3600)
        let missedSchedule = MorningWarmupPolicy.decision(
            now: catchUpNow,
            scheduledAt: scheduledAt,
            dayKey: scheduledDayKey,
            lastSuccessfulDay: nil,
            liveWindowActive: false,
            sourceFresh: true,
            windowDuration: 5 * 3600
        )
        require(missedSchedule.shouldRun && missedSchedule.caughtUp, "Missed schedule should catch up within horizon")

        let alreadySucceededSchedule = MorningWarmupPolicy.decision(
            now: catchUpNow,
            scheduledAt: scheduledAt,
            dayKey: scheduledDayKey,
            lastSuccessfulDay: scheduledDayKey,
            liveWindowActive: false,
            sourceFresh: true,
            windowDuration: 5 * 3600
        )
        require(!alreadySucceededSchedule.shouldRun, "Per-tool successful scheduled warmup should dedupe same day")

        let unavailableQuotaSource = MorningWarmupPolicy.decision(
            now: catchUpNow,
            scheduledAt: scheduledAt,
            dayKey: scheduledDayKey,
            lastSuccessfulDay: nil,
            liveWindowActive: false,
            sourceFresh: false,
            windowDuration: 5 * 3600
        )
        require(!unavailableQuotaSource.shouldRun, "Unavailable live quota must skip catch-up")

        let activeWindowOverlap = MorningWarmupPolicy.decision(
            now: catchUpNow,
            scheduledAt: scheduledAt,
            dayKey: scheduledDayKey,
            lastSuccessfulDay: nil,
            liveWindowActive: true,
            sourceFresh: true,
            windowDuration: 5 * 3600
        )
        require(!activeWindowOverlap.shouldRun, "Current active local window should skip scheduled catch-up")

        let outsideCatchUpHorizon = MorningWarmupPolicy.decision(
            now: scheduledAt.addingTimeInterval((5 * 3600) + 1),
            scheduledAt: scheduledAt,
            dayKey: scheduledDayKey,
            lastSuccessfulDay: nil,
            liveWindowActive: false,
            sourceFresh: true,
            windowDuration: 5 * 3600
        )
        require(!outsideCatchUpHorizon.shouldRun, "Missed schedule outside the window horizon should not catch up")

        require(
            MorningWarmupPolicy.reservesAutomaticWarmup(
                now: scheduledAt.addingTimeInterval(-(4 * 3600)),
                scheduledAt: scheduledAt,
                windowDuration: 5 * 3600
            ),
            "General auto-warm must preserve the final full quota window before morning warm-up"
        )
        require(
            !MorningWarmupPolicy.reservesAutomaticWarmup(
                now: scheduledAt.addingTimeInterval(-(5 * 3600) - 1),
                scheduledAt: scheduledAt,
                windowDuration: 5 * 3600
            ),
            "General auto-warm may run before the reserved morning window"
        )

        require(
            MorningWarmupPolicy.resolvedLastSuccessfulDay(
                perToolDay: nil,
                legacyDay: scheduledDayKey,
                currentDay: scheduledDayKey
            ) == scheduledDayKey,
            "Legacy morning warm day should preserve today's dedup during migration"
        )
        require(
            MorningWarmupPolicy.resolvedLastSuccessfulDay(
                perToolDay: nil,
                legacyDay: "2026-6-3",
                currentDay: scheduledDayKey
            ) == nil,
            "Legacy morning warm day should not migrate stale days"
        )
        require(
            MorningWarmupPolicy.resolvedLastSuccessfulDay(
                perToolDay: scheduledDayKey,
                legacyDay: nil,
                currentDay: scheduledDayKey
            ) == scheduledDayKey,
            "Per-tool morning warm day should remain authoritative"
        )

        let postWarmFetchedAt = now.addingTimeInterval(2)
        let postWarmSnapshot = QuotaSnapshot(
            tool: .codex,
            fetchedAt: postWarmFetchedAt,
            primarySource: "test",
            corroboratingSource: nil,
            fiveHour: nil,
            weekly: nil,
            extras: [],
            rawWindowKey: "test|post-warm-window",
            message: nil
        )
        require(
            postWarmSnapshot.isClaimableAutoWindow(previousFetchedAt: now, now: postWarmFetchedAt.addingTimeInterval(1)),
            "Scheduled warmup should claim a fresh post-warm quota window"
        )

        let unchangedSnapshot = QuotaSnapshot(
            tool: .codex,
            fetchedAt: now,
            primarySource: "test",
            corroboratingSource: nil,
            fiveHour: nil,
            weekly: nil,
            extras: [],
            rawWindowKey: "test|old-window",
            message: nil
        )
        require(
            !unchangedSnapshot.isClaimableAutoWindow(previousFetchedAt: now, now: postWarmFetchedAt),
            "Scheduled warmup should not claim an unchanged quota snapshot"
        )

        let stalePostWarmSnapshot = QuotaSnapshot(
            tool: .codex,
            fetchedAt: now.addingTimeInterval(-31 * 60),
            primarySource: "test",
            corroboratingSource: nil,
            fiveHour: nil,
            weekly: nil,
            extras: [],
            rawWindowKey: "test|stale-window",
            message: nil
        )
        require(
            !stalePostWarmSnapshot.isClaimableAutoWindow(previousFetchedAt: nil, now: now),
            "Scheduled warmup should not claim stale quota snapshots"
        )

        let claudePayload: [String: Any] = [
            "plan_usage_limits": [
                [
                    "period": "Current session",
                    "usage_percent": 81,
                    "reset_at": formatter.string(from: sessionReset)
                ],
                [
                    "period": "Weekly limits All models",
                    "used_percent": 11,
                    "reset_at": formatter.string(from: weeklyReset)
                ]
            ]
        ]
        let claude = provider.snapshot(
            tool: .claude,
            source: "test",
            corroboratingSource: nil,
            payload: claudePayload,
            message: nil
        )
        requireClose(claude.fiveHour?.remainingFraction, 0.19, "Claude current-session remaining")
        requireClose(claude.weekly?.remainingFraction, 0.89, "Claude weekly remaining")

        // Claude OAuth usage emits ISO timestamps with fractional seconds and a
        // five_hour/seven_day shape — the reset must still be parsed.
        let claudeFractionalPayload: [String: Any] = [
            "five_hour": [
                "utilization": 22.0,
                "resets_at": "2026-06-04T11:10:00.973380+00:00"
            ],
            "seven_day": [
                "utilization": 17.0,
                "resets_at": "2026-06-09T20:00:00.973402+00:00"
            ]
        ]
        let claudeFractional = provider.snapshot(
            tool: .claude,
            source: "test",
            corroboratingSource: nil,
            payload: claudeFractionalPayload,
            message: nil
        )
        requireClose(claudeFractional.fiveHour?.remainingFraction, 0.78, "Claude five_hour remaining")
        require(claudeFractional.fiveHour?.resetAt != nil, "Claude fractional-seconds reset must parse")
        require(claudeFractional.weekly?.resetAt != nil, "Claude seven_day reset must parse")

        let claudeZeroUtilizationPayload: [String: Any] = [
            "five_hour": [
                "utilization": 0,
                "resets_at": "2026-06-05T16:20:01.015861+00:00"
            ],
            "seven_day": [
                "utilization": 27,
                "resets_at": "2026-06-09T20:00:01.015888+00:00"
            ]
        ]
        let claudeZeroUtilization = provider.claudeSnapshot(
            payload: claudeZeroUtilizationPayload,
            source: "Claude OAuth usage",
            corroboratingSource: nil,
            message: nil
        )
        requireClose(claudeZeroUtilization.fiveHour?.remainingFraction, 1.0, "Claude zero-utilization 5h remaining")
        require(claudeZeroUtilization.fiveHour?.resetAt != nil, "Claude zero-utilization 5h reset must parse")
        require(
            claudeZeroUtilization.fiveHour?.context != "5h idle window",
            "Claude zero-utilization active 5h window must not be converted to idle fallback"
        )
        requireClose(claudeZeroUtilization.weekly?.remainingFraction, 0.73, "Claude zero-utilization weekly remaining")

        // After a 5h window expires (and before the next request opens one), the
        // OAuth API returns a *populated* five_hour with no `resets_at`:
        // `{ utilization: 0, resets_at: null }`. That parses as a real, reset-less
        // metric at 100% left — leaving the UI with a 5h percentage but no
        // countdown, which made the menu bar fall back to the weekly window. It
        // must be surfaced as the idle 5h window (projected reset) instead.
        let claudeResetlessPayload: [String: Any] = [
            "five_hour": [
                "utilization": 0,
                "resets_at": NSNull()
            ],
            "seven_day": [
                "utilization": 27,
                "resets_at": "2026-06-09T20:00:01.015888+00:00"
            ]
        ]
        let claudeResetless = provider.claudeSnapshot(
            payload: claudeResetlessPayload,
            source: "Claude OAuth usage",
            corroboratingSource: nil,
            message: nil
        )
        require(claudeResetless.fiveHour?.isIdle == true,
                "Reset-less full Claude 5h window must be surfaced as idle")
        require(claudeResetless.fiveHour?.resetAt != nil,
                "Reset-less Claude 5h window must surface a projected reset so the menu bar shows a 5h countdown, not the weekly window")
        require(claudeResetless.rawWindowKey == "Claude OAuth usage|idle",
                "Reset-less Claude 5h window must use the stable idle key")
        requireClose(claudeResetless.fiveHour?.remainingFraction, 1.0, "Reset-less Claude 5h window reads fully available")

        let claudeRateLimitsPayload: [String: Any] = [
            "rate_limits": [
                "five_hour": [
                    "utilization": 81,
                    "resets_at": Int(sessionReset.timeIntervalSince1970)
                ],
                "seven_day": [
                    "utilization": 11,
                    "resets_at": Int(weeklyReset.timeIntervalSince1970)
                ]
            ]
        ]
        let claudeRateLimits = provider.snapshot(
            tool: .claude,
            source: "test",
            corroboratingSource: nil,
            payload: claudeRateLimitsPayload,
            message: nil
        )
        requireClose(claudeRateLimits.fiveHour?.remainingFraction, 0.19, "Claude rate_limits five_hour remaining")
        requireClose(claudeRateLimits.weekly?.remainingFraction, 0.89, "Claude rate_limits seven_day remaining")

        // Claude reports "no active 5h window" as an explicit null `five_hour`
        // (the user hasn't touched Claude in 5h). The app must surface that as an
        // idle, fully-available window — never a blank "--".
        let claudeIdlePayload: [String: Any] = [
            "five_hour": NSNull(),
            "seven_day": [
                "utilization": 26.0,
                "resets_at": formatter.string(from: weeklyReset)
            ]
        ]
        let claudeIdle = provider.claudeSnapshot(
            payload: claudeIdlePayload,
            source: "Claude OAuth usage",
            corroboratingSource: nil,
            message: nil
        )
        require(claudeIdle.fiveHour != nil, "Claude idle 5h window must surface a metric, not nil")
        requireClose(claudeIdle.fiveHour?.remainingFraction, 1.0, "Claude idle 5h window reads fully available")
        require(claudeIdle.fiveHour?.isIdle == true, "Claude idle 5h window must be flagged idle")
        require(claudeIdle.fiveHour?.isIdleFiveHourWindow == true, "Claude idle 5h window must read as an idle 5h window")
        // The idle window now carries a *projected* (sliding "if you started now")
        // reset of now + windowDuration so the menu bar/panel show a countdown
        // instead of a bare "100%". It must be in the future and ~5h out.
        require(claudeIdle.fiveHour?.resetAt != nil, "Claude idle 5h window must surface a projected reset for display")
        if let idleReset = claudeIdle.fiveHour?.resetAt {
            let projected = idleReset.timeIntervalSinceNow
            require(projected > 4.5 * 3600 && projected <= 5 * 3600 + 5,
                    "Claude idle 5h projected reset must be ~5h out, was \(projected)s")
        }
        // The projection slides every poll, so the dedup key must be the stable
        // "idle" marker, never the moving timestamp.
        require(claudeIdle.rawWindowKey == "Claude OAuth usage|idle",
                "Claude idle window key must be stable (not the sliding reset)")
        requireClose(claudeIdle.weekly?.remainingFraction, 0.74, "Claude idle weekly still parses")
        // The idle fallback is the absence of a claimed window. It must be
        // claimable by auto-warm, but it cannot confirm success until live quota
        // becomes active. Temporal dedup prevents the sliding projection from
        // sending another warm-up during the claimed five-hour duration.
        require(!claudeIdle.showsActiveWindow(), "Claude idle 5h fallback must not count as an active claimed window")
        require(claudeIdle.canAutoWarm(windowDuration: ToolID.claude.windowDuration),
                "Claude idle 5h window must allow an opted-in auto warmup")
        require(
            AutoWarmDedup.shouldWarm(
                currentWindowKey: claudeIdle.rawWindowKey,
                lastWarmedWindowKey: claudeIdle.rawWindowKey,
                lastWarmedWindowEndsAt: nil,
                currentWindowIsIdle: true,
                now: now
            ),
            "Claude idle window must remain claimable when no warmed duration is active"
        )
        require(
            !AutoWarmDedup.shouldWarm(
                currentWindowKey: claudeIdle.rawWindowKey,
                lastWarmedWindowKey: nil,
                lastWarmedWindowEndsAt: now.addingTimeInterval(ToolID.claude.windowDuration),
                currentWindowIsIdle: true,
                now: now
            ),
            "Claude idle window must not warm again during the already-claimed duration"
        )

        // With no active 5h window (null five_hour) close to the weekly reset, the
        // per-model weekly buckets (seven_day_sonnet/opus) reset within 8h. The 5h
        // selector's "short reset" heuristics used to pick one of them as the 5h
        // window, so the 5h countdown read ~8h. A seven-day bucket is never the 5h.
        let nearWeeklyReset = formatter.string(from: now.addingTimeInterval(7.5 * 3600))
        let claudeIdleNearWeeklyPayload: [String: Any] = [
            "five_hour": NSNull(),
            "seven_day": ["utilization": 76.0, "resets_at": nearWeeklyReset],
            "seven_day_sonnet": ["utilization": 12.0, "resets_at": nearWeeklyReset],
            "seven_day_opus": ["utilization": 30.0, "resets_at": nearWeeklyReset],
            "seven_day_oauth_apps": NSNull(),
            "extra_usage": ["is_enabled": false, "utilization": NSNull()]
        ]
        let claudeIdleNearWeekly = provider.claudeSnapshot(
            payload: claudeIdleNearWeeklyPayload,
            source: "Claude OAuth usage",
            corroboratingSource: nil,
            message: nil
        )
        require(claudeIdleNearWeekly.fiveHour?.isIdle == true,
                "Null five_hour near the weekly reset must be the idle 5h window, not a seven-day bucket")
        if let reset = claudeIdleNearWeekly.fiveHour?.resetAt {
            require(reset.timeIntervalSinceNow <= 5 * 3600 + 5,
                    "Claude 5h countdown must never exceed 5h, was \(reset.timeIntervalSinceNow)s")
        }
        requireClose(claudeIdleNearWeekly.weekly?.remainingFraction, 0.24, "Near-reset Claude weekly still parses")
        // Same buckets next to a real five_hour: five_hour must still win.
        var claudeActiveNearWeeklyPayload = claudeIdleNearWeeklyPayload
        claudeActiveNearWeeklyPayload["five_hour"] = [
            "utilization": 38.0, "resets_at": formatter.string(from: sessionReset)
        ]
        let claudeActiveNearWeekly = provider.claudeSnapshot(
            payload: claudeActiveNearWeeklyPayload,
            source: "Claude OAuth usage",
            corroboratingSource: nil,
            message: nil
        )
        requireClose(claudeActiveNearWeekly.fiveHour?.remainingFraction, 0.62, "Real five_hour beats seven-day buckets")
        require(claudeActiveNearWeekly.fiveHour?.isIdle == false, "Real five_hour must not be idle")

        // A freshly-warmed window carries a live reset in the future and *must*
        // confirm the warm-up claim.
        let claudeActiveWindowPayload: [String: Any] = [
            "five_hour": [
                "utilization": 1.0,
                "resets_at": formatter.string(from: sessionReset)
            ],
            "seven_day": [
                "utilization": 20.0,
                "resets_at": formatter.string(from: weeklyReset)
            ]
        ]
        let claudeActiveWindow = provider.claudeSnapshot(
            payload: claudeActiveWindowPayload,
            source: "Claude OAuth usage",
            corroboratingSource: nil,
            message: nil
        )
        require(claudeActiveWindow.showsActiveWindow(), "A live future-reset 5h window must confirm a warm-up claim")
        // The regression that motivated this: utilization is a 0–100 scale, so a
        // freshly-warmed window at 1% used must read as 99% left — not 0% (which
        // happened when `utilization: 1.0` was misread as a 0–1 fraction).
        requireClose(claudeActiveWindow.fiveHour?.remainingFraction, 0.99, "utilization 1.0 means 1% used (99% left), not 100% used")

        // Right at a window rollover the API can pair the *new* window's reset
        // (just opened, ~5h left) with the just-ended window's high utilization
        // (reads as ~0% left). That's physically impossible in the first minutes,
        // so it must be flagged as an unsettled artifact (UI shows "settling").
        let claudeRolloverArtifactPayload: [String: Any] = [
            "five_hour": [
                "utilization": 99.0,
                "resets_at": formatter.string(from: sessionReset)
            ],
            "seven_day": [
                "utilization": 9.0,
                "resets_at": formatter.string(from: weeklyReset)
            ]
        ]
        let claudeRollover = provider.claudeSnapshot(
            payload: claudeRolloverArtifactPayload,
            source: "Claude OAuth usage",
            corroboratingSource: nil,
            message: nil
        )
        require(
            claudeRollover.isUnsettledRolloverReading(windowDuration: ToolID.claude.windowDuration),
            "A just-opened 5h window reading ~0% left must be flagged as an unsettled rollover artifact"
        )
        // A genuinely active window (settled, plenty left) must NOT be flagged.
        require(
            !claudeActiveWindow.isUnsettledRolloverReading(windowDuration: ToolID.claude.windowDuration),
            "A settled active window with quota left must not be treated as a rollover artifact"
        )
        // The idle (null five_hour) fallback is a separate state and must not be
        // flagged as a rollover artifact either (its reset is an idle projection,
        // not a freshly-opened window).
        require(
            !claudeIdle.isUnsettledRolloverReading(windowDuration: ToolID.claude.windowDuration),
            "Idle 5h fallback must not be treated as a rollover artifact"
        )

        // A populated five_hour must still parse normally through claudeSnapshot.
        let claudeActive = provider.claudeSnapshot(
            payload: claudeFractionalPayload,
            source: "Claude OAuth usage",
            corroboratingSource: nil,
            message: nil
        )
        requireClose(claudeActive.fiveHour?.remainingFraction, 0.78, "Claude active 5h still parses via claudeSnapshot")

        let genericRemainingPayload: [String: Any] = [
            "limits": [
                [
                    "window": "5h current remaining",
                    "percent": 99,
                    "resets_in": 17_820
                ]
            ]
        ]
        let generic = provider.snapshot(
            tool: .codex,
            source: "test",
            corroboratingSource: nil,
            payload: genericRemainingPayload,
            message: nil
        )
        requireClose(generic.fiveHour?.remainingFraction, 0.99, "Generic remaining-percent context")
        require(generic.fiveHour?.resetAt != nil, "Relative reset should be extracted")

        let empty = provider.snapshot(
            tool: .claude,
            source: "test",
            corroboratingSource: nil,
            payload: ["status": "ok"],
            message: nil
        )
        require(empty.fiveHour == nil, "Missing quota fields should not fabricate a 5h metric")
        require(empty.weekly == nil, "Missing quota fields should not fabricate a weekly metric")

        testLocalClaudeTokenUsage()
        testLocalClaudeOpenUsageCostCompatibility()
        testCurrentClaudePricing()
        testClaudeCatalogMatchingAndValidation()
        testCodexCatalogMatching()
        testAntigravityCatalogMatching()
        testLocalAntigravityTokenUsage()
        testCatalogRevisionsAndUnpricedModels()
        await testCatalogWarmupModelFallback()
        testAntigravityQuotaSummary()
        testAntigravityDiscoveryAndRunState()
        await testAntigravityQuotaForceRefresh()
        await testAntigravityWarmupModelFallback()
        testLocalCodexTokenUsage()
        testCurrentCodexPricingAndUnknownModels()
        testCodexSessionMetadataModelAndUTCDayBuckets()
        testIncrementalUsageScan()

        let visibleReadySources = [
            "Sources/QuotaWarmer/Views/MenuBarLabel.swift",
            "Sources/QuotaWarmer/Views/ToolTabView.swift",
            "Sources/QuotaWarmer/Views/MenuContent.swift"
        ]
        for sourcePath in visibleReadySources {
            let source = readSource(sourcePath)
            require(!source.contains("\"ready\""), "\(sourcePath) must not render a lowercase ready status")
            require(!source.contains("\"Ready\""), "\(sourcePath) must not render an uppercase Ready status")
        }

        // AppState's behavior is split across the coordinators and ToolState; assert on all of it.
        let coordinatorsDir = "Sources/QuotaWarmer/Coordinators"
        let coordinatorFiles = ((try? FileManager.default.contentsOfDirectory(atPath: coordinatorsDir)) ?? [])
            .filter { $0.hasSuffix(".swift") }.sorted()
        let appStateSource = (coordinatorFiles.map { "\(coordinatorsDir)/\($0)" }
            + ["Sources/QuotaWarmer/Models/ToolState.swift", "Sources/QuotaWarmer/AppState.swift"])
            .map(readSource).joined(separator: "\n")
        require(
            appStateSource.contains("liveMetric?.resetAt == nil || liveMetric?.isIdle == true")
                && appStateSource.contains("state.rememberConfirmedWarmup(startedAt: result.date, duration: tool.windowDuration)"),
            "Successful warmup must persist a confirmed reset fallback when live quota has no real (non-idle) reset"
        )

        let credentialStoreSource = readSource("Sources/QuotaWarmer/Services/CredentialStore.swift")
        // LAContext/kSecUseAuthenticationContext governs only the data-protection
        // keychain, so it silenced nothing: background polls kept opening the
        // login-password window (observed 2026-08-20 in the diagnostics log).
        require(
            credentialStoreSource.contains("SecKeychainSetUserInteractionAllowed(false)")
                && credentialStoreSource.contains("allowsUserInteraction")
                && !credentialStoreSource.contains("interactionNotAllowed = true"),
            "Background Claude Keychain reads must be silenced with SecKeychainSetUserInteractionAllowed, not LAContext"
        )
        require(
            credentialStoreSource.contains("SecKeychainSetUserInteractionAllowed(previous.boolValue)"),
            "The process-wide Keychain interaction flag must be restored after a background read"
        )
        // The dialog kept coming back because the item's partition list holds
        // `apple-tool:` while QuotaWarmer's partition is `teamid:…`; "Always
        // Allow" adds a trusted app but never the partition. Reading through the
        // tool the item already trusts is the path that does not prompt, so it
        // has to be tried before the in-process read that does.
        let toolReadIndex = credentialStoreSource.range(of: "securityToolPassword(service: service)")?.lowerBound
        let inProcessReadIndex = credentialStoreSource.range(of: "claudeKeychainPassword(service: service")?.lowerBound
        require(
            toolReadIndex != nil && inProcessReadIndex != nil && toolReadIndex! < inProcessReadIndex!,
            "The prompt-free `security` read must be attempted before the in-process read that can prompt"
        )
        require(
            credentialStoreSource.contains("\"find-generic-password\", \"-w\", \"-s\", service"),
            "The prompt-free Claude read must stay a read-only `security find-generic-password`"
        )
        require(
            credentialStoreSource.contains("if process.isRunning { process.terminate() }"),
            "The `security` read must time out so a stuck Keychain dialog cannot outlive it"
        )
        // Every read that runs on a background poll has to be silenced, not just
        // the Claude one: a foreign Codex item, or a mirror left behind by an
        // older signature, would otherwise open the same password window.
        let unguardedReads = credentialStoreSource.components(separatedBy: .newlines)
            .filter { $0.contains("SecItemCopyMatching(query as CFDictionary, &item)") }
            .filter { !$0.contains("//") }
        require(
            unguardedReads.count == 4,
            "Unexpected number of Keychain reads (\(unguardedReads.count)); each one must be reviewed for dialog suppression"
        )
        require(
            credentialStoreSource.components(separatedBy: "Self.withoutKeychainDialogs {").count - 1 == 3,
            "The mirror, Codex and background Claude reads must all run inside withoutKeychainDialogs"
        )
        // QuotaWarmer mirrors Claude's *access* token into an item it owns, so a
        // relaunch does not re-trigger the macOS approval dialog. The dangerous
        // things that mirror must never do are spelled out below; a blanket ban on
        // Keychain writes would also forbid the safe mirror, so assert the actual
        // invariants instead.
        require(
            credentialStoreSource.contains("Self.claudeCacheService")
                && credentialStoreSource.contains("claudeCacheService = \"com.quotawarmer.app.claude-oauth-cache\""),
            "The Claude credential mirror must live in a Keychain service QuotaWarmer owns"
        )
        for writeCall in ["SecItemAdd", "SecItemUpdate", "SecItemDelete"] {
            for line in credentialStoreSource.components(separatedBy: .newlines)
            where line.contains(writeCall) {
                require(
                    !line.contains("Claude Code-credentials") && !line.contains("claudeKeychainServices"),
                    "Keychain writes must never target Claude Code's own credential item (\(writeCall))"
                )
            }
        }
        require(
            !credentialStoreSource.contains("/v1/oauth/token")
                && !credentialStoreSource.contains("grant_type=refresh_token"),
            "QuotaWarmer must not run a Claude token-refresh chain of its own"
        )
        require(
            credentialStoreSource.contains("struct CachedClaudeCredential")
                && !credentialStoreSource.components(separatedBy: "struct CachedClaudeCredential")[1]
                    .components(separatedBy: "}")[0]
                    .contains("refreshToken"),
            "The mirrored Claude credential must hold only the access token, never the rotating refresh token"
        )
        // The Refresh button was a silent no-op for the whole backoff window: a
        // 4h rate-limit Retry-After pinned the menu bar to a stale reading and
        // every click returned before making a request.
        require(
            appStateSource.contains("if force {\n                clearQuotaBackoff(for: state)"),
            "A user-initiated refresh must clear and bypass the quota rate-limit backoff"
        )
        require(
            appStateSource.contains("func refreshQuotaManually")
                && appStateSource.components(separatedBy: "func refreshQuotaManually")[1]
                    .components(separatedBy: "\n    }")[0]
                    .contains("force: true"),
            "The Refresh button must force its fetch through, not return early on backoff"
        )
        for viewPath in ["Sources/QuotaWarmer/Views/MainTabView.swift", "Sources/QuotaWarmer/Views/MenuContent.swift"] {
            require(
                !readSource(viewPath).contains("appState.refreshQuota(for:"),
                "\(viewPath) must route its Refresh control through refreshQuotaManually"
            )
        }
        // A blocked poll must not make the menu bar lie. While the known reset is
        // still ahead the old numbers stay valid (keep counting down even when the
        // dot is yellow); once it passes, the window rolled over and the old
        // percentage would badly understate the quota actually available.
        require(
            appStateSource.contains("quotaSnapshot?.primaryWindowRolledOver()"),
            "ToolState must derive the rolled-over window from the snapshot"
        )

        // Behavioral coverage for the rollover rule itself: the user's screenshot
        // showed a stale 29% long after that window had already reset.
        let rolloverNow = Date()
        func claudeWindow(resetOffset: TimeInterval) -> QuotaSnapshot {
            provider.snapshot(
                tool: .claude,
                source: "test",
                corroboratingSource: nil,
                payload: [
                    "rate_limits": [
                        "five_hour": [
                            "utilization": 71,
                            "resets_at": Int(rolloverNow.addingTimeInterval(resetOffset).timeIntervalSince1970)
                        ]
                    ]
                ],
                message: nil
            )
        }
        require(
            !claudeWindow(resetOffset: 2 * 3600).primaryWindowRolledOver(now: rolloverNow),
            "A stale snapshot whose reset is still ahead is accurate and must keep its countdown"
        )
        require(
            claudeWindow(resetOffset: -60).primaryWindowRolledOver(now: rolloverNow),
            "Once the known reset has passed the window rolled over and 29% must not be reported as current"
        )
        require(
            !claudeIdle.primaryWindowRolledOver(now: rolloverNow),
            "An idle projection has no real window to roll over"
        )
        // The menu-bar text lives in QuotaDisplay.menuBarText (behavior covered
        // by quota-display-regression.swift); the label must feed it the flag.
        let menuBarSource = readSource("Sources/QuotaWarmer/Views/MenuBarLabel.swift")
        let menuBarTextSource = readSource("Sources/QuotaWarmer/Models/QuotaDisplay.swift")
        require(
            menuBarSource.contains("primaryWindowRolledOver: st.primaryWindowRolledOver")
                && menuBarTextSource.range(of: "if input.primaryWindowRolledOver")!.lowerBound
                    < menuBarTextSource.range(of: "if let remaining = input.remainingFraction")!.lowerBound,
            "The menu bar must report a rolled-over window as restored before falling back to the stale percentage"
        )
        require(
            !readSource("Sources/QuotaWarmer/Services/QuotaProvider.swift")
                .contains("forHTTPHeaderField: \"User-Agent\""),
            "Must not borrow the Claude Code user agent: measured 2026-08-04, it returns an ~8x longer Retry-After"
        )

        // The bug the user actually hit: forcing the fetch through the backoff in
        // AppState is useless while the control that triggers it is greyed out for
        // the entire retry window, which is precisely when a retry is wanted.
        for viewPath in ["Sources/QuotaWarmer/Views/MainTabView.swift", "Sources/QuotaWarmer/Views/ToolTabView.swift"] {
            let source = readSource(viewPath)
            require(
                !source.contains("isFetchingQuota || state.quotaBackoffActive")
                    && !source.contains("isFetchingQuota || toolState.quotaBackoffActive"),
                "\(viewPath) must not disable Refresh while a quota rate-limit backoff is active"
            )
        }
        require(
            appStateSource.contains("guard tool.kind != .claude || !state.isFetchingQuota else { return }"),
            "Concurrent Claude refresh triggers must collapse to a single in-flight request chain"
        )
        // The Refresh buttons only read quota (user request 2026-12-14): a click
        // must never spend a warm-up, even in Auto-warm mode. The timer poll
        // claims a fresh window within the 10-minute auto-warm gate.
        require(
            appStateSource.components(separatedBy: "func refreshQuotaManually")[1]
                .components(separatedBy: "\n    }")[0]
                .contains("allowAutomaticWarmup: false")
                && !appStateSource.contains("let shouldAutoWarm = tool.kind == .claude"),
            "A manual Refresh must only fetch quota and never trigger an auto-warm"
        )
        require(
            appStateSource.contains("if tool.kind == .claude { state.isFetchingQuota = false }"),
            "Claude auto-warm must release the outer fetch before post-warm verification"
        )
        let quotaProviderSource = readSource("Sources/QuotaWarmer/Services/QuotaProvider.swift")
        require(
            !quotaProviderSource.contains("credential.isExpired, let refreshed = try?"),
            "An expired Claude credential refresh failure must not be swallowed before another request"
        )
        require(
            quotaProviderSource.contains("QuotaProviderError.cliRefreshRequired")
                && quotaProviderSource.contains("credentialStore.invalidateCachedClaudeCredential(for: provider)")
                && !quotaProviderSource.contains("/v1/oauth/token"),
            "Expired Claude credentials must defer refresh-token rotation to Claude Code and re-read its fresh credential"
        )
        require(
            !appStateSource.contains("allowsClaudeCLIRecovery")
                && !appStateSource.contains("triggerWarmup(tool: .claude, mode: \"auto\")"),
            "A failed live quota fetch must never spend quota merely to recover Claude credentials"
        )
        require(
            appStateSource.contains("ProcessInfo.processInfo.beginActivity")
                && appStateSource.contains("ProcessInfo.processInfo.endActivity"),
            "Scheduled morning warm-up must hold a bounded activity assertion across short DarkWake sessions"
        )
        require(
            !appStateSource.contains("let cliReady = await applyCLIAuthenticationStatusIfNeeded(for: tool, to: state)")
                && appStateSource.contains("if allowAutomaticWarmup {"),
            "A successful Claude OAuth quota fetch must not be overridden by headless CLI auth status"
        )
        let warmupRunnerSource = readSource("Sources/QuotaWarmer/Services/WarmupRunner.swift")
        require(
            !warmupRunnerSource.contains("switch await claudeAuthenticationStatus(pathPrefix: pathPrefix)"),
            "Claude warmup must let the actual command, not a headless status preflight, determine auth failure"
        )

        testAutoWarmDecision(appStateSource: appStateSource)

        print("quota extractor regression tests passed")
    }

    // MARK: - Auto-warm decision

    /// Every gating rule of `AutoWarmDecision` (the auto-warm brain `AppState`
    /// calls), each against a fixed clock.
    private static func testAutoWarmDecision(appStateSource: String) {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let window: TimeInterval = 5 * 3600

        func snapshot(
            fetchedAgo: TimeInterval = 0,
            openedAgo: TimeInterval? = 120,
            remaining: Double = 1,
            idle: Bool = false,
            key: String = "test|K1",
            hasFiveHour: Bool = true
        ) -> QuotaSnapshot {
            let metric = QuotaMetric(
                name: "5h",
                usedPercent: 1 - remaining,
                remainingPercent: remaining,
                resetAt: openedAgo.map { now.addingTimeInterval(window - $0) },
                detail: nil,
                isIdle: idle
            )
            return QuotaSnapshot(
                tool: .codex,
                fetchedAt: now.addingTimeInterval(-fetchedAgo),
                primarySource: "test",
                corroboratingSource: nil,
                fiveHour: hasFiveHour ? metric : nil,
                weekly: nil,
                extras: [],
                rawWindowKey: key,
                message: nil
            )
        }
        let openGate = AutoWarmDecision.Gate(
            isAutoWarmEnabled: true,
            globalPassive: false,
            isWarming: false,
            authStatus: .available,
            rateLimitGuard: true,
            backoffUntil: nil
        )
        let freshWindow = AutoWarmDecision.Window(
            sourceHealth: .healthy,
            snapshot: snapshot(),
            windowDuration: window,
            lastAutoWindowKey: nil,
            lastAutoWarmWindowEndsAt: nil,
            upcomingMorningAt: nil
        )
        func gate(_ edit: (inout AutoWarmDecision.Gate) -> Void) -> AutoWarmDecision {
            var g = openGate
            edit(&g)
            return AutoWarmDecision.gate(g, now: now)
        }
        func decide(at time: Date = now, _ edit: (inout AutoWarmDecision.Window) -> Void) -> AutoWarmDecision {
            var w = freshWindow
            edit(&w)
            return AutoWarmDecision.window(w, now: time)
        }

        // Gate: per-tool and global switches, checked before any quota request.
        require(AutoWarmDecision.gate(openGate, now: now) == .warm, "Auto-warm gate: an opted-in, idle, signed-in tool passes")
        require(gate { $0.isAutoWarmEnabled = false } == .skip(.autoWarmOff), "Auto-warm gate: a monitor-only/off tool never warms")
        require(gate { $0.globalPassive = true } == .skip(.paused), "Auto-warm gate: global pause blocks warm-ups")
        require(
            gate { $0.isAutoWarmEnabled = false; $0.globalPassive = true } == .skip(.autoWarmOff),
            "Auto-warm gate: the per-tool switch is reported before the global pause"
        )
        require(gate { $0.isWarming = true } == .skip(.warmupInProgress), "Auto-warm gate: never start a second concurrent warm-up")
        require(gate { $0.authStatus = .failed } == .skip(.authUnavailable(.failed)), "Auto-warm gate: failed auth blocks warm-ups")
        require(gate { $0.authStatus = .missing } == .skip(.authUnavailable(.missing)), "Auto-warm gate: missing auth blocks warm-ups")
        require(gate { $0.authStatus = .unknown } == .warm, "Auto-warm gate: not-yet-checked auth must not block")
        let backoffEnds = now.addingTimeInterval(60)
        require(
            gate { $0.backoffUntil = backoffEnds } == .skip(.backoff(until: backoffEnds)),
            "Auto-warm gate: an active backoff blocks while the rate-limit guard is on"
        )
        require(gate { $0.backoffUntil = now.addingTimeInterval(-1) } == .warm, "Auto-warm gate: an expired backoff no longer blocks")
        require(gate { $0.backoffUntil = now } == .warm, "Auto-warm gate: a backoff ending exactly now no longer blocks")
        require(
            gate { $0.rateLimitGuard = false; $0.backoffUntil = backoffEnds } == .warm,
            "Auto-warm gate: with the rate-limit guard off, backoff is ignored"
        )

        // Window: the refreshed quota reading.
        require(decide { _ in } == .warm, "Auto-warm window: a fresh, full, just-opened window warms")
        require(decide { $0.sourceHealth = .stale } == .skip(.sourceUnhealthy(.stale)), "Auto-warm window: a stale source never warms")
        require(
            decide { $0.sourceHealth = .rateLimited } == .skip(.sourceUnhealthy(.rateLimited)),
            "Auto-warm window: a rate-limited source never warms"
        )
        require(decide { $0.snapshot = nil } == .skip(.noQuotaReading), "Auto-warm window: no snapshot never warms")
        require(decide { $0.snapshot = snapshot(hasFiveHour: false) } == .skip(.noQuotaReading), "Auto-warm window: no 5h metric never warms")
        require(decide { $0.snapshot = snapshot(openedAgo: nil) } == .skip(.noQuotaReading), "Auto-warm window: a 5h metric with no reset never warms")
        require(decide { $0.snapshot = snapshot(fetchedAgo: 5 * 60) } == .warm, "Auto-warm window: a 5-minute-old snapshot is still fresh")
        require(
            decide { $0.snapshot = snapshot(fetchedAgo: 5 * 60 + 1) } == .skip(.snapshotNotFresh(.stale)),
            "Auto-warm window: a stale snapshot never warms"
        )
        require(
            decide { $0.snapshot = snapshot(fetchedAgo: 31 * 60) } == .skip(.snapshotNotFresh(.expired)),
            "Auto-warm window: an expired snapshot never warms"
        )
        require(decide { $0.snapshot = snapshot(remaining: 0.95) } == .warm, "Auto-warm window: exactly 95% left is claimable")
        require(
            decide { $0.snapshot = snapshot(remaining: 0.94) } == .skip(.windowInUse(remaining: 0.94)),
            "Auto-warm window: under 95% left means the window is in use"
        )
        require(decide { $0.snapshot = snapshot(openedAgo: 10 * 60) } == .warm, "Auto-warm window: a window opened 10 minutes ago is still claimable")
        require(
            decide { $0.snapshot = snapshot(openedAgo: 10 * 60 + 1) } == .skip(.windowNotJustOpened),
            "Auto-warm window: a window opened over 10 minutes ago is already running"
        )
        require(
            decide { $0.snapshot = snapshot(openedAgo: -60) } == .skip(.windowNotJustOpened),
            "Auto-warm window: a reset beyond one full window ahead is not a just-opened window"
        )

        // Morning reservation: the last full window before the pre-warm is kept for it.
        let morningSoon = now.addingTimeInterval(4 * 3600)
        require(
            decide { $0.upcomingMorningAt = morningSoon } == .skip(.reservedForMorning(at: morningSoon)),
            "Auto-warm window: the window before the morning pre-warm is reserved"
        )
        require(
            decide { $0.upcomingMorningAt = now.addingTimeInterval(window + 1) } == .warm,
            "Auto-warm window: before the reserved interval auto-warm may run"
        )
        require(
            decide { $0.upcomingMorningAt = morningSoon; $0.lastAutoWindowKey = "test|K1" } == .skip(.reservedForMorning(at: morningSoon)),
            "Auto-warm window: the morning reservation is reported before dedup"
        )

        // Dedup: the same window is warmed at most once.
        require(decide { $0.lastAutoWindowKey = "test|K1" } == .skip(.alreadyWarmedWindow), "Auto-warm dedup: the same window key never warms twice")
        require(decide { $0.lastAutoWindowKey = "test|K0" } == .warm, "Auto-warm dedup: a new window key warms")
        let warmedEnds = now.addingTimeInterval(3600)
        require(
            decide { $0.lastAutoWindowKey = "test|K0"; $0.lastAutoWarmWindowEndsAt = warmedEnds } == .skip(.warmedWindowActive(until: warmedEnds)),
            "Auto-warm dedup: a drifting key must not re-warm while the warmed window is open"
        )
        require(
            decide { $0.lastAutoWindowKey = "test|K1"; $0.lastAutoWarmWindowEndsAt = warmedEnds } == .skip(.warmedWindowActive(until: warmedEnds)),
            "Auto-warm dedup: an open warmed window is the reason reported over a matching key"
        )
        require(
            decide { $0.lastAutoWindowKey = "test|K1"; $0.lastAutoWarmWindowEndsAt = now.addingTimeInterval(-1) } == .skip(.alreadyWarmedWindow),
            "Auto-warm dedup: a matching key still blocks after the warmed window ended"
        )
        require(
            decide { $0.lastAutoWindowKey = "test|K0"; $0.lastAutoWarmWindowEndsAt = now } == .warm,
            "Auto-warm dedup: a warmed window ending exactly now no longer blocks"
        )
        require(
            decide { $0.snapshot = snapshot(idle: true, key: "test|idle"); $0.lastAutoWindowKey = "test|idle" } == .warm,
            "Auto-warm dedup: an idle window ignores its stable key"
        )
        require(
            decide {
                $0.snapshot = snapshot(idle: true, key: "test|idle")
                $0.lastAutoWindowKey = "test|idle"
                $0.lastAutoWarmWindowEndsAt = warmedEnds
            } == .skip(.warmedWindowActive(until: warmedEnds)),
            "Auto-warm dedup: an idle window still waits for the warmed window to end"
        )

        // Expired Claude token: no fresh reading until the CLI runs, and the
        // warm-up is that run. Allowed only once the last known window ended.
        func expired(_ edit: (inout AutoWarmDecision.Window) -> Void) -> AutoWarmDecision {
            decide {
                $0.sourceHealth = .stale
                $0.awaitingCLITokenRefresh = true
                $0.snapshot = snapshot(fetchedAgo: 8 * 3600, openedAgo: window + 3600, remaining: 0.2)
                edit(&$0)
            }
        }
        require(expired { _ in } == .warm, "Expired token: a last window that already reset warms (the CLI run refreshes the token)")
        require(
            expired { $0.lastAutoWindowKey = "test|K1" } == .warm,
            "Expired token: the old window's key must not block (it is the ended window's key)"
        )
        require(
            expired { $0.snapshot = snapshot(fetchedAgo: 3600, openedAgo: 3600, remaining: 0.2) } == .skip(.sourceUnhealthy(.stale)),
            "Expired token: a last window still running never warms blind"
        )
        require(
            expired { $0.snapshot = snapshot(fetchedAgo: 3600, openedAgo: window, remaining: 0.2) } == .warm,
            "Expired token: a last window resetting exactly now counts as ended"
        )
        require(
            expired { $0.snapshot = snapshot(fetchedAgo: 3600, idle: true, key: "test|idle") } == .warm,
            "Expired token: an idle last reading has no running window"
        )
        require(expired { $0.snapshot = nil } == .skip(.sourceUnhealthy(.stale)), "Expired token: no last reading never warms")
        require(
            expired { $0.snapshot = snapshot(fetchedAgo: 3600, hasFiveHour: false) } == .skip(.sourceUnhealthy(.stale)),
            "Expired token: a last reading without a 5h metric never warms"
        )
        require(
            expired { $0.awaitingCLITokenRefresh = false } == .skip(.sourceUnhealthy(.stale)),
            "Expired token: any other unhealthy source still never warms"
        )
        require(
            expired { $0.upcomingMorningAt = morningSoon } == .skip(.reservedForMorning(at: morningSoon)),
            "Expired token: the window before the morning pre-warm stays reserved"
        )
        require(
            expired { $0.lastAutoWarmWindowEndsAt = warmedEnds } == .skip(.warmedWindowActive(until: warmedEnds)),
            "Expired token: a warm-up whose re-check still failed is not repeated until its window ends"
        )
        require(
            expired { $0.sourceHealth = .healthy; $0.snapshot = snapshot() } == .warm,
            "Expired token: a healthy reading takes the normal path"
        )
        let rolledOver = snapshot(fetchedAgo: 8 * 3600, openedAgo: window + 3600, remaining: 0.2)
        let running = snapshot(fetchedAgo: 3600, openedAgo: 3600, remaining: 0.2)
        require(rolledOver.lastKnownWindowEnded(now: now), "Expired token: a passed reset is an ended window")
        require(!running.lastKnownWindowEnded(now: now), "Expired token: a future reset is a running window")

        // Same window twice, then the next window: warm, remember, skip, warm again.
        var flow = freshWindow
        require(AutoWarmDecision.window(flow, now: now) == .warm, "Auto-warm flow: the first poll of a fresh window warms")
        let firstReset = flow.snapshot!.fiveHour!.resetAt!
        flow.lastAutoWindowKey = flow.snapshot!.rawWindowKey
        flow.lastAutoWarmWindowEndsAt = firstReset
        require(
            AutoWarmDecision.window(flow, now: now.addingTimeInterval(60)) == .skip(.warmedWindowActive(until: firstReset)),
            "Auto-warm flow: the next poll of the same window does not warm again"
        )
        let nextWindowNow = firstReset.addingTimeInterval(60)
        flow.snapshot = QuotaSnapshot(
            tool: .codex,
            fetchedAt: nextWindowNow,
            primarySource: "test",
            corroboratingSource: nil,
            fiveHour: QuotaMetric(name: "5h", usedPercent: 0, remainingPercent: 1, resetAt: nextWindowNow.addingTimeInterval(window - 60), detail: nil),
            weekly: nil,
            extras: [],
            rawWindowKey: "test|K2",
            message: nil
        )
        require(AutoWarmDecision.window(flow, now: nextWindowNow) == .warm, "Auto-warm flow: the next window after the reset warms")

        // Both stages together: the gate short-circuits before the window.
        require(
            AutoWarmDecision.evaluate(gate: AutoWarmDecision.Gate(
                isAutoWarmEnabled: true, globalPassive: true, isWarming: false,
                authStatus: .available, rateLimitGuard: true, backoffUntil: nil
            ), window: freshWindow, now: now) == .skip(.paused),
            "Auto-warm evaluate: a paused app skips even a perfect window"
        )
        var staleWindow = freshWindow
        staleWindow.snapshot = snapshot(fetchedAgo: 6 * 60)
        require(
            AutoWarmDecision.evaluate(gate: openGate, window: staleWindow, now: now) == .skip(.snapshotNotFresh(.stale)),
            "Auto-warm evaluate: an open gate still needs a fresh snapshot"
        )
        require(AutoWarmDecision.evaluate(gate: openGate, window: freshWindow, now: now) == .warm, "Auto-warm evaluate: all rules pass")

        // Morning pre-warm runs once per calendar day.
        let morningAt = now
        let morningRun = MorningWarmupPolicy.decision(
            now: morningAt.addingTimeInterval(30), scheduledAt: morningAt, dayKey: "2026-6-1",
            lastSuccessfulDay: "2026-5-31", liveWindowActive: false, sourceFresh: true, windowDuration: window
        )
        require(morningRun.shouldRun && !morningRun.caughtUp, "Morning pre-warm: runs on time once a new day starts")
        let morningRepeat = MorningWarmupPolicy.decision(
            now: morningAt.addingTimeInterval(60), scheduledAt: morningAt, dayKey: "2026-6-1",
            lastSuccessfulDay: "2026-6-1", liveWindowActive: false, sourceFresh: true, windowDuration: window
        )
        guard case .skip(let repeatReason) = morningRepeat else { fatalError("Morning pre-warm: must not run twice on the same day") }
        require(repeatReason == .alreadySucceeded, "Morning pre-warm: a second run the same day is skipped as already succeeded")
        let morningExpiredToken = MorningWarmupPolicy.decision(
            now: morningAt.addingTimeInterval(30), scheduledAt: morningAt, dayKey: "2026-6-1",
            lastSuccessfulDay: "2026-5-31", liveWindowActive: false, sourceFresh: false,
            expiredCredentialWindowEnded: true, windowDuration: window
        )
        require(
            morningExpiredToken.shouldRun,
            "Morning pre-warm: an overnight Claude token expiry with an ended last window still warms"
        )
        let morningUnavailable = MorningWarmupPolicy.decision(
            now: morningAt.addingTimeInterval(30), scheduledAt: morningAt, dayKey: "2026-6-1",
            lastSuccessfulDay: "2026-5-31", liveWindowActive: false, sourceFresh: false, windowDuration: window
        )
        guard case .skip(.quotaSourceUnavailable) = morningUnavailable else {
            fatalError("Morning pre-warm: an unavailable source without an ended last window must still skip")
        }
        let morningExpiredRepeat = MorningWarmupPolicy.decision(
            now: morningAt.addingTimeInterval(60), scheduledAt: morningAt, dayKey: "2026-6-1",
            lastSuccessfulDay: "2026-6-1", liveWindowActive: false, sourceFresh: false,
            expiredCredentialWindowEnded: true, windowDuration: window
        )
        require(!morningExpiredRepeat.shouldRun, "Morning pre-warm: the expired-token path still runs once per day")

        // Expired Claude token: the CLI's local `/usage` refreshes it without a
        // model call. Throttled, and guarded so an older CLI can't spend quota.
        let refreshInterval = CLITokenRefreshPolicy.minimumInterval
        require(
            CLITokenRefreshPolicy.shouldAttempt(awaitingCLITokenRefresh: true, lastAttemptAt: nil, now: now),
            "CLI token refresh: an expired token with no prior attempt refreshes"
        )
        require(
            !CLITokenRefreshPolicy.shouldAttempt(awaitingCLITokenRefresh: false, lastAttemptAt: nil, now: now),
            "CLI token refresh: a valid token never spawns the CLI"
        )
        require(
            !CLITokenRefreshPolicy.shouldAttempt(awaitingCLITokenRefresh: true, lastAttemptAt: now.addingTimeInterval(-refreshInterval + 1), now: now),
            "CLI token refresh: throttled inside the interval"
        )
        require(
            CLITokenRefreshPolicy.shouldAttempt(awaitingCLITokenRefresh: true, lastAttemptAt: now.addingTimeInterval(-refreshInterval), now: now),
            "CLI token refresh: retries once the interval passed"
        )
        let refreshCommand = ToolID.claudeTokenRefreshCommand
        require(refreshCommand.hasSuffix("-p '/usage'"), "CLI token refresh: runs the local /usage command")
        require(
            refreshCommand.contains("--model \(ToolID.claudeTokenRefreshModel) "),
            "CLI token refresh: an invalid model guards CLIs that would send /usage to the model"
        )
        require(
            AutoWarmSkipReason.morning(.alreadySucceeded).label == "morning pre-warm: alreadySucceeded",
            "Morning pre-warm: the skip reason surfaces through the auto-warm reason"
        )
        require(
            AutoWarmSkipReason.windowInUse(remaining: 0.42).label == "window in use (42% left)",
            "Auto-warm reason label: shows how much of the window is left"
        )

        // AppState must decide through AutoWarmDecision, not a parallel copy of the rules.
        require(
            appStateSource.contains("AutoWarmDecision.window(")
                && appStateSource.contains("AutoWarmDecision.gate(")
                && !appStateSource.contains("canAttemptManagedWarmup")
                && !appStateSource.contains("AutoWarmDedup.shouldWarm("),
            "AppState must route every auto-warm decision through AutoWarmDecision"
        )
    }

    /// Antigravity `RetrieveUserQuotaSummary`, shape measured on 2.38.0
    /// (2026-12-07). Groups are limited separately; the Gemini group is primary.
    private static func testAntigravityQuotaSummary() {
        let now = ISO8601DateFormatter().date(from: "2026-12-07T12:12:00Z")!
        let json = """
        {"response":{"groups":[
          {"displayName":"Claude and GPT models","description":"Models within this group: Claude Opus 5.5, Claude Sonnet 5.5",
           "buckets":[{"bucketId":"3p-weekly","window":"weekly","remainingFraction":1},
                      {"bucketId":"3p-5h","window":"5h","remainingFraction":1}]},
          {"displayName":"Gemini Models","description":"Models within this group: Gemini 4 Neon, Gemini 4 Carbon, Gemini 4 Hydrogen",
           "buckets":[{"bucketId":"gemini-weekly","window":"weekly","remainingFraction":0.89996666,"resetTime":"2026-12-14T11:41:16Z"},
                      {"bucketId":"gemini-5h","window":"5h","remainingFraction":0.64385074,"resetTime":"2026-12-07T16:41:16Z"}]},
          {"displayName":"Spent group","buckets":[{"bucketId":"x-5h","window":"5h","resetTime":"2026-12-07T13:00:00Z"}]}
        ]}}
        """
        let payload = try! JSONSerialization.jsonObject(with: Data(json.utf8))
        let snapshot = QuotaProvider.antigravitySnapshot(payload: payload, source: "Antigravity quota", now: now)
        require(snapshot.tool == .antigravity, "Antigravity snapshot should carry its tool")
        require(snapshot.groups.map(\.id) == ["gemini", "3p", "x"], "Antigravity primary (Gemini) group should come first, then provider order")
        require(snapshot.groups.first?.isPrimary == true && snapshot.groups.filter(\.isPrimary).count == 1, "Exactly one Antigravity group is primary")
        requireClose(snapshot.fiveHour?.remainingFraction, 0.64385074, "Antigravity 5h should be the Gemini group's")
        requireClose(snapshot.weekly?.remainingFraction, 0.89996666, "Antigravity weekly should be the Gemini group's")
        require(snapshot.fiveHour?.isIdle == false, "A Gemini 5h bucket with a reset is a running window")
        require(snapshot.rawWindowKey == "Antigravity quota|2026-12-07T16:41:16Z", "Antigravity window key should use the primary 5h reset")
        require(snapshot.groups.first?.models == ["Gemini 4 Neon", "Gemini 4 Carbon", "Gemini 4 Hydrogen"], "Antigravity group models come from the description")
        let thirdParty = snapshot.groups[1]
        require(thirdParty.fiveHour?.isIdle == true && thirdParty.weekly?.isIdle == true, "An untouched Antigravity group is idle")
        require(thirdParty.fiveHour?.resetAt == now.addingTimeInterval(ToolID.antigravity.windowDuration), "An idle Antigravity 5h window gets a projected reset")
        require(thirdParty.weekly?.resetAt == nil, "An idle Antigravity weekly window has no reset")
        requireClose(snapshot.groups[2].fiveHour?.remainingFraction, 0, "proto3 omits a zero remainingFraction: the bucket is fully used")
        require(snapshot.groups[2].fiveHour?.isIdle == false, "A fully used bucket is not idle")

        // Gemini group untouched: idle primary keys on a stable marker.
        let idleJSON = """
        {"response":{"groups":[{"displayName":"Gemini Models","buckets":[
          {"bucketId":"gemini-weekly","window":"weekly","remainingFraction":1},
          {"bucketId":"gemini-5h","window":"5h","remainingFraction":1}]}]}}
        """
        let idle = QuotaProvider.antigravitySnapshot(payload: try! JSONSerialization.jsonObject(with: Data(idleJSON.utf8)), source: "Antigravity quota", now: now)
        require(idle.rawWindowKey == "Antigravity quota|idle", "An idle Antigravity primary window keys on 'idle'")
        require(idle.fiveHour?.isIdleFiveHourWindow == true, "An idle Antigravity 5h window must not confirm a warm-up")
        require(idle.canAutoWarm(now: now, windowDuration: ToolID.antigravity.windowDuration), "An idle Antigravity window is claimable by auto-warm")

        let empty = QuotaProvider.antigravitySnapshot(payload: ["response": [:]], source: "Antigravity quota", now: now)
        require(empty.fiveHour == nil && empty.weekly == nil && empty.groups.isEmpty, "An Antigravity payload without groups yields no metrics")
        require(QuotaProvider.antigravityGroupModels(nil).isEmpty, "No description, no model list")

        // CLI `antigravity usage --json` fallback shape: `command.data.groups[]`
        // with snake_case fields and Unix epoch 0 for an idle bucket's reset_time.
        let cliJSON = """
        {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
          {"name":"Gemini Models","description":"Models within this group: Gemini 4 Neon, Gemini 4 Carbon",
           "buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.3458,"reset_time":"2026-12-14T11:41:16Z"},
                      {"id":"gemini-5h","window":"5h","remaining_fraction":0.9498,"reset_time":"2026-12-11T01:45:42Z"}]},
          {"name":"Claude and GPT models","description":"Models within this group: Claude Opus 5.5, Claude Sonnet 5.5",
           "buckets":[{"id":"3p-weekly","window":"weekly","remaining_fraction":0.6783,"reset_time":"2026-12-14T12:48:34Z"},
                      {"id":"3p-5h","window":"5h","remaining_fraction":1,"reset_time":"1970-01-01T00:00:00Z"}]}
        ]}}}
        """
        let cliPayload = try! AntigravityLocalServer.parseCLIQuotaOutput(exitCode: 0, stdout: Data(cliJSON.utf8), stderr: Data())
        let cliSnapshot = QuotaProvider.antigravitySnapshot(payload: cliPayload, source: "Antigravity quota", now: now)
        require(cliSnapshot.groups.map(\.id) == ["gemini", "3p"], "CLI usage --json should parse group ids in primary-first order")
        requireClose(cliSnapshot.fiveHour?.remainingFraction, 0.9498, "CLI usage --json should parse remaining_fraction for 5h")
        requireClose(cliSnapshot.weekly?.remainingFraction, 0.3458, "CLI usage --json should parse remaining_fraction for weekly")
        require(cliSnapshot.fiveHour?.isIdle == false, "CLI active 5h bucket is not idle")
        require(cliSnapshot.rawWindowKey == "Antigravity quota|2026-12-11T01:45:42Z", "CLI usage --json window key uses reset_time")
        let cliThirdParty = cliSnapshot.groups[1]
        require(cliThirdParty.fiveHour?.isIdle == true, "CLI epoch-0 reset_time (1970-01-01T00:00:00Z) with 100% left is treated as idle")
        require(cliThirdParty.fiveHour?.resetAt == now.addingTimeInterval(ToolID.antigravity.windowDuration), "CLI idle 5h bucket gets a projected reset")
        require(cliThirdParty.weekly?.isIdle == false, "CLI active weekly bucket is not idle")
    }

    private static func testAntigravityDiscoveryAndRunState() {
        let file = #"{"pid":85755,"httpsPort":62057,"httpPort":62058,"lsVersion":"2.38.0","csrfToken":"0b9c2c1e-1111-4222-8333-444455556666"}"#
        let endpoint = AntigravityLocalServer.parseDiscovery(Data(file.utf8))
        require(endpoint?.httpPort == 62058 && endpoint?.pid == 85755 && endpoint?.version == "2.38.0", "Antigravity discovery file should give the HTTP port")
        require(AntigravityLocalServer.parseDiscovery(Data(#"{"httpPort":62058}"#.utf8)) == nil, "A discovery file without a CSRF token is unusable")
        require(AntigravityLocalServer.parseDiscovery(Data(#"{"httpPort":0,"csrfToken":"a"}"#.utf8)) == nil, "A discovery file with port 0 is unusable")
        require(AntigravityLocalServer.parseDiscovery(Data(#"{"httpPort":1,"csrfToken":"a b\n"}"#.utf8)) == nil, "A CSRF token with header-breaking characters is rejected")
        require(AntigravityLocalServer.runState(["state": ["runState": "RUN_STATE_IDLE"]]) == "RUN_STATE_IDLE", "GetConversation returns the conversation unwrapped")
        require(AntigravityLocalServer.runState(["conversation": ["state": ["runState": "RUN_STATE_RUNNING"]]]) == "RUN_STATE_RUNNING", "A wrapped conversation also parses")
        require(ToolID.antigravity.cliName == nil && !ToolID.antigravity.isCLI && ToolID.antigravity.isOptional, "Antigravity is an optional app, not a CLI")
        require(!ToolID.antigravity.supportsMultipleAccounts && ProviderID.default(.antigravity).cliEnvironment.isEmpty, "Antigravity has one account and no CLI environment")
        require(repoCatalog(.antigravity).warmup.models.allSatisfy { $0.hasPrefix("gemini-4-") && $0.hasSuffix("-low") }, "Antigravity warm-ups use a low-effort Gemini-group model (flash_lite opens no window)")

        // CLI discovery & output parsing tests.
        let tmpHome = FileManager.default.temporaryDirectory.appendingPathComponent("qw-agy-cli-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpHome) }
        #if arch(arm64)
        let archName = "darwin-arm64"
        #else
        let archName = "darwin-x64"
        #endif
        let t3ArchDir = tmpHome.appendingPathComponent(".t3/tools/antigravity-acp/\(archName)", isDirectory: true)
        let t3Bin = t3ArchDir.appendingPathComponent("versions/rel123/antigravity")
        try! FileManager.default.createDirectory(at: t3Bin.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data("#!/bin/sh\nexit 0\n".utf8).write(to: t3Bin)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: t3Bin.path)
        try! Data(#"{"releaseId":"rel123"}"#.utf8).write(to: t3ArchDir.appendingPathComponent("active.json"))

        let resolvedT3 = AntigravityLocalServer.resolveCLI(homeDirectory: tmpHome, environment: ["PATH": ""], systemBinDirectories: [])
        require(resolvedT3?.path == t3Bin.path, "resolveCLI should discover T3 Code's bundled antigravity binary via active.json")

        let fakeBinDir = tmpHome.appendingPathComponent("fake-bin", isDirectory: true)
        let fakeAgy = fakeBinDir.appendingPathComponent("agy")
        try! FileManager.default.createDirectory(at: fakeBinDir, withIntermediateDirectories: true)
        try! Data("#!/bin/sh\nexit 0\n".utf8).write(to: fakeAgy)
        try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeAgy.path)

        let resolvedPath = AntigravityLocalServer.resolveCLI(homeDirectory: tmpHome, environment: ["PATH": fakeBinDir.path])
        require(resolvedPath?.path == fakeAgy.path, "resolveCLI should prefer agy on PATH over bundled binaries")

        do {
            _ = try AntigravityLocalServer.parseCLIQuotaOutput(exitCode: 1, stdout: Data(), stderr: Data("Error: user not signed in".utf8))
            require(false, "CLI auth error must throw")
        } catch QuotaProviderError.authFailure {
            // expected
        } catch {
            require(false, "Expected authFailure for CLI sign-in error, got \(error)")
        }

        do {
            _ = try AntigravityLocalServer.parseCLIQuotaOutput(exitCode: 1, stdout: Data(), stderr: Data("HTTP 429 rate limit exceeded".utf8))
            require(false, "CLI rate limit must throw")
        } catch QuotaProviderError.rateLimited {
            // expected
        } catch {
            require(false, "Expected rateLimited for CLI 429 error, got \(error)")
        }

        // CLI warm-up output parsing tests.
        let warmupOK = #"{"conversation_id":"abc-123","status":"SUCCESS","response":"Hi!"}"#
        let parsedCID = try! AntigravityLocalServer.parseCLIWarmupOutput(
            model: "gemini-4-hydrogen-low",
            exitCode: 0,
            stdout: Data(warmupOK.utf8),
            stderr: Data()
        )
        require(parsedCID == "abc-123", "CLI warm-up parser should extract conversation_id for cleanup")

        let invalidModelJSON = #"{"conversation_id":"","status":"ERROR","error":"invalid model selection: model foo is not recognized as a known model"}"#
        do {
            _ = try AntigravityLocalServer.parseCLIWarmupOutput(
                model: "foo",
                exitCode: 1,
                stdout: Data(invalidModelJSON.utf8),
                stderr: Data()
            )
            require(false, "CLI invalid model warm-up must throw")
        } catch WarmupError.invalidModel(let rejected, _) {
            require(rejected == "foo", "CLI invalid model error should carry the rejected model id")
        } catch {
            require(false, "Expected WarmupError.invalidModel, got \(error)")
        }

        do {
            _ = try AntigravityLocalServer.parseCLIWarmupOutput(
                model: "gemini-4-hydrogen-low",
                exitCode: 1,
                stdout: Data(),
                stderr: Data("Error: user not authenticated".utf8)
            )
            require(false, "CLI unauthenticated warm-up must throw")
        } catch WarmupError.authenticationRequired {
            // expected
        } catch {
            require(false, "Expected WarmupError.authenticationRequired, got \(error)")
        }
    }

    private static func testAntigravityQuotaForceRefresh() async {
        let endpoint = AntigravityEndpoint(pid: 42, httpPort: 55317, csrfToken: "token", version: "2.43.1")
        var bodies: [[String: Any]] = []
        let fresh = try? await AntigravityLocalServer.fetchQuotaSummary(from: endpoint) { _, path, body in
            require(path == AntigravityLocalServer.quotaPath, "Antigravity quota request should target RetrieveUserQuotaSummary")
            bodies.append(body)
            return ["response": ["groups": []]]
        }
        require(fresh != nil && bodies.count == 1, "Antigravity quota fetch should succeed in one call")
        require((bodies.first?["forceRefresh"] as? Bool) == true, "Antigravity quota fetch must send forceRefresh=true to bypass stale language-server cache")

        var fallbackBodies: [[String: Any]] = []
        let fallback = try? await AntigravityLocalServer.fetchQuotaSummary(from: endpoint) { _, _, body in
            fallbackBodies.append(body)
            if fallbackBodies.count == 1 {
                throw AntigravityLocalServer.AntigravityRequestError(code: "invalid_argument", message: "unknown field forceRefresh")
            }
            return ["response": ["groups": []]]
        }
        require(fallback != nil && fallbackBodies.count == 2, "Antigravity quota fetch should fall back to empty body on invalid_argument")
        require(fallbackBodies[1].isEmpty, "Fallback quota request body should be empty")

        var errorAttempts = 0
        do {
            _ = try await AntigravityLocalServer.fetchQuotaSummary(from: endpoint) { _, _, _ in
                errorAttempts += 1
                throw QuotaProviderError.appNotRunning(AntigravityLocalServer.notRunningMessage)
            }
            require(false, "appNotRunning must propagate without retrying")
        } catch QuotaProviderError.appNotRunning {
            require(errorAttempts == 1, "Non-invalid_argument errors must not retry with empty body")
        } catch {
            require(false, "Unexpected error \(error)")
        }
    }

    private static func testAntigravityWarmupModelFallback() async {
        let models = ["gemini-4-hydrogen-low", "gemini-4-neon-low"]
        var tried: [String] = []
        let result = try? await WarmupRunner.runCatalogWarmup(store: isolatedCatalogStore(.antigravity, catalog(.antigravity, revision: 2, warmupModels: models))) { model in
            tried.append(model)
            if model == "gemini-4-hydrogen-low" { throw WarmupError.invalidModel(model, "unknown model") }
            return WarmupResult(date: Date(), command: model, output: "ok")
        }
        require(result?.command == "gemini-4-neon-low" && tried == ["gemini-4-hydrogen-low", "gemini-4-neon-low"], "A rejected Antigravity model moves on to the next")

        tried = []
        do {
            _ = try await WarmupRunner.runCatalogWarmup(store: isolatedCatalogStore(.antigravity, catalog(.antigravity, revision: 2, warmupModels: models))) { model in
                tried.append(model)
                throw WarmupError.appNotRunning("Antigravity")
            }
            require(false, "An Antigravity warm-up with the app closed must fail")
        } catch WarmupError.appNotRunning {
            require(tried == ["gemini-4-hydrogen-low"], "Only a model rejection tries the next Antigravity model")
        } catch {
            require(false, "Unexpected Antigravity warm-up error \(error)")
        }
    }

    private static func require(_ condition: Bool, _ message: String) {
        guard condition else {
            fatalError(message)
        }
    }

    private static func requireClose(_ actual: Double?, _ expected: Double, _ message: String) {
        guard let actual, abs(actual - expected) < 0.0001 else {
            fatalError("\(message): expected \(expected), got \(String(describing: actual))")
        }
    }

    private static func testLocalClaudeTokenUsage() {
        let provider = LocalUsageProvider(calendar: utcCalendar)
        let now = isoDate("2026-06-15T12:00:00Z")
        let root = temporaryDirectory("claude-local-usage")
        defer { try? FileManager.default.removeItem(at: root) }

        let project = root.appendingPathComponent("project-a")
        createDirectory(project)
        writeJSONL([
            #"{"timestamp":"2026-06-15T10:00:00Z","message":{"id":"msg_today","model":"claude-sonnet-4-20250514","usage":{"input_tokens":1000,"cache_creation_input_tokens":2000,"cache_read_input_tokens":3000,"output_tokens":4000}}}"#,
            #"{"timestamp":"2026-06-15T10:00:01Z","message":{"id":"msg_today","model":"claude-sonnet-4-20250514","usage":{"input_tokens":1000,"cache_creation_input_tokens":2000,"cache_read_input_tokens":3000,"output_tokens":4000}}}"#,
            #"{"timestamp":"2026-06-14T09:00:00Z","message":{"id":"msg_yesterday","model":"claude-haiku-4-5-20251001","usage":{"input_tokens":500,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":500}}}"#
        ], to: project.appendingPathComponent("session.jsonl"))

        let summary = provider.usage(for: .claude, baseURL: root, now: now)
        require(summary.today.totalTokens == 10_000, "Claude local usage should dedupe repeated message ids")
        require(summary.yesterday.totalTokens == 1_000, "Claude local usage should bucket yesterday")
        require(summary.last30Days.totalTokens == 11_000, "Claude local usage should aggregate the last 30 days")
        requireClose(summary.today.costUSD, 0.0714, "Claude local usage should price Sonnet input/cache/output tokens")
        requireClose(summary.yesterday.costUSD, 0.0030, "Claude local usage should price Haiku tokens")
        requireClose(summary.last30Days.costUSD, 0.0744, "Claude local usage should aggregate token cost")
    }

    private static func testLocalClaudeOpenUsageCostCompatibility() {
        let provider = LocalUsageProvider(calendar: utcCalendar)
        let now = isoDate("2026-06-15T12:00:00Z")
        let root = temporaryDirectory("claude-openusage-cost")
        defer { try? FileManager.default.removeItem(at: root) }

        let project = root.appendingPathComponent("project-a")
        createDirectory(project)
        writeJSONL([
            #"{"type":"assistant","data":{"message":{"timestamp":"2026-06-15T08:00:00Z","costUSD":0.42,"message":{"id":"nested_explicit","model":"claude-opus-4-5-20251101","usage":{"input_tokens":1,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":1}}}}}"#,
            #"{"timestamp":"2026-06-15T09:00:00Z","message":{"id":"modern_opus","model":"claude-opus-4-5-20251101","usage":{"input_tokens":1000,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":1000}}}"#,
            #"{"timestamp":"2026-06-15T10:00:00Z","message":{"id":"cache_breakdown","model":"claude-sonnet-4-20250514","usage":{"input_tokens":0,"cache_creation_input_tokens":300,"cache_creation":{"ephemeral_5m_input_tokens":100,"ephemeral_1h_input_tokens":200},"cache_read_input_tokens":0,"output_tokens":0}}}"#,
            #"{"timestamp":"2026-06-15T11:00:00Z","message":{"id":"fable","model":"claude-fable-5","usage":{"input_tokens":100,"cache_creation_input_tokens":100,"cache_read_input_tokens":100,"output_tokens":100}}}"#
        ], to: project.appendingPathComponent("session.jsonl"))

        let summary = provider.usage(for: .claude, baseURL: root, now: now)
        require(summary.today.totalTokens == 2_702, "Claude local usage should parse OpenUsage-compatible nested records")
        requireClose(summary.today.costUSD, 0.458925, "Claude local usage should apply distinct 5m/1h writes and current Fable rates")
    }

    private static func testCurrentClaudePricing() {
        let provider = LocalUsageProvider(calendar: utcCalendar)
        let now = isoDate("2026-06-15T12:00:00Z")
        let cases: [(String, Double)] = [
            ("claude-fable-5-1", 92.75),
            ("claude-mythos-5-1", 92.75),
            ("claude-mythos-5", 93.50),
            ("claude-opus-5", 46.75),
            ("claude-sonnet-5-5", 18.60),
            ("claude-opus-5-5", 37.20),
            ("claude-sonnet-5", 18.70),
            ("claude-haiku-4-5", 9.35),
            ("claude-haiku-5-5", 0.935)
        ]

        for (index, entry) in cases.enumerated() {
            let root = temporaryDirectory("claude-current-pricing-\(index)")
            defer { try? FileManager.default.removeItem(at: root) }
            createDirectory(root)
            writeJSONL([
                #"{"timestamp":"2026-06-15T10:00:00Z","message":{"id":"current_\#(index)","model":"\#(entry.0)","usage":{"input_tokens":1000000,"cache_creation":{"ephemeral_5m_input_tokens":1000000,"ephemeral_1h_input_tokens":1000000},"cache_read_input_tokens":1000000,"output_tokens":1000000}}}"#
            ], to: root.appendingPathComponent("session.jsonl"))
            let summary = provider.usage(for: .claude, baseURL: root, now: now)
            requireClose(summary.today.costUSD, entry.1, "Current Claude pricing for \(entry.0)")
        }
    }

    private static func repoCatalogPath(_ tool: ToolID) -> String {
        "Sources/QuotaWarmer/Resources/\(ModelCatalogStore.resourceName(for: tool)).json"
    }

    private static func repoCatalog(_ tool: ToolID) -> ModelCatalog {
        do {
            return try ModelCatalog.decode(Data(contentsOf: URL(fileURLWithPath: repoCatalogPath(tool))))
        } catch {
            fatalError("Repo \(tool) catalog must decode and validate: \(error)")
        }
    }

    /// A repo catalog as JSON, edited by `transform` (for invalid/newer copies).
    private static func catalogData(_ tool: ToolID, _ transform: (inout [String: Any]) -> Void) -> Data {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: repoCatalogPath(tool))),
              var object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            fatalError("Repo \(tool) catalog must be a JSON object")
        }
        transform(&object)
        guard let edited = try? JSONSerialization.data(withJSONObject: object) else {
            fatalError("Edited \(tool) catalog must serialize")
        }
        return edited
    }

    private static func catalog(_ tool: ToolID, revision: Int, warmupModels: [String]? = nil) -> ModelCatalog {
        let data = catalogData(tool) { object in
            object["revision"] = revision
            if let warmupModels { object["warmup"] = ["models": warmupModels] }
        }
        guard let catalog = try? ModelCatalog.decode(data) else {
            fatalError("Edited \(tool) catalog revision \(revision) must validate")
        }
        return catalog
    }

    private static func decodedCatalog(_ data: Data) -> ModelCatalog {
        do { return try ModelCatalog.decode(data) } catch { fatalError("Edited catalog must validate: \(error)") }
    }

    private static func isolatedCatalogStore(_ tool: ToolID, _ catalog: ModelCatalog, cacheURL: URL? = nil) -> ModelCatalogStore {
        let store = ModelCatalogStore(
            tool: tool,
            bundle: nil,
            cacheURL: cacheURL,
            remoteURL: URL(string: "https://example.invalid/\(tool.rawValue)-models.json")!,
            defaults: UserDefaults(suiteName: "quotawarmer-regression-\(UUID().uuidString)")!
        )
        store.remoteRefreshEnabled = false
        store.adopt(catalog, source: "test")
        return store
    }

    private static func testClaudeCatalogMatchingAndValidation() {
        let catalog = repoCatalog(.claude)
        let expectations: [(String, String?)] = [
            ("claude-opus-5-5", "opus-5-5"),
            ("claude-opus-5-5[1m]", "opus-5-5"),
            ("Claude Opus 5.5", "opus-5-5"),
            ("claude-sonnet-5-5", "sonnet-5-5"),
            ("claude-sonnet-5", "sonnet-5"),
            ("claude-opus-4-20250514", "opus-4"),
            ("claude-opus-4-1-20250805", "opus-4-1"),
            ("claude-opus-4-5@20251101", "opus-4-5"),
            ("anthropic.claude-haiku-4-5-20251001-v1:0", "haiku-4-5"),
            ("us.anthropic.claude-sonnet-4-5-20250929-v1:0", "sonnet-4-5"),
            ("claude-3-5-haiku-20241022", "haiku-3-5"),
            ("claude-3-haiku-20240307", "3-haiku"),
            // The CLI resolves the bare alias to Haiku 5.5 (measured 2026-10-30).
            ("haiku", "haiku-5-5"),
            ("claude-haiku-5-5", "haiku-5-5"),
            // Unknown future models must stay unpriced (and get reported), not
            // be priced as the nearest older family (opus-4 is 3x Opus 4.8).
            ("claude-opus-4-9", nil),
            ("claude-haiku-5", nil),
            ("<synthetic>", nil)
        ]
        for (raw, id) in expectations {
            require(catalog.model(for: raw)?.id == id, "Claude catalog should resolve \(raw) to \(id ?? "nil")")
        }
        for tool in ToolID.allCases {
            let repo = repoCatalog(tool)
            require(
                repo.warmup.models.first == tool.defaultWarmupModel
                    && repo.warmup.models.allSatisfy(ModelCatalog.isSafeWarmupModel),
                "\(tool) catalog warm-up list should start with the built-in default model"
            )
            if let cheapest = repo.warmup.cheapestModel {
                require(repo.models.contains { $0.id == cheapest }, "\(tool) catalog cheapestModel must name a catalog model")
            }
        }

        let rejected: [(String, (inout [String: Any]) -> Void)] = [
            ("shell metacharacters in a warm-up model", { $0["warmup"] = ["models": ["haiku; rm -rf ~"]] }),
            ("command substitution in a warm-up model", { $0["warmup"] = ["models": ["$(curl example.com)"]] }),
            ("quote in a warm-up model", { $0["warmup"] = ["models": ["haiku' -p 'x"]] }),
            ("empty warm-up list", { $0["warmup"] = ["models": [String]()] }),
            ("future schema", { $0["schemaVersion"] = 2 }),
            ("dangling alias", { $0["aliases"] = ["haiku": "haiku-9"] }),
            ("unresolvable unlabeled model", { $0["unlabeledModel"] = "gpt-99" }),
            ("bad long-context multiplier", { $0["longContext"] = ["inputTokensAbove": 272000, "inputMultiplier": 0, "outputMultiplier": 1.5] }),
            ("negative price", { object in
                var models = object["models"] as? [[String: Any]] ?? []
                models[0]["input"] = -1
                object["models"] = models
            })
        ]
        for tool in ToolID.allCases {
            for (label, transform) in rejected {
                require(
                    (try? ModelCatalog.decode(catalogData(tool, transform))) == nil,
                    "\(tool) catalog validation should reject \(label)"
                )
            }
        }
    }

    private static func testAntigravityCatalogMatching() {
        let catalog = repoCatalog(.antigravity)
        let expectations: [(String, String?)] = [
            // Ids as Antigravity records them (measured 2026-12-22).
            ("gemini-4-hydrogen", "gemini-4-hydrogen"),
            ("gemini-4-hydrogen-tiered-high", "gemini-4-hydrogen"),
            ("gemini-4-helium", "gemini-helium"),
            ("gemini-4-neon", "gemini-4-neon"),
            ("gemini-4-carbon-low", "gemini-4-carbon"),
            ("gemini-3.8-flash-n", "gemini-3.8-flash"),
            ("gemini-3.8-flash-tiered", "gemini-3.8-flash"),
            // A cheaper or pricier sibling must not borrow the Flash price.
            ("gemini-3.8-flash-lite", nil),
            ("gemini-5-xenon", nil)
        ]
        for (raw, id) in expectations {
            require(catalog.model(for: raw)?.id == id, "Antigravity catalog should resolve \(raw) to \(id ?? "nil")")
        }
        require(
            (try? ModelCatalog.decode(catalogData(.antigravity) { object in
                var models = object["models"] as? [[String: Any]] ?? []
                models[0]["longContext"] = ["inputTokensAbove": 0, "inputMultiplier": 2, "outputMultiplier": 2]
                object["models"] = models
            })) == nil,
            "A bad per-model long-context rule should be rejected"
        )
    }

    /// Conversation databases like Antigravity's: one still open (its rows live
    /// in the write-ahead log) and one closed (no `-wal` beside it).
    private static func testLocalAntigravityTokenUsage() {
        func varint(_ value: Int) -> [UInt8] {
            var value = value, out: [UInt8] = []
            while value > 127 { out.append(UInt8(value & 127) | 128); value >>= 7 }
            return out + [UInt8(value)]
        }
        func field(_ number: Int, _ value: Int) -> [UInt8] { varint(number << 3) + varint(value) }
        func field(_ number: Int, _ bytes: [UInt8]) -> [UInt8] { varint(number << 3 | 2) + varint(bytes.count) + bytes }
        func call(step: Int, model: String, id: String, input: Int, cacheRead: Int, output: Int) -> [UInt8] {
            let usage = field(1, 1533) + field(2, input) + field(3, output) + field(5, cacheRead) + field(7, Array(id.utf8))
            return field(2, varint(step)) + field(1, field(4, usage) + field(19, Array(model.utf8)))
        }
        func execute(_ db: OpaquePointer?, _ sql: String) {
            require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "Fixture SQL failed: \(sql)")
        }
        func hex(_ bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
        func makeDatabase(_ url: URL, steps: [(Int, String)], calls: [[UInt8]]) -> OpaquePointer? {
            createDirectory(url.deletingLastPathComponent())
            var db: OpaquePointer?
            require(sqlite3_open(url.path, &db) == SQLITE_OK, "Fixture database should open")
            execute(db, "PRAGMA journal_mode=WAL")
            execute(db, "CREATE TABLE steps (idx integer, metadata blob, PRIMARY KEY (idx))")
            execute(db, "CREATE TABLE gen_metadata (idx integer, data blob, size integer, PRIMARY KEY (idx))")
            for (index, date) in steps {
                let created = field(1, field(1, Int(isoDate(date).timeIntervalSince1970)))
                execute(db, "INSERT INTO steps VALUES (\(index), X'\(hex(created))')")
            }
            for (index, data) in calls.enumerated() {
                execute(db, "INSERT INTO gen_metadata VALUES (\(index), X'\(hex(data))', \(data.count))")
            }
            return db
        }

        let root = temporaryDirectory("antigravity-local-usage")
        defer { try? FileManager.default.removeItem(at: root) }
        let shared = call(step: 1, model: "gemini-4-hydrogen-tiered-high", id: "a", input: 1000, cacheRead: 2000, output: 100)
        let appURL = root.appendingPathComponent("antigravity/conversations/open.db")
        let open = makeDatabase(appURL, steps: [(1, "2026-12-22T10:00:00Z"), (3, "2026-12-21T10:00:00Z")], calls: [
            shared,
            call(step: 3, model: "gemini-3.1-pro-preview", id: "b", input: 100_000, cacheRead: 200_000, output: 1000)
        ])
        defer { sqlite3_close(open) }
        let closed = makeDatabase(
            root.appendingPathComponent("antigravity-cli/conversations/closed.db"),
            steps: [(1, "2026-12-22T10:00:00Z"), (2, "2026-12-22T11:00:00Z")],
            calls: [
                shared,
                call(step: 2, model: "claude-sonnet-5-5", id: "c", input: 1_000_000, cacheRead: 0, output: 0)
            ]
        )
        sqlite3_close(closed)
        require(FileManager.default.fileExists(atPath: appURL.path + "-wal"), "The open fixture should keep its rows in the WAL")

        let provider = LocalUsageProvider(calendar: utcCalendar)
        let now = isoDate("2026-12-22T12:00:00Z")
        let summary = provider.usage(for: .antigravity, baseURL: root, now: now)
        require(summary.today.totalTokens == 1_003_100, "Antigravity usage should read app and CLI databases and count a forked call once")
        let sonnet = repoCatalog(.claude).model(for: "claude-sonnet-5-5")!.input
        requireClose(summary.today.costUSD, 0.0024 + sonnet, "Antigravity should price Gemini input/cache/output, and Claude models from Claude's catalog")
        requireClose(summary.yesterday.costUSD, 0.498, "Gemini 3.1 Pro prompts over 200K should use the long-prompt rates")
        require(summary.hourly.count == 3, "Antigravity calls should reach the hourly History buckets")

        // New rows in the WAL are picked up; an unknown model stays unpriced.
        let unknown = call(step: 1, model: "gemini-5-xenon", id: "d", input: 50, cacheRead: 0, output: 50)
        execute(open, "INSERT INTO gen_metadata VALUES (2, X'\(hex(unknown))', \(unknown.count))")
        let updated = provider.usage(for: .antigravity, baseURL: root, now: now)
        require(updated.today.totalTokens == 1_003_200, "An appended Antigravity call should be read on the next scan")
        require(updated.today.costUSD == nil && updated.today.partialCostUSD != nil, "An unknown Antigravity model leaves only a partial cost")
    }

    private static func testCodexCatalogMatching() {
        let catalog = repoCatalog(.codex)
        let expectations: [(String, String?)] = [
            ("gpt-5.6-luna", "gpt-5.6-luna"),
            ("gpt-6-sol-2026-09-22", "gpt-6-sol"),
            ("gpt-6.1-sol", "gpt-6.1-sol"),
            ("openai/gpt-5.5", "gpt-5.5"),
            ("gpt-5.6", "gpt-5.6-sol"),
            ("codex-auto-review", "gpt-5.6-sol"),
            ("codex-auto-review-high", "gpt-5.6-sol"),
            ("gpt-5-codex", "gpt-5.3-codex"),
            ("gpt-5.1-codex-max", "gpt-5.1-codex"),
            ("gpt-5-mini", "gpt-5-mini"),
            ("gpt-5", "gpt-5"),
            // Exact-matched families do not absorb unknown variants.
            ("gpt-5.5-2026-01-01", nil),
            ("future-unpriced-model", nil)
        ]
        for (raw, id) in expectations {
            require(catalog.model(for: raw)?.id == id, "Codex catalog should resolve \(raw) to \(id ?? "nil")")
        }
        require(catalog.model(for: catalog.unlabeledModel)?.id == "gpt-5.6-sol", "Unlabeled Codex records should price as Sol")
        require(catalog.longContext?.inputTokensAbove == 272_000, "Codex catalog should carry the 272K long-context threshold")
        require(
            ToolID.codex.warmupCommand(model: "gpt-6-luna").contains("--model gpt-6-luna")
                && ToolID.codex.legacyWarmupCommand(model: "gpt-6-luna") == nil,
            "Codex warm-up command should take the catalog model and has no legacy fallback"
        )
    }

    private static func testCatalogRevisionsAndUnpricedModels() {
        let store = isolatedCatalogStore(.claude, catalog(.claude, revision: 3))
        require(!store.adopt(catalog(.claude, revision: 2), source: "remote"), "An older catalog revision must not replace a newer one")
        require(store.adopt(catalog(.claude, revision: 4), source: "remote"), "A newer catalog revision should be adopted")
        require(store.catalog?.revision == 4, "Store should expose the adopted revision")

        let cacheRoot = temporaryDirectory("codex-catalog-cache")
        defer { try? FileManager.default.removeItem(at: cacheRoot) }
        createDirectory(cacheRoot)
        let cacheURL = cacheRoot.appendingPathComponent("codex-models.json")
        do {
            try catalogData(.codex) { $0["revision"] = 7 }.write(to: cacheURL)
        } catch {
            fatalError("Could not write catalog cache fixture: \(error)")
        }
        let cachedStore = ModelCatalogStore(
            tool: .codex,
            bundle: nil,
            cacheURL: cacheURL,
            remoteURL: URL(string: "https://example.invalid/codex-models.json")!,
            defaults: UserDefaults(suiteName: "quotawarmer-regression-\(UUID().uuidString)")!
        )
        require(cachedStore.catalog?.revision == 7, "A previously fetched catalog should load from the on-disk cache")

        // A model the catalog cannot price leaves the cost unavailable rather
        // than guessing, while the tokens still count.
        let provider = LocalUsageProvider(
            calendar: utcCalendar,
            claudeCatalog: isolatedCatalogStore(.claude, repoCatalog(.claude)),
            codexCatalog: isolatedCatalogStore(.codex, repoCatalog(.codex))
        )
        let root = temporaryDirectory("claude-unpriced-model")
        defer { try? FileManager.default.removeItem(at: root) }
        createDirectory(root)
        writeJSONL([
            #"{"timestamp":"2026-06-15T10:00:00Z","message":{"id":"future","model":"claude-opus-4-9","usage":{"input_tokens":100,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":100}}}"#
        ], to: root.appendingPathComponent("session.jsonl"))
        let summary = provider.usage(for: .claude, baseURL: root, now: isoDate("2026-06-15T12:00:00Z"))
        require(summary.today.totalTokens == 200, "Unpriced Claude model tokens should still be counted")
        require(summary.today.costUSD == nil, "Unpriced Claude model should report cost as unavailable")
        require(summary.today.partialCostUSD == nil, "A day with nothing priced has no partial cost")

        // A price edit in a newer catalog revision reprices without a release.
        let repriced = LocalUsageProvider(
            calendar: utcCalendar,
            codexCatalog: isolatedCatalogStore(.codex, decodedCatalog(catalogData(.codex) { object in
                object["revision"] = 2
                var models = object["models"] as? [[String: Any]] ?? []
                if let index = models.firstIndex(where: { $0["id"] as? String == "gpt-5.6-luna" }) {
                    models[index]["input"] = 1
                    models[index]["output"] = 1
                }
                object["models"] = models
            }))
        )
        let codexRoot = temporaryDirectory("codex-repriced")
        defer { try? FileManager.default.removeItem(at: codexRoot) }
        createDirectory(codexRoot)
        writeJSONL([
            #"{"timestamp":"2026-06-15T08:00:00Z","payload":{"type":"session_meta","model":"gpt-5.6-luna"}}"#,
            #"{"timestamp":"2026-06-15T08:01:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":200000,"cached_input_tokens":0,"output_tokens":200000,"total_tokens":400000}}}}"#
        ], to: codexRoot.appendingPathComponent("session.jsonl"))
        requireClose(
            repriced.usage(for: .codex, baseURL: codexRoot, now: isoDate("2026-06-15T12:00:00Z")).today.costUSD,
            0.4,
            "Codex cost should follow the active catalog's prices"
        )
    }

    private static func testCatalogWarmupModelFallback() async {
        let claudeRejection = """
        "claude-haiku-9-9" isn't described by this version's model catalog; update Claude Code, or map it with behavesAs on a modelPicker row.
        [claude-code:unrecognized_model] {"model":"claude-haiku-9-9","query_source":"sdk"}
        There's an issue with the selected model (claude-haiku-9-9). It may not exist or you may not have access to it. Run --model to pick a different model.
        """
        let codexRejection = """
        warning: Model metadata for `gpt-nonexistent-9` not found. Defaulting to fallback metadata; this can degrade performance and cause issues.
        ERROR: {"type":"error","status":400,"error":{"type":"invalid_request_error","message":"The 'gpt-nonexistent-9' model is not supported when using Codex with a ChatGPT account."}}
        """
        require(
            WarmupRunner.isInvalidModelFailure(claudeRejection) && WarmupRunner.isInvalidModelFailure(codexRejection),
            "Claude and Codex model rejections should be recognized"
        )
        require(
            !WarmupRunner.isInvalidModelFailure(#""claude-haiku-5" isn't described by this version's model catalog; update Claude Code"#)
                && !WarmupRunner.isInvalidModelFailure("warning: Model metadata for `gpt-6.2-luna` not found. Defaulting to fallback metadata")
                && !WarmupRunner.isInvalidModelFailure("error: unknown option '--safe-mode'"),
            "A newer-than-CLI model warning or an unknown flag is not a rejected model"
        )
        require(
            WarmupRunner.modelArgument(in: ToolID.claude.warmupCommand(model: "claude-haiku-4-5")) == "claude-haiku-4-5"
                && WarmupRunner.modelArgument(in: ToolID.codex.warmupCommand(model: "gpt-6-luna")) == "gpt-6-luna",
            "Warm-up commands should carry the catalog model as their --model argument"
        )

        func succeed(_ tool: ToolID, _ model: String) -> WarmupResult {
            WarmupResult(date: Date(), command: tool.warmupCommand(model: model), output: "Hello!")
        }

        for tool in ToolID.allCases {
            let fallback = tool.defaultWarmupModel
            // A retired first model moves on to the next and is remembered.
            let store = isolatedCatalogStore(tool, catalog(tool, revision: 2, warmupModels: ["retired-model", fallback]))
            var tried: [String] = []
            do {
                let result = try await WarmupRunner.runCatalogWarmup(store: store) { model in
                    tried.append(model)
                    if model == "retired-model" { throw WarmupError.invalidModel(model, "gone") }
                    return succeed(tool, model)
                }
                require(result.command.contains("--model \(fallback)"), "\(tool) warm-up should succeed on the next catalog model")
            } catch {
                fatalError("\(tool) warm-up should fall through a rejected model: \(error)")
            }
            require(tried == ["retired-model", fallback], "\(tool) warm-up models should be tried in catalog order")
            require(store.warmupModels.first == fallback, "\(tool): the model that worked should be tried first next time")
            store.adopt(catalog(tool, revision: 3, warmupModels: ["retired-model", fallback]), source: "remote")
            require(
                store.warmupModels.first == "retired-model",
                "\(tool): a new catalog revision should reset the remembered model to the catalog's order"
            )

            // Any other failure must not spend a second request on another model.
            let failingStore = isolatedCatalogStore(tool, catalog(tool, revision: 2, warmupModels: [fallback, "second-model"]))
            tried = []
            do {
                _ = try await WarmupRunner.runCatalogWarmup(store: failingStore) { model in
                    tried.append(model)
                    throw WarmupError.exitCode(1, "API Error: 529 overloaded")
                }
                fatalError("A non-model warm-up failure should be thrown")
            } catch WarmupError.exitCode {
                require(tried == [fallback], "\(tool): only a rejected model may try the next warm-up model")
            } catch {
                fatalError("Unexpected warm-up error: \(error)")
            }

            // Every model rejected: a clear error naming what was tried.
            do {
                _ = try await WarmupRunner.runCatalogWarmup(store: failingStore) { model in
                    throw WarmupError.invalidModel(model, "gone")
                }
                fatalError("All-rejected warm-up models should throw")
            } catch WarmupError.noValidModel(let models) {
                require(models == [fallback, "second-model"], "\(tool): noValidModel should list every tried model")
            } catch {
                fatalError("Unexpected warm-up error: \(error)")
            }
        }
    }

    private static func testLocalCodexTokenUsage() {
        let provider = LocalUsageProvider(calendar: utcCalendar)
        let now = isoDate("2026-06-15T12:00:00Z")
        let root = temporaryDirectory("codex-local-usage")
        defer { try? FileManager.default.removeItem(at: root) }

        createDirectory(root)
        writeJSONL([
            #"{"timestamp":"2026-06-15T08:00:00Z","payload":{"type":"session_meta","model":"gpt-5.5"}}"#,
            #"{"timestamp":"2026-06-15T10:00:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000,"cached_input_tokens":200,"output_tokens":300,"total_tokens":1300},"total_token_usage":{"input_tokens":100000,"cached_input_tokens":20000,"output_tokens":30000,"total_tokens":130000}}}}"#,
            #"{"timestamp":"2026-06-14T09:00:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":500,"cached_input_tokens":100,"output_tokens":50,"total_tokens":550},"total_token_usage":{"input_tokens":110000,"cached_input_tokens":21000,"output_tokens":31000,"total_tokens":141000}}}}"#,
            #"{"timestamp":"2026-06-15T11:00:00Z","payload":{"type":"session_meta","model":"future-unpriced-model"}}"#,
            #"{"timestamp":"2026-06-15T11:05:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":100,"cached_input_tokens":50,"output_tokens":10,"total_tokens":110}}}}"#
        ], to: root.appendingPathComponent("session.jsonl"))

        let summary = provider.usage(for: .codex, baseURL: root, now: now)
        require(summary.today.totalTokens == 1_410, "Codex local usage should use per-turn token deltas")
        require(summary.yesterday.totalTokens == 550, "Codex local usage should bucket yesterday")
        require(summary.last30Days.totalTokens == 1_960, "Codex local usage should not aggregate cumulative token totals")
        require(summary.today.costUSD == nil, "Codex local usage with a priced and unpriced model must not report a partial cost")
        requireClose(summary.yesterday.costUSD, 0.00355, "Codex local usage should price yesterday's turn")
        require(summary.last30Days.costUSD == nil, "Codex aggregate cost must remain unavailable when any included model is unpriced")
        require((summary.today.partialCostUSD ?? 0) > 0, "A mixed day exposes its priced share as a partial cost")
        require((summary.last30Days.partialCostUSD ?? 0) >= (summary.today.partialCostUSD ?? 0), "The aggregate partial cost includes every priced share")
        require(summary.yesterday.partialCostUSD == nil, "A fully priced day has no partial cost")
    }

    private static func testCurrentCodexPricingAndUnknownModels() {
        let provider = LocalUsageProvider(calendar: utcCalendar)
        let now = isoDate("2026-06-15T12:00:00Z")
        let root = temporaryDirectory("codex-current-pricing")
        defer { try? FileManager.default.removeItem(at: root) }
        createDirectory(root)

        var lines: [String] = []
        for (index, model) in ["gpt-6-astra", "gpt-6-sol", "gpt-6-luna", "gpt-5.6-sol", "gpt-5.6-terra", "gpt-5.6-luna", "gpt-5.6"].enumerated() {
            lines.append(#"{"timestamp":"2026-06-15T0\#(index):00:00Z","payload":{"type":"session_meta","model":"\#(model)"}}"#)
            lines.append(#"{"timestamp":"2026-06-15T0\#(index):01:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":100000,"cached_input_tokens":10000,"output_tokens":100000,"total_tokens":200000}}}}"#)
        }
        writeJSONL(lines, to: root.appendingPathComponent("priced.jsonl"))

        let summary = provider.usage(for: .codex, baseURL: root, now: now)
        requireClose(summary.today.costUSD, 15.5813, "Current OpenAI models should use API-equivalent pricing and the gpt-5.6 Sol alias")

        let longContextRoot = temporaryDirectory("codex-long-context")
        defer { try? FileManager.default.removeItem(at: longContextRoot) }
        createDirectory(longContextRoot)
        writeJSONL([
            #"{"timestamp":"2026-06-15T08:00:00Z","payload":{"type":"session_meta","model":"gpt-5.6-luna"}}"#,
            #"{"timestamp":"2026-06-15T08:01:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":300000,"cached_input_tokens":100000,"output_tokens":100000,"total_tokens":400000}}}}"#
        ], to: longContextRoot.appendingPathComponent("long.jsonl"))
        let longContext = provider.usage(for: .codex, baseURL: longContextRoot, now: now)
        requireClose(longContext.today.costUSD, 0.264, "OpenAI inputs over 272K should apply long-context input and output multipliers")

        let mixedRoot = temporaryDirectory("codex-mixed-pricing")
        defer { try? FileManager.default.removeItem(at: mixedRoot) }
        createDirectory(mixedRoot)
        writeJSONL([
            #"{"timestamp":"2026-06-15T08:00:00Z","payload":{"type":"session_meta","model":"gpt-5.6-luna"}}"#,
            #"{"timestamp":"2026-06-15T08:01:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":1000,"total_tokens":2000}}}}"#,
            #"{"timestamp":"2026-06-15T09:00:00Z","payload":{"type":"session_meta","model":"future-unpriced-model"}}"#,
            #"{"timestamp":"2026-06-15T09:01:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000,"cached_input_tokens":0,"output_tokens":1000,"total_tokens":2000}}}}"#
        ], to: mixedRoot.appendingPathComponent("mixed.jsonl"))
        let mixed = provider.usage(for: .codex, baseURL: mixedRoot, now: now)
        require(mixed.today.costUSD == nil, "A mixed priced/unpriced bucket must remain unavailable, not partially priced")
        require(mixed.last30Days.costUSD == nil, "An aggregate containing unpriced usage must remain unavailable")
    }

    private static func testCodexSessionMetadataModelAndUTCDayBuckets() {
        let now = isoDate("2026-06-15T01:00:00Z")
        let root = temporaryDirectory("codex-session-metadata")
        defer { try? FileManager.default.removeItem(at: root) }
        createDirectory(root)
        writeJSONL([
            #"{"timestamp":"2026-06-14T22:59:00Z","type":"event_msg","payload":{"type":"thread_settings_applied","thread_settings":{"model":"codex-auto-review"}}}"#,
            #"{"timestamp":"2026-06-14T23:00:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":100000,"cached_input_tokens":10000,"output_tokens":100000,"total_tokens":200000}}}}"#
        ], to: root.appendingPathComponent("session.jsonl"))
        writeJSONL([
            #"{"timestamp":"2026-06-14T23:30:00Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":10000,"cached_input_tokens":0,"output_tokens":10000,"total_tokens":20000}}}}"#
        ], to: root.appendingPathComponent("legacy.jsonl"))

        let summary = LocalUsageProvider().usage(for: .codex, baseURL: root, now: now)
        require(summary.today.totalTokens == 0, "UTC log usage before midnight must not appear in today's bucket")
        require(summary.yesterday.totalTokens == 220_000, "Codex session usage should use UTC day buckets")
        requireClose(summary.yesterday.costUSD, 3.805, "Codex session metadata and legacy missing-model records should be priced")
    }

    /// The long-lived scanner reuses parsed files and reads only appended
    /// bytes; totals must match a fresh scan through every kind of file change.
    private static func testIncrementalUsageScan() {
        let now = isoDate("2026-06-15T12:00:00Z")
        let root = temporaryDirectory("incremental-scan")
        defer { try? FileManager.default.removeItem(at: root) }
        createDirectory(root)
        let file = root.appendingPathComponent("rollout.jsonl")
        let provider = LocalUsageProvider(calendar: utcCalendar)
        func turn(_ hour: Int, _ tokens: Int) -> String {
            #"{"timestamp":"2026-06-15T\#(String(format: "%02d", hour)):00:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":\#(tokens),"cached_input_tokens":0,"output_tokens":0,"total_tokens":\#(tokens)}}}}"#
        }
        func write(_ text: String, append: Bool = false) {
            do {
                if append, let handle = try? FileHandle(forWritingTo: file) {
                    try handle.seekToEnd()
                    try handle.write(contentsOf: Data(text.utf8))
                    try handle.close()
                } else {
                    try text.write(to: file, atomically: false, encoding: .utf8)
                }
            } catch {
                fatalError("Could not write incremental fixture: \(error)")
            }
        }
        func tokens() -> Int {
            let cached = provider.usage(for: .codex, baseURL: root, now: now).today.totalTokens
            let fresh = LocalUsageProvider(calendar: utcCalendar).usage(for: .codex, baseURL: root, now: now).today.totalTokens
            require(cached == fresh, "Incremental scan (\(cached)) must equal a fresh scan (\(fresh))")
            return cached
        }

        write(#"{"timestamp":"2026-06-15T01:00:00Z","payload":{"type":"session_meta","model":"gpt-5.6-luna"}}"# + "\n" + turn(2, 100) + "\n")
        require(tokens() == 100, "Initial scan should count the first turn")
        write(turn(3, 20) + "\n", append: true)
        require(tokens() == 120, "An appended turn should be picked up")
        // A line still being written (no newline yet) counts once, and is not
        // counted again when it is completed.
        write(turn(4, 3), append: true)
        require(tokens() == 123, "An unterminated last line should count provisionally")
        write("\n" + turn(5, 1000) + "\n", append: true)
        require(tokens() == 1123, "Completing the last line must not double-count it")
        require(
            provider.usage(for: .codex, baseURL: root, now: now).today.costUSD != nil,
            "Appended Codex turns should keep the session model for pricing"
        )
        // Rewritten shorter (e.g. rotated): parse from the start.
        write(turn(6, 7) + "\n")
        require(tokens() == 7, "A truncated or rewritten file should be re-parsed from scratch")
        try? FileManager.default.removeItem(at: file)
        require(tokens() == 0, "A deleted file should drop out of the totals")
    }

    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private static func isoDate(_ text: String) -> Date {
        let formatter = ISO8601DateFormatter()
        guard let date = formatter.date(from: text) else {
            fatalError("Invalid fixture date \(text)")
        }
        return date
    }

    private static func temporaryDirectory(_ prefix: String) -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("quotawarmer-\(prefix)-\(UUID().uuidString)", isDirectory: true)
    }

    private static func createDirectory(_ url: URL) {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            fatalError("Could not create fixture directory \(url.path): \(error)")
        }
    }

    private static func writeJSONL(_ lines: [String], to url: URL) {
        do {
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        } catch {
            fatalError("Could not write fixture \(url.path): \(error)")
        }
    }

    private static func readSource(_ relativePath: String) -> String {
        let path = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(relativePath)
            .path
        guard let source = try? String(contentsOfFile: path, encoding: .utf8) else {
            fatalError("Could not read source file at \(relativePath)")
        }
        return source
    }
}
