import Foundation

protocol QuotaProviding {
    func fetchQuota(for provider: ProviderID, allowsCredentialInteraction: Bool) async throws -> QuotaSnapshot
    /// Redeems one banked Codex rate-limit reset. Returns the number of windows reset.
    func consumeCodexResetCredit(id: String, provider: ProviderID) async throws -> Int
}

extension QuotaProviding {
    func fetchQuota(for provider: ProviderID) async throws -> QuotaSnapshot {
        try await fetchQuota(for: provider, allowsCredentialInteraction: false)
    }
}

final class QuotaProvider: QuotaProviding {
    private let credentialStore = CredentialStore()
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func fetchQuota(for provider: ProviderID, allowsCredentialInteraction: Bool = false) async throws -> QuotaSnapshot {
        switch provider.kind {
        case .claude: return try await fetchClaudeQuota(provider, allowsCredentialInteraction: allowsCredentialInteraction)
        case .codex: return try await fetchCodexQuota(provider)
        case .antigravity:
            let payload = try await AntigravityLocalServer.fetchQuotaSummary()
            return try requireRecognizedMetrics(
                Self.antigravitySnapshot(payload: payload, source: "Antigravity quota")
            )
        }
    }

    /// Parses Antigravity's `RetrieveUserQuotaSummary` (`response.groups[]` in
    /// camelCase) and the Antigravity CLI's `usage --json` (`command.data.groups[]`
    /// in snake_case): each group has `{displayName|name, description, buckets[]}`,
    /// each bucket `{bucketId|id, window: "5h"|"weekly",
    /// remainingFraction|remaining_fraction, resetTime|reset_time}`.
    ///
    /// - proto3 JSON omits zero values, so a bucket with no `remainingFraction`
    ///   is fully used (0), not unknown.
    /// - An untouched group's buckets have no `resetTime` (or epoch 0
    ///   `1970-01-01T00:00:00Z` from the CLI) and 100% left: no window is
    ///   running. The 5h one becomes an idle metric with a projected reset
    ///   (same as Claude's null `five_hour`), keyed on a stable "idle".
    /// - The primary group (the one warm-ups open: "Gemini Models", bucket ids
    ///   `gemini-*`) supplies `fiveHour`/`weekly`; every group is in `groups`.
    static func antigravitySnapshot(payload: Any, source: String, now: Date = Date()) -> QuotaSnapshot {
        let root = payload as? [String: Any]
        let commandData = (root?["command"] as? [String: Any])?["data"] as? [String: Any]
        let response = (root?["response"] as? [String: Any]) ?? commandData ?? root
        let rawGroups = response?["groups"] as? [[String: Any]] ?? []
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        func date(_ value: Any?) -> Date? {
            guard let raw = value as? String else { return nil }
            guard let parsed = withFraction.date(from: raw) ?? plain.date(from: raw) else { return nil }
            // CLI `usage --json` encodes an unset proto Timestamp as Unix epoch 0.
            return parsed.timeIntervalSince1970 > 0 ? parsed : nil
        }

        var parsed: [(group: QuotaGroup, isGemini: Bool)] = []
        for raw in rawGroups {
            let name = (raw["displayName"] as? String) ?? (raw["name"] as? String) ?? "Models"
            let buckets = raw["buckets"] as? [[String: Any]] ?? []
            var fiveHour: QuotaMetric?
            var weekly: QuotaMetric?
            var idPrefix: String?
            for bucket in buckets {
                let bucketID = (bucket["bucketId"] as? String) ?? (bucket["id"] as? String) ?? ""
                let window = ((bucket["window"] as? String) ?? "").lowercased()
                let isFiveHour = window == "5h" || bucketID.hasSuffix("-5h")
                let isWeekly = window == "weekly" || bucketID.hasSuffix("-weekly")
                guard isFiveHour || isWeekly else { continue }
                if idPrefix == nil, let dash = bucketID.lastIndex(of: "-") {
                    idPrefix = String(bucketID[..<dash])
                }
                let remainingRaw = (bucket["remainingFraction"] as? NSNumber)?.doubleValue
                    ?? (bucket["remaining_fraction"] as? NSNumber)?.doubleValue
                    ?? 0
                let remaining = min(max(remainingRaw, 0), 1)
                let resetAt = date(bucket["resetTime"] ?? bucket["reset_time"])
                let idle = resetAt == nil && remaining >= 0.999
                let metric = QuotaMetric(
                    name: isFiveHour ? "5h" : "Weekly",
                    usedPercent: 1 - remaining,
                    remainingPercent: remaining,
                    resetAt: (isFiveHour && idle) ? now.addingTimeInterval(ToolID.antigravity.windowDuration) : resetAt,
                    detail: nil,
                    context: "\(name) \(isFiveHour ? "5h" : "weekly")\(idle ? " idle" : "")",
                    isIdle: idle
                )
                if isFiveHour, fiveHour == nil { fiveHour = metric }
                if isWeekly, weekly == nil { weekly = metric }
            }
            guard fiveHour != nil || weekly != nil else { continue }
            let models = Self.antigravityGroupModels(raw["description"] as? String)
            let id = idPrefix ?? name.lowercased()
            let isGemini = id.lowercased().hasPrefix("gemini") || name.lowercased().contains("gemini")
            parsed.append((QuotaGroup(id: id, name: name, models: models, fiveHour: fiveHour, weekly: weekly, isPrimary: false), isGemini))
        }

        let primaryIndex = parsed.firstIndex { $0.isGemini } ?? (parsed.isEmpty ? nil : 0)
        let groups = parsed.enumerated().map { index, entry in
            QuotaGroup(id: entry.group.id, name: entry.group.name, models: entry.group.models,
                       fiveHour: entry.group.fiveHour, weekly: entry.group.weekly, isPrimary: index == primaryIndex)
        }
        // Primary first, then the provider's order.
        let ordered = groups.filter(\.isPrimary) + groups.filter { !$0.isPrimary }
        let primary = ordered.first { $0.isPrimary }
        let fiveHourKey: String
        if let metric = primary?.fiveHour {
            fiveHourKey = metric.isIdle ? "idle" : (metric.resetAt.map { plain.string(from: $0) } ?? "no-reset")
        } else {
            fiveHourKey = "no-reset"
        }
        var snapshot = QuotaSnapshot(
            tool: .antigravity,
            fetchedAt: now,
            primarySource: source,
            corroboratingSource: nil,
            fiveHour: primary?.fiveHour,
            weekly: primary?.weekly,
            extras: [],
            rawWindowKey: [source, fiveHourKey].joined(separator: "|"),
            message: primary.map { "Primary group: \($0.name)" }
        )
        snapshot.groups = ordered
        return snapshot
    }

