import Foundation

enum ToolID: String, CaseIterable, Identifiable, Codable {
    case claude
    case codex
    /// Google Antigravity (IDE). No CLI: quota and warm-ups go through the
    /// running app's local language server (`AntigravityLocalServer`).
    case antigravity

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .codex:  return "Codex CLI"
        case .antigravity: return "Antigravity"
        }
    }

    /// Short, brand-only name for in-app screen labels.
    var shortName: String {
        switch self {
        case .claude: return "Claude"
        case .codex:  return "Codex"
        case .antigravity: return "Antigravity"
        }
    }

    var icon: String {
        switch self {
        case .claude: return "bolt.circle.fill"
        case .codex:  return "terminal.fill"
        case .antigravity: return "sparkles"
        }
    }

    /// Template image asset for the provider glyph.
    var glyphAssetName: String {
        switch self {
        case .claude: return "ClaudeCode"
        case .codex:  return "Codex"
        case .antigravity: return "Antigravity"
        }
    }

    var accentColor: String {
        switch self {
        case .claude: return "orange"
        case .codex:  return "purple"
        case .antigravity: return "blue"
        }
    }

    /// Claude: `haiku` is the CLI alias for the cheapest current model (Claude
    /// Haiku 4.5, $1/$5 per MTok as of 2026-09-30) and follows future Haiku
    /// releases. Measured 2026-09-30 on CLI 2.1.285: without isolation the
    /// default system prompt (user CLAUDE.md, MCP tool schemas, skills, plugins)
    /// made a single `hi` write ~51K cache tokens plus ~190 thinking tokens;
    /// `--safe-mode`/`--strict-mcp-config`, a one-line system prompt, disabled
    /// thinking and `--effort low` bring it to ~400 input / 5 output tokens.
    /// All of these flags are per-run only — nothing is written to settings.
    ///
    /// The models actually used come from the tool's model catalog
    /// (`ModelCatalogStore.warmupModels`); these are the built-in defaults.
    var warmupCommand: String { warmupCommand(model: defaultWarmupModel) }

    /// Run only when the primary command is rejected for an unknown option
    /// (an older CLI without the isolation flags). Still pinned to a cheap
    /// model, so the fallback can never land on the user's default (e.g. Opus).
    var fallbackWarmupCommand: String? { legacyWarmupCommand(model: defaultWarmupModel) }

    /// Claude: the CLI alias for the cheapest tier. Codex: measured cheapest
    /// per warm-up on a ChatGPT account (2026-09-30: ~15K prompt tokens vs
    /// ~35K for gpt-6-luna, which is cheaper per token).
    var defaultWarmupModel: String {
        switch self {
        case .claude: return "haiku"
        case .codex:  return "gpt-5.6-luna"
        case .antigravity: return "gemini-4-hydrogen-low"
        }
    }

    /// `model` must pass `ModelCatalog.isSafeWarmupModel`: it is interpolated
    /// into a `zsh -lc` command line.
    func warmupCommand(model: String) -> String {
        switch self {
        case .claude:
            return "claude --model \(model) --effort low --settings '{\"alwaysThinkingEnabled\":false}' --safe-mode --strict-mcp-config --system-prompt 'Reply with one word.' --no-session-persistence --max-turns 1 --tools '' -p 'hi'"
        case .codex:
            return "codex exec --model \(model) -c model_reasoning_effort=\"low\" --skip-git-repo-check --ephemeral --ignore-user-config --ignore-rules 'hi'"
        case .antigravity:
            // Not a shell command: Antigravity is warmed through its local
            // ConversationService (see `AntigravityLocalServer.warmUp`). This
            // string is only the log/event label for that request.
            return "antigravity CreateConversation --model \(model) 'hi'"
        }
    }

    /// Makes the Claude CLI refresh its expired access token without a model
    /// call: non-interactive `/usage` is a local command. The invalid model is
    /// the guard: a CLI that doesn't know `/usage` sends it as a prompt, and the
    /// API rejects the model before any quota is spent or a window opens.
    static let claudeTokenRefreshModel = "quotawarmer-no-model"
    static let claudeTokenRefreshCommand =
        "claude --model \(claudeTokenRefreshModel) --strict-mcp-config --no-session-persistence --max-turns 1 --tools '' -p '/usage'"

    func legacyWarmupCommand(model: String) -> String? {
        switch self {
        case .claude: return "claude --model \(model) --no-session-persistence --max-turns 1 --tools '' -p 'hi'"
        case .codex, .antigravity: return nil
        }
    }

    var logDirectoryURL: URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch self {
        case .claude:
            return home.appendingPathComponent(".claude/projects")
        case .codex:
            return home.appendingPathComponent(".codex/sessions")
        case .antigravity:
            return nil
        }
    }

    /// Rolling quota window duration. Claude Code is always 5 h server-side;
    /// the setting lets the user adjust if Anthropic ever changes this.
    var windowDuration: TimeInterval {
        AppSettings.shared.windowDuration
    }

    /// Weekly quota window length (7 days). Used by the in-app pace marker to
    /// show how much of the weekly window's *time* remains versus quota.
    var weeklyWindowDuration: TimeInterval { 7 * 24 * 3600 }

    /// Antigravity warm-up models, tried in order (a rejected id moves on).
    /// Each is a member of the "Gemini Models" quota group, so the warm-up opens
    /// that group's 5h window; the low thinking level keeps one `hi` tiny.
    /// Measured 2026-12-07 on Antigravity 2.38.0: `flash_lite` is accepted but
    /// isn't in a quota group, so it would not open any window.
    static let antigravityWarmupModels = ["gemini-4-hydrogen-low", "gemini-4-neon-low", "gemini-4-carbon-low"]

    /// Whether the tool runs as a CLI QuotaWarmer launches (`claude`, `codex`).
    /// Antigravity is an app reached over its local language server instead.
    var isCLI: Bool { self != .antigravity }

    /// The CLI executable name; nil for Antigravity (no CLI).
    var cliName: String? {
        switch self {
        case .claude: return "claude"
        case .codex: return "codex"
        case .antigravity: return nil
        }
    }

    /// Optional tools don't trigger the missing-CLI onboarding banner, and start
    /// in `.off` when not installed (an upgrade must not suddenly show a
    /// permanently "unavailable" row).
    var isOptional: Bool { self == .antigravity }

    /// Supports more than the default account (a separate CLI home per account).
    var supportsMultipleAccounts: Bool { isCLI }
}

/// How QuotaWarmer treats a tool. Monitoring (read-only visibility) is the
/// safe default; automatic warm-up is an explicit opt-in on top of it.
///
/// - `.off`      — not watched at all.
/// - `.monitor`  — polls quota and shows status/alerts, but never sends anything.
/// - `.autoWarm` — monitors *and* auto-claims a fresh window.
enum ToolMode: String, CaseIterable, Codable {
    case off
    case monitor
    case autoWarm

    /// Short label for compact controls.
    var label: String {
        switch self {
        case .off:      return String(localized: "Off")
        case .monitor:  return String(localized: "Monitor")
        case .autoWarm: return String(localized: "Auto-warm")
        }
    }

    /// Descriptive label for the dropdown menu items.
    var menuLabel: String {
        switch self {
        case .off:      return String(localized: "Off — don't watch")
        case .monitor:  return String(localized: "Monitor only — watch quota")
        case .autoWarm: return String(localized: "Auto-warm — claim windows")
        }
    }

    /// Next mode when cycling the control: Off → Monitor → Auto-warm → Off.
    var next: ToolMode {
        switch self {
        case .off:      return .monitor
        case .monitor:  return .autoWarm
        case .autoWarm: return .off
        }
    }
}