    /// "Models within this group: Gemini 4 Neon, Gemini 4 Carbon" → names.
    static func antigravityGroupModels(_ description: String?) -> [String] {
        guard var text = description, !text.isEmpty else { return [] }
        if let colon = text.firstIndex(of: ":") { text = String(text[text.index(after: colon)...]) }
        return text.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "."))) }
            .filter { !$0.isEmpty }
    }

    private func fetchClaudeQuota(_ provider: ProviderID, allowsCredentialInteraction: Bool) async throws -> QuotaSnapshot {
        let credential: Credential
        do {
            credential = try await credentialStore.credential(
                for: provider,
                allowsUserInteraction: allowsCredentialInteraction
            )
        } catch CredentialError.interactionRequired(_) {
            throw QuotaProviderError.credentialInteractionRequired(
                "Claude access needs approval. Click Refresh to allow Keychain access."
            )
        } catch {
            throw QuotaProviderError.missingCredentials(
                "Claude credentials not found; checked \(credentialStore.credentialSourceSummary(for: provider))"
            )
        }

        if credential.isExpired {
            // The mirrored copy aged out; the CLI's item is the only place a
            // newer token can appear, so stop trusting the mirror.
            credentialStore.invalidateCachedClaudeCredential(for: provider)
            throw QuotaProviderError.cliRefreshRequired(
                "Claude is signed in, but its quota credential needs a CLI refresh."
            )
        }

        let url = URL(string: "https://api.anthropic.com/api/oauth/usage")!
        do {
            let payload = try await requestJSON(url: url, credential: credential)
            return try requireRecognizedMetrics(
                claudeSnapshot(payload: payload, source: "Claude OAuth usage", corroboratingSource: nil, message: credential.source)
            )
        } catch QuotaProviderError.authFailure {
            // Do not consume a potentially rotating refresh token here. Claude
            // Code refreshes and persists its own credential when it next runs.
            // Drop the mirror so the retry reads Claude Code's item directly.
            credentialStore.invalidateCachedClaudeCredential(for: provider)
            throw QuotaProviderError.cliRefreshRequired(
                "Claude is signed in, but its quota credential needs a CLI refresh."
            )
        }
    }

    private func fetchCodexQuota(_ provider: ProviderID) async throws -> QuotaSnapshot {
        let credential: Credential
        do {
            credential = try await credentialStore.credential(for: provider)
        } catch {
            throw QuotaProviderError.missingCredentials(
                "Codex credentials not found; checked \(credentialStore.credentialSourceSummary(for: provider))"
            )
        }

        // The codex app-server `rateLimits/read` path is not reachable with a
        // bearer token (Cloudflare 403 / 404), so the wham usage endpoint — the
        // same source the Codex web analytics page uses — is the live quota.
        let usageURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
        let payload = try await requestJSON(url: usageURL, credential: credential)
        let snapshot = try requireRecognizedMetrics(
            codexSnapshot(payload: payload, source: "Codex usage", message: credential.source)
        )
        // Banked resets are a display extra: a failure here must never fail the quota.
        let creditsURL = URL(string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits")!
        if let creditsPayload = try? await requestJSON(url: creditsURL, credential: credential) {
            return snapshot.withResetCredits(Self.parseResetCredits(creditsPayload))
        }
        return snapshot
    }

    /// Parses `wham/rate-limit-reset-credits`: only `available`, not-yet-expired
    /// grants, soonest expiry first.
    static func parseResetCredits(_ payload: Any, now: Date = Date()) -> [ResetCredit] {
        guard let list = (payload as? [String: Any])?["credits"] as? [[String: Any]] else { return [] }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        return list.compactMap { item -> ResetCredit? in
            guard (item["status"] as? String) == "available",
                  let raw = item["expires_at"] as? String,
                  let expiry = withFraction.date(from: raw) ?? plain.date(from: raw),
                  expiry > now else { return nil }
            let id = (item["id"] as? String) ?? raw
            let title = (item["title"] as? String) ?? "Rate limit reset"
            return ResetCredit(id: id, title: title, expiresAt: expiry)
        }
        .sorted { $0.expiresAt < $1.expiresAt }
    }

    /// POST `wham/rate-limit-reset-credits/consume` (shape taken from the Codex CLI:
    /// `credit_id` + an idempotency `redeem_request_id`). A real redeem is
    /// irreversible, so this is only ever called from an explicit, confirmed tap.
    func consumeCodexResetCredit(id: String, provider: ProviderID) async throws -> Int {
        let credential: Credential
        do {
            credential = try await credentialStore.credential(for: provider)
        } catch {
            throw QuotaProviderError.missingCredentials("Codex credentials not found")
        }
        let url = URL(string: "https://chatgpt.com/backend-api/wham/rate-limit-reset-credits/consume")!
        let body = try JSONSerialization.data(withJSONObject: [
            "credit_id": id,
            "redeem_request_id": UUID().uuidString.lowercased(),
        ])
        let payload = try await requestJSON(url: url, credential: credential, method: "POST", body: body)
        return try Self.parseConsumeResult(payload)
    }

    /// `{"code": "...", "credit": {...}|null, "windows_reset": N}`. Success is
    /// `windows_reset > 0`; anything else (e.g. `no_credit`) is surfaced as an error.
    static func parseConsumeResult(_ payload: Any) throws -> Int {
        let dict = payload as? [String: Any]
        let windows = (dict?["windows_reset"] as? NSNumber)?.intValue ?? 0
        if windows > 0 { return windows }
        let code = (dict?["code"] as? String) ?? "unknown"
        switch code {
        case "no_credit": throw QuotaProviderError.unavailable("That reset is no longer available.")
        default: throw QuotaProviderError.unavailable("Reset was not applied (\(code)).")
        }
    }

    private func requestJSON(url: URL, credential: Credential, method: String = "GET", body: Data? = nil) async throws -> Any {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.setValue("Bearer \(credential.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if url.host == "api.anthropic.com", url.path == "/api/oauth/usage" {
            request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
            // Deliberately NOT identifying as `claude-code/<version>` here. Measured
            // 2026-08-04 against this endpoint while limited: the CLI user agent
            // returned Retry-After 3480s, the default agent 411s, in both request
            // orders. This endpoint throttles the CLI's own polling far harder, so
            // borrowing its identity would make our cooldowns ~8x longer.
        }
        if let accountID = credential.accountID, !accountID.isEmpty {
            request.setValue(accountID, forHTTPHeaderField: "ChatGPT-Account-Id")
        }

        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200..<300:
                return try JSONSerialization.jsonObject(with: data)
            case 401, 403:
                throw QuotaProviderError.authFailure("Authorization failed for \(url.host ?? "quota source")")
            case 429:
                let retryAfter = (response as? HTTPURLResponse).flatMap { retryAfterDelay(from: $0) }
                throw QuotaProviderError.rateLimited("Quota source rate limited requests", retryAfter: retryAfter)
            case 500..<600:
                throw QuotaProviderError.unavailable("Quota source is unavailable (\(status))")
            default:
                throw QuotaProviderError.unavailable("Quota source returned HTTP \(status)")
            }
        } catch let error as QuotaProviderError {
            throw error
        } catch {
            throw QuotaProviderError.unavailable("Could not reach quota source")
        }
    }

    private func retryAfterDelay(from response: HTTPURLResponse) -> TimeInterval? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        if let seconds = TimeInterval(value), seconds > 0 {
            return seconds
        }
        if let date = HTTPDateFormatter.shared.date(from: value) {
            return max(0, date.timeIntervalSinceNow)
        }
        return nil
    }

    private func requireRecognizedMetrics(_ snapshot: QuotaSnapshot) throws -> QuotaSnapshot {
        guard snapshot.fiveHour != nil || snapshot.weekly != nil || !snapshot.extras.isEmpty else {
            throw QuotaProviderError.malformed("Quota source returned no recognizable limit fields")
        }
        return snapshot
    }

    func snapshot(
        tool: ToolID,
        source: String,
        corroboratingSource: String?,
        payload: Any,
        message: String?
    ) -> QuotaSnapshot {
        let metrics = MetricExtractor(payload: payload).metrics()
        let now = Date()
        let weekly = selectWeeklyMetric(from: metrics, now: now)
        let fiveHour = selectFiveHourMetric(from: metrics, excluding: weekly, now: now)
        let extras = metrics.filter { metric in
            metric.id != fiveHour?.id && metric.id != weekly?.id
        }
        let keyParts = [
            source,
            fiveHour?.resetAt.map { ISO8601DateFormatter().string(from: $0) } ?? "no-reset"
        ]

        return QuotaSnapshot(
            tool: tool,
            fetchedAt: Date(),
            primarySource: source,
            corroboratingSource: corroboratingSource,
            fiveHour: fiveHour,
            weekly: weekly,
            extras: extras,
            rawWindowKey: keyParts.joined(separator: "|"),
            message: message
        )
    }

    /// Claude's OAuth usage response reports the *active* rolling 5-hour window
    /// in `five_hour` (top-level) or `rate_limits.five_hour`. When the user
    /// hasn't touched Claude in the last 5 hours there is no active window and
    /// that slot comes back as an explicit `null`, which the generic extractor
    /// (correctly) drops — but for a tool whose whole job is the 5h window, a
    /// missing 5h metric renders as a broken-looking "--" and a blank menu-bar
    /// readout. Detect that explicit-null case and surface it as an idle, fully
    /// available window so the UI reads "100%" instead of empty.
    ///
    /// The idle window carries a *projected* reset of `now + windowDuration`
    /// (mirroring Codex's sliding "if you started now" projection) so the menu
    /// bar and panel show a countdown rather than a bare percentage. It is
    /// flagged `isIdle`, so it can be claimed by an opted-in auto-warm but cannot
    /// falsely confirm that a window already opened. Because that projection slides
    /// every poll, the dedup `rawWindowKey` is keyed on a stable "idle" marker
    /// instead of the moving timestamp. A populated `five_hour` still parses
    /// through the generic path.
    func claudeSnapshot(payload: Any, source: String, corroboratingSource: String?, message: String?) -> QuotaSnapshot {
        let base = snapshot(
            tool: .claude,
            source: source,
            corroboratingSource: corroboratingSource,
            payload: payload,
            message: message
        )
        // No usable 5h window when either the slot is an explicit `null`, or the
        // API returns a *populated* `five_hour` with no `resets_at` (e.g. right
        // after a window expires, or before the first request of a window: it
        // comes back `{ utilization: 0, resets_at: null }`). The latter parses as
        // a real, reset-less metric at ~100% left, which leaves the UI with a 5h
        // percentage but no countdown and makes the menu bar fall back to the
        // weekly window. Treat both as the idle case so a projected 5h reset is
        // shown instead. A real active window always carries a `resets_at`, so a
        // reset-less reading is only ever "no window" — guard on ~full remaining
        // to be safe (a reset-less reading with real usage is left untouched).
        let hasResetlessFullWindow = base.fiveHour.map {
            $0.resetAt == nil && $0.remainingFraction >= 0.95
        } ?? false
        guard base.fiveHour == nil || hasResetlessFullWindow,
              claudeReportsFiveHourSlot(payload) else { return base }

        let idleWindow = QuotaMetric(
            name: "5h",
            usedPercent: 0,
            remainingPercent: 1,
            resetAt: Date().addingTimeInterval(ToolID.claude.windowDuration),
            detail: nil,
            context: "5h idle window",
            isIdle: true
        )
        return QuotaSnapshot(
            tool: .claude,
            fetchedAt: base.fetchedAt,
            primarySource: base.primarySource,
            corroboratingSource: base.corroboratingSource,
            fiveHour: idleWindow,
            weekly: base.weekly,
            extras: base.extras,
            rawWindowKey: [base.primarySource, "idle"].joined(separator: "|"),
            message: base.message
        )
    }

    /// True when the payload is shaped like a Claude usage response that carries
    /// a `five_hour` slot (present even when its value is `null`) — so a missing
    /// parsed 5h metric means "no active window", not "unrecognized payload".
    private func claudeReportsFiveHourSlot(_ payload: Any) -> Bool {
        guard let dict = payload as? [String: Any] else { return false }
        if dict.keys.contains("five_hour") { return true }
        if let rateLimits = dict["rate_limits"] as? [String: Any],
           rateLimits.keys.contains("five_hour") {
            return true
        }
        return false
    }

    /// Parses the Codex `wham/usage` response, whose `rate_limit` block has a
    /// known shape: `primary_window` (the 5h window) and `secondary_window`
    /// (weekly). `used_percent` is on a 0–100 scale, so a value of `1` means
    /// 1% used — the generic heuristic extractor mis-reads that as 100% used,
    /// hence the explicit parse here. Falls back to the generic extractor if
    /// the response doesn't carry the expected windows.
    func codexSnapshot(payload: Any, source: String, message: String?) -> QuotaSnapshot {
        if let rateLimit = (payload as? [String: Any])?["rate_limit"] as? [String: Any],
           rateLimit["primary_window"] != nil || rateLimit["secondary_window"] != nil {
            // Place each window by its length, not its slot: some plans report a
            // 30-day (or weekly) window as `primary_window`, which read as a
            // 720h "5h" countdown. A slot is trusted only when the length is unknown.
            var fiveHour: QuotaMetric?
            var weekly: QuotaMetric?
            var extras: [QuotaMetric] = []
            for (key, defaultName) in [("primary_window", "5h"), ("secondary_window", "Weekly")] {
                guard let metric = codexWindowMetric(rateLimit[key], defaultName: defaultName) else { continue }
                let windowSeconds = codexDouble((rateLimit[key] as? [String: Any])?["limit_window_seconds"]) ?? 0
                let slot: String
                if windowSeconds <= 0 {
                    slot = defaultName
                } else if windowSeconds <= 6 * 3600 {
                    slot = "5h"
                } else if windowSeconds >= 6 * 24 * 3600 && windowSeconds <= 8 * 24 * 3600 {
                    slot = "Weekly"
                } else {
                    slot = "extra"
                }
                if slot == "5h", fiveHour == nil {
                    fiveHour = metric
                } else if slot == "Weekly", weekly == nil {
                    weekly = metric
                } else {
                    extras.append(metric)
                }
            }
            // An idle 5h window's projected reset slides every poll, so key it on a
            // stable marker instead of the moving timestamp.
            let fiveHourKey = (fiveHour?.isIdle == true)
                ? "idle"
                : (fiveHour?.resetAt.map { ISO8601DateFormatter().string(from: $0) } ?? "no-reset")
            let keyParts = [source, fiveHourKey]
            return QuotaSnapshot(
                tool: .codex,
                fetchedAt: Date(),
                primarySource: source,
                corroboratingSource: nil,
                fiveHour: fiveHour,
                weekly: weekly,
                extras: extras,
                rawWindowKey: keyParts.joined(separator: "|"),
                message: message
            )
        }

        return snapshot(
            tool: .codex,
            source: source,
            corroboratingSource: nil,
            payload: payload,
            message: message
        )
    }

    private func codexWindowMetric(_ value: Any?, defaultName: String) -> QuotaMetric? {
        guard let window = value as? [String: Any],
              let usedRaw = codexDouble(window["used_percent"]) else { return nil }
        let usedPercent = min(max(usedRaw / 100, 0), 1)

        let windowSeconds = codexDouble(window["limit_window_seconds"]) ?? 0
        let after = codexDouble(window["reset_after_seconds"])

        // An *idle* (not-yet-started) Codex window reports the full window length
        // as `reset_after_seconds` and a `reset_at` of now + the full window — a
        // "if you started now" projection that slides forward on every poll, not
        // a real boundary. We still surface that projected reset (the web shows it
        // too), but flag the metric idle so `canAutoWarm`/`showsActiveWindow` never
        // treat it as a freshly-opened window to warm or "claim".
        let isIdleWindow = windowSeconds > 0 && (after ?? 0) >= windowSeconds

        let resetAt: Date?
        if let epoch = codexDouble(window["reset_at"]), epoch > 0 {
            resetAt = Date(timeIntervalSince1970: epoch > 10_000_000_000 ? epoch / 1000 : epoch)
        } else if let after, after > 0 {
            resetAt = Date().addingTimeInterval(after)
        } else {
            resetAt = nil
        }

        let name: String
        if windowSeconds > 8 * 24 * 3600 {
            name = "\(Int((windowSeconds / 86_400).rounded()))d"
        } else if windowSeconds >= 6 * 24 * 3600 {
            name = "Weekly"
        } else if windowSeconds > 0 && windowSeconds <= 6 * 3600 {
            name = "5h"
        } else {
            name = defaultName
        }

        return QuotaMetric(
            name: name,
            usedPercent: usedPercent,
            remainingPercent: 1 - usedPercent,
            resetAt: resetAt,
            detail: nil,
            context: isIdleWindow ? "\(name.lowercased()) idle" : name.lowercased(),
            isIdle: isIdleWindow
        )
    }

    private func codexDouble(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let double = value as? Double { return double }
        if let int = value as? Int { return Double(int) }
        if let string = value as? String { return Double(string) }
        return nil
    }

    private func selectWeeklyMetric(from metrics: [QuotaMetric], now: Date) -> QuotaMetric? {
        bestMetric(from: metrics) { metric in
            let text = quotaText(metric)
            var score = 0
            if text.contains("weekly") || text.contains("week") || text.contains("sevenday") || text.contains("7day") {
                score += 100
            }
            if text.contains("allmodels") || text.contains("all models") { score += 8 }
            if metric.remainingPercent != nil { score += 5 }
            if let resetAt = metric.resetAt {
                let seconds = resetAt.timeIntervalSince(now)
                if seconds > 24 * 3600 { score += 45 }
                if seconds > 8 * 24 * 3600 { score -= 25 }
                if seconds > 0 { score += 3 }
            }
            if text.contains("5h") || text.contains("5hour") || text.contains("5 hour") || text.contains("session") {
                score -= 80
            }
            return score
        }
    }

    /// A 5h window can't reset further out than its length; allow 10 min of
    /// clock slack. A metric resetting later is some other window, never the 5h one.
    private static let maxFiveHourResetLead: TimeInterval = 5 * 3600 + 10 * 60

    private func selectFiveHourMetric(from metrics: [QuotaMetric], excluding weekly: QuotaMetric?, now: Date) -> QuotaMetric? {
        let candidates = metrics.filter { $0.id != weekly?.id }
        if let best = bestMetric(from: candidates, minimumScore: 30, scoredBy: { metric in
            let text = quotaText(metric)
            var score = 0
            if text.contains("5h") || text.contains("5hour") || text.contains("5 hour")
                || text.contains("fivehour") || text.contains("five hour") {
                score += 120
            }
            if text.contains("session") || text.contains("current") {
                score += 70
            }
            if metric.remainingPercent != nil { score += 6 }
            if let resetAt = metric.resetAt {
                let seconds = resetAt.timeIntervalSince(now)
                if seconds > 0 && seconds <= Self.maxFiveHourResetLead { score += 55 }
                if seconds > 24 * 3600 { score -= 120 }
            }
            if isWeeklyText(text) {
                score -= 120
            }
            return score
        }) {
            return best
        }

        // A weekly bucket (e.g. Claude's seven_day_sonnet) resets within 8h near
        // the end of its week, so a short reset alone must never make it the 5h
        // window — with no active 5h window that read as an ~8h "5h" countdown.
        let shortResetCandidates = candidates.filter { metric in
            guard !isWeeklyText(quotaText(metric)), let resetAt = metric.resetAt else { return false }
            let seconds = resetAt.timeIntervalSince(now)
            return seconds > 0 && seconds <= Self.maxFiveHourResetLead
        }
        return shortResetCandidates.count == 1 ? shortResetCandidates[0] : nil
    }

    private func bestMetric(
        from metrics: [QuotaMetric],
        minimumScore: Int = 1,
        scoredBy scorer: (QuotaMetric) -> Int
    ) -> QuotaMetric? {
        var best: (metric: QuotaMetric, score: Int)?
        for metric in metrics {
            let score = scorer(metric)
            guard score >= minimumScore else { continue }
            if best == nil || score > best!.score {
                best = (metric, score)
            }
        }
        return best?.metric
    }

    private func isWeeklyText(_ text: String) -> Bool {
        text.contains("weekly") || text.contains("week") || text.contains("sevenday") || text.contains("7day")
    }

    private func quotaText(_ metric: QuotaMetric) -> String {
        "\(metric.name) \(metric.context) \(metric.detail ?? "")"
            .lowercased()
            .replacingOccurrences(of: "_", with: "")
            .replacingOccurrences(of: "-", with: "")
    }
}

struct MetricExtractor {
    let payload: Any

    func metrics() -> [QuotaMetric] {
        var output: [QuotaMetric] = []
        collect(from: payload, path: [], output: &output)
        return output
    }

    private func collect(from value: Any, path: [String], output: inout [QuotaMetric]) {
        if let dict = value as? [String: Any] {
            if let metric = metric(from: dict, path: path), !containsEquivalent(metric, in: output) {
                output.append(metric)
            }
            for key in dict.keys.sorted() {
                guard let child = dict[key] else { continue }
                collect(from: child, path: path + [key], output: &output)
            }
        } else if let array = value as? [Any] {
            for (index, child) in array.enumerated() {
                collect(from: child, path: path + ["\(index)"], output: &output)
            }
        }
    }

    private func metric(from dict: [String: Any], path: [String]) -> QuotaMetric? {
        let fields = normalizedFields(from: dict)
        let context = contextText(path: path, fields: fields)
        let usedPercentCandidate = firstNumber(fields, keys: [
            "usedpercent", "usedpercentage", "usagepercent", "usagepercentage",
            "consumedpercent", "percentused"
        ])
        // `utilization` (Anthropic's Claude OAuth usage field) is on a 0–100 scale
        // where 1 means 1% used — NOT a 0–1 fraction. It must be divided by 100
        // unconditionally; routing it through the ambiguous percent normalizer
        // misreads a freshly-warmed window (utilization ~1) as 100% used / 0% left.
        let utilizationCandidate = firstNumber(fields, keys: ["utilization"])
        let remainingPercentCandidate = firstNumber(fields, keys: [
            "remainingpercent", "remainingpercentage", "percentremaining",
            "availablepercent", "availablepercentage", "leftpercent", "percentleft"
        ])
        let genericPercent = firstNumber(fields, keys: ["percent", "percentage"])
        let used = firstNumber(fields, keys: ["used", "usage", "consumed", "current"])
        let remaining = firstNumber(fields, keys: ["remaining", "available", "left"])
        let limit = firstNumber(fields, keys: ["limit", "total", "max", "quota", "allowed", "cap"])

        let usedPercent: Double?
        let remainingPercent: Double?
        if let remainingPercentCandidate {
            remainingPercent = normalizePercent(remainingPercentCandidate)
            usedPercent = 1 - remainingPercent!
        } else if let usedPercentCandidate {
            remainingPercent = nil
            usedPercent = normalizePercent(usedPercentCandidate)
        } else if let utilizationCandidate {
            remainingPercent = nil
            usedPercent = min(max(utilizationCandidate / 100, 0), 1)
        } else if let genericPercent, contextContainsRemaining(context) {
            remainingPercent = normalizePercent(genericPercent)
            usedPercent = 1 - remainingPercent!
        } else if let genericPercent, contextContainsUsed(context) {
            remainingPercent = nil
            usedPercent = normalizePercent(genericPercent)
        } else if let remaining, let limit, limit > 0 {
            remainingPercent = normalizeRatio(remaining, limit: limit)
            usedPercent = 1 - remainingPercent!
        } else if let used, let limit, limit > 0 {
            remainingPercent = nil
            usedPercent = used / limit
        } else {
            remainingPercent = nil
            usedPercent = nil
        }

        guard let usedPercent else { return nil }
        let resetAt = firstDate(fields, keys: [
            "resetat", "resetsat", "resettime", "nextresetat",
            "endsat", "expiresat", "resetsin", "resetin"
        ])
        let name = firstString(fields, keys: [
            "name", "type", "window", "period", "interval", "model",
            "bucket", "label", "limittype", "limitname"
        ])
            ?? readableName(path: path)
        let detail: String?
        if let used, let limit {
            detail = "\(compactNumber(used)) / \(compactNumber(limit))"
        } else if let remaining, let limit {
            detail = "\(compactNumber(remaining)) left of \(compactNumber(limit))"
        } else {
            detail = nil
        }

        return QuotaMetric(
            name: name,
            usedPercent: usedPercent,
            remainingPercent: remainingPercent,
            resetAt: resetAt,
            detail: detail,
            context: context
        )
    }

    private func containsEquivalent(_ metric: QuotaMetric, in metrics: [QuotaMetric]) -> Bool {
        metrics.contains { existing in
            existing.name == metric.name
                && existing.context == metric.context
                && abs(existing.remainingFraction - metric.remainingFraction) < 0.001
        }
    }

    private func normalizedFields(from dict: [String: Any]) -> [Field] {
        dict.map { key, value in
            Field(originalKey: key, normalizedKey: normalizeKey(key), value: value)
        }
    }

    private func firstNumber(_ fields: [Field], keys: [String]) -> Double? {
        for key in keys {
            guard let field = fields.first(where: { $0.normalizedKey == key }) else { continue }
            if let number = field.value as? NSNumber {
                if CFGetTypeID(number) == CFBooleanGetTypeID() { continue }
                return number.doubleValue
            }
            if field.value is Bool { continue }
            if let double = field.value as? Double { return double }
            if let int = field.value as? Int { return Double(int) }
            if let string = field.value as? String, let double = Double(string) { return double }
        }
        return nil
    }

    private func firstString(_ fields: [Field], keys: [String]) -> String? {
        for key in keys {
            if let field = fields.first(where: { $0.normalizedKey == key }),
               let string = field.value as? String,
               !string.isEmpty {
                return string
            }
        }
        return nil
    }

    private func firstDate(_ fields: [Field], keys: [String]) -> Date? {
        for key in keys {
            guard let field = fields.first(where: { $0.normalizedKey == key }) else { continue }
            if let string = field.value as? String, let date = Self.parseISODate(string) {
                return date
            }
            if let number = field.value as? NSNumber {
                let seconds = number.doubleValue
                if field.normalizedKey.hasSuffix("in") {
                    return Date().addingTimeInterval(seconds)
                }
                return Date(timeIntervalSince1970: seconds > 10_000_000_000 ? seconds / 1000 : seconds)
            }
        }
        return nil
    }

    private func normalizePercent(_ value: Double) -> Double {
        min(max(value > 1 ? value / 100 : value, 0), 1)
    }

    private func normalizeRatio(_ value: Double, limit: Double) -> Double {
        min(max(value / limit, 0), 1)
    }

    private func normalizeKey(_ key: String) -> String {
        key.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private func contextText(path: [String], fields: [Field]) -> String {
        let stringValues = fields.compactMap { $0.value as? String }
        return (path + fields.map(\.originalKey) + stringValues)
            .joined(separator: " ")
            .lowercased()
    }

    private func contextContainsRemaining(_ context: String) -> Bool {
        context.contains("remaining") || context.contains("available") || context.contains("left")
    }

    private func contextContainsUsed(_ context: String) -> Bool {
        context.contains("used")
            || context.contains("consumed")
            || (context.contains("usage") && !context.contains("limit"))
    }

    private func readableName(path: [String]) -> String {
        let useful = path.reversed().first { part in
            Int(part) == nil && !["data", "limits", "usage", "quota", "rate_limits"].contains(part.lowercased())
        }
        return useful?
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .capitalized ?? "Quota"
    }

    private func compactNumber(_ value: Double) -> String {
        if value >= 1_000_000 { return String(format: "%.1fm", value / 1_000_000) }
        if value >= 1_000 { return String(format: "%.1fk", value / 1_000) }
        return String(format: "%.0f", value)
    }

    private struct Field {
        let originalKey: String
        let normalizedKey: String
        let value: Any
    }

    /// Some sources (e.g. Claude OAuth usage) emit ISO-8601 timestamps with
    /// fractional seconds — "2026-06-04T11:10:00.973380+00:00" — which a default
    /// `ISO8601DateFormatter` rejects. Try the fractional-seconds variant first,
    /// then fall back to the plain internet date-time format.
    // Thread-safe formatters, never mutated after creation.
    nonisolated(unsafe) private static let isoFormatters: [ISO8601DateFormatter] = {
        let withFractional = ISO8601DateFormatter()
        withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return [withFractional, plain]
    }()

    static func parseISODate(_ string: String) -> Date? {
        for formatter in isoFormatters {
            if let date = formatter.date(from: string) { return date }
        }
        return nil
    }
}

private enum HTTPDateFormatter {
    static let shared: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        return formatter
    }()
}
