# QuotaWarmer

QuotaWarmer is a compact macOS menu bar app that manages your Claude Code, Codex CLI, and Google Antigravity capacity — it keeps your own rolling quota windows in view and, when you ask it to, ready to use the moment they reset.

By default it only **monitors**: it watches live quota snapshots and shows each provider's window directly in the menu bar. Switch a tool to **Auto-warm** and it will also send a single minimal warm-up command through your own logged-in CLI or local Antigravity server the instant a fresh 5-hour window opens — then verify the window actually started.

<p align="center">
  <img src="docs/images/quota-warmer-menu-dark.png" alt="QuotaWarmer menu bar popover showing Claude, Antigravity, and Codex session and weekly quota bars" width="360">
</p>

## Highlights

### Quota at a glance

- **Menu bar status**: each pinned provider shows its glyph, a mode/health dot, the 5-hour countdown and its quota percentage — Claude, Antigravity, and Codex side by side, each pinnable and reorderable independently.
- **Session and weekly windows**: both windows per provider, with reset countdowns (including per-model-group breakdowns for Antigravity, e.g. Gemini Models and Claude & GPT models).
- **Pace bars**: a knob on every bar marks how much of the window's *time* is left. When quota runs faster than time, the row says how far behind you are and when the quota will run out (`13% short · Runs out in 2h 0m`).
- **Left or used**: a per-provider **↓% / ↑%** toggle switches between quota *left* (bar drains from 100%) and quota *used* (bar fills from 0%, like claude.ai's Usage page). The menu bar percentage follows the same choice.
- **Colorful quota bars**: bars turn **blue → orange at 50% used → red at 80% used**, in Claude-style colors. Prefer the classic look? Turn off *Colorful Quota Bars* in Settings for single-color bars.
- **Light, dark or system theme**: a sidebar button cycles **System ◐ → Light ☀︎ → Dark ☾**. System follows macOS, including live switches.
- **Estimated API-equivalent cost**: today, yesterday and the last 30 days per provider, from local CLI logs (Antigravity: its local conversation databases). The price catalog updates itself daily from this repo, and unknown models are shown as unpriced instead of `$0.00`.

### Warm-ups

- **Three modes per tool**: **Off**, **Monitor** (watch quota, never send anything — the default), or **Auto-warm** (claim fresh windows automatically). A global pause stops every automatic warm-up at once.
- **Window claim receipt**: after a warm-up, QuotaWarmer re-checks quota to confirm the window actually opened — so "sent" never quietly means "missed."
- **Morning pre-warm**: optionally wakes a sleeping Mac at a time you type in (weekdays only if you like) so a fresh window is already running when you sit down.
- **Low-cost, isolated warm-ups**: a pinned cheap model, one turn, no tools, no session saved, run from an empty temp directory.

### Reliability

- **Live quota tracking**: reset decisions use fresh server quota snapshots; local logs are display context only.
- **Rate-limit guard**: failed checks and warm-ups back off exponentially instead of hammering the provider.
- **Quiet credentials**: background checks never raise a Keychain password dialog. After `claude auth login`, the app re-checks automatically within seconds.
- **Liveness watchdog**: if the app ever stops checking quota, the menu bar and popover say so instead of looking healthy.

### Everyday use

- **Manual controls**: refresh quota or warm a provider directly from the popover; collapse either provider card.
- **Right-click menu**: jump to stats or settings, set the diagnostics level, or quit.
- **History, notifications and updates**: recent checks, warm-ups and failures in Settings; optional reminders before a window resets and when a window is claimed; in-app update checks.
- **Launch at login**: runs quietly as a menu bar utility.
- **Statusline**: show live quota in Claude Code's status line, tmux or starship (see [Statusline](#statusline)).

## Is this allowed?

QuotaWarmer uses capacity you already pay for, through the official CLI you're already signed into. It never bypasses or raises your limits, never shares or uploads your credentials, and sends nothing at all for tools left on Monitor or Off. Providers may change their APIs at any time; if automated warm-up is ever disallowed, set a tool to Monitor and QuotaWarmer keeps tracking your quota.

## How It Works

Claude Code, Codex CLI, and Google Antigravity use rolling quota windows. If a window starts only when you remember to open the tool, part of the available time can be wasted.

QuotaWarmer keeps the app running in the menu bar and periodically checks quota state for monitored providers. For a tool set to Auto-warm, when a fresh reset is detected it runs a minimal warm-up command from an isolated temporary working directory:

```bash
claude --model haiku --effort low --settings '{"alwaysThinkingEnabled":false}' --safe-mode --strict-mcp-config --system-prompt 'Reply with one word.' --no-session-persistence --max-turns 1 --tools '' -p 'hi'
codex exec --model gpt-5.6-luna -c model_reasoning_effort="low" --skip-git-repo-check --ephemeral --ignore-user-config --ignore-rules 'hi'
antigravity --model gemini-4-hydrogen-low --disable-slash-commands --output-format json -p hi
```

All commands pin a bounded low-cost model and do not fall back to the user's default model. The Claude run skips your `CLAUDE.md`, MCP servers, skills and thinking, so a warm-up costs roughly 400 tokens. Codex ignores user configuration for this isolated run while continuing to use the existing Codex authentication.

**Google Antigravity** is optional and appears automatically when Antigravity is installed. When the Antigravity desktop app is open, QuotaWarmer reads quota and runs warm-ups over its local loopback Connect API (`~/.gemini/antigravity/daemon/hub_<port>.json`) and deletes the temporary conversation immediately after completion. When the desktop app is closed, QuotaWarmer automatically falls back to the Antigravity CLI (`agy` / `antigravity usage --json` for quota checks, and print-mode `-p hi` followed by `conversations clean -y <id>` for warm-ups) using your existing macOS Keychain session.

The warm-up model lists live in `Sources/QuotaWarmer/Resources/*-models.json`; if a provider rejects a model, the next one in the list is tried.

**Morning pre-warm** uses a daily `pmset repeat wakeorpoweron` schedule, so changing it asks for your administrator password once. Waking is best-effort on battery with the lid closed.

Local activity is scanned from:

```text
~/.claude/projects/*/*.jsonl
~/.codex/sessions/YYYY/MM/DD/*.jsonl
~/.gemini/antigravity*/conversations/*.db   (read-only, token counts only)
```

These logs help the UI show context, but stale local activity does not trigger automatic warm-ups.

Token costs shown in the popover are estimates using public API-equivalent rates, not actual Claude, ChatGPT or Google subscription charges. A period containing an unknown or unpriced model is marked unavailable instead of being reported as `$0.00`.

## Requirements

| Dependency | Requirement |
| --- | --- |
| macOS | 14.0 Sonoma or later |
| Xcode | 16+ for local builds |
| Claude Code | Installed and available on your shell `PATH` |
| Codex CLI | Installed and available on your shell `PATH` |
| Google Antigravity *(optional)* | `Antigravity.app` and/or Antigravity CLI (`agy` / `antigravity`) |

QuotaWarmer shows setup guidance on first launch if a required CLI is missing.

## Install

### Homebrew (recommended)

```bash
brew install --cask bcanozgur/tap/quotawarmer
```

Update later with `brew upgrade --cask quotawarmer`.

### Manual download

1. Download the latest `QuotaWarmer-<version>-universal.dmg` from [Releases](https://github.com/bcanozgur/quota-warmer/releases).
2. Open the DMG and drag **QuotaWarmer.app** to **Applications**.
3. Launch **QuotaWarmer** from Applications.

### First launch (Gatekeeper)

QuotaWarmer is ad-hoc signed but **not Apple-notarized**, so macOS quarantines it on
download. Clear the quarantine once after installing:

```bash
xattr -dr com.apple.quarantine "/Applications/QuotaWarmer.app"
```

…or right-click **QuotaWarmer.app** in Applications and choose **Open** the first time.

## Statusline

After every successful quota check, QuotaWarmer writes the live quota to
`~/Library/Application Support/QuotaWarmer/status.json` (per account: session and weekly
used/left percent, reset times, freshness, mode; never tokens or credentials).
`scripts/quotawarmer-statusline.sh` turns it into one line:

```text
Claude 58% left · 2h13m | Codex 18% used · 43m (stale 12m)
```

Each account uses its own left/used setting from the app. Data older than 5 minutes is marked
`(stale …)`, accounts set to Off are skipped, and the script always exits 0 (`QuotaWarmer: no data`
when the app hasn't written the file yet). It needs nothing beyond macOS.

Install the script:

```bash
mkdir -p ~/.local/bin && curl -fsSL https://raw.githubusercontent.com/bcanozgur/quota-warmer/main/scripts/quotawarmer-statusline.sh -o ~/.local/bin/quotawarmer-statusline.sh && chmod +x ~/.local/bin/quotawarmer-statusline.sh
```

**Claude Code** — add to `~/.claude/settings.json`:

```json
{
  "statusLine": {
    "type": "command",
    "command": "~/.local/bin/quotawarmer-statusline.sh --only claude"
  }
}
```

**tmux** — in `~/.tmux.conf`:

```text
set -g status-interval 30
set -g status-right '#(~/.local/bin/quotawarmer-statusline.sh --pinned)'
```

**starship** — in `~/.config/starship.toml`:

```toml
[custom.quota]
command = "~/.local/bin/quotawarmer-statusline.sh --only claude"
when = true
format = "[$output]($style) "
```

Options: `--only claude,codex.work` (tools or account ids), `--pinned` (accounts pinned to the
menu bar), `--weekly` (append `wk 31%`), `--mode used|remaining` (override the app setting),
`--stale-after SECONDS` (default 300), `--file PATH` (or `QUOTAWARMER_STATUS_FILE`).

The file's format is versioned by `schemaVersion` (currently 1); see
`Sources/QuotaWarmer/Models/QuotaStatus.swift`. Consumers should judge freshness from `fetchedAt`,
since the file is only rewritten when a check succeeds.

## URL Scheme, Shortcuts & Hotkey

**URL scheme** — `quotawarmer://` is read/open/refresh only. Any web page can open a URL, so
links can never send a warm-up or change a mode or setting; unknown actions and parameters are ignored.

```text
quotawarmer://open[?tab=main|history|settings]
quotawarmer://refresh[?provider=claude|codex|antigravity|<account key>]
```

`refresh` only polls monitored accounts, respects the rate-limit backoff, and is limited to once
per account per 30 s. Try it with `open "quotawarmer://refresh?provider=claude"`.

**Shortcuts / Spotlight** — QuotaWarmer provides App Intents: *Get Quota* (session/weekly used and
left %, reset times, freshness, for a chosen account), *Refresh Quota*, *Set Mode* (Off / Monitor /
Auto-warm), *Pause Auto-warm*, *Resume Auto-warm* and *Warm Up Now* (asks for confirmation, then uses
the same path as the popover's Warm button). Find them in the Shortcuts app under QuotaWarmer.

**Global hotkey** — Settings → Shortcuts. Off by default; opens the popover from anywhere
(default ⌃⌥Q once enabled). Uses a system hotkey, so no Accessibility permission is needed.

## Build From Source

Install XcodeGen, generate the project, and open it in Xcode:

```bash
brew install xcodegen
git clone https://github.com/bcanozgur/quota-warmer.git
cd quota-warmer
xcodegen generate
open QuotaWarmer.xcodeproj
```

CLI build:

```bash
xcodebuild -project QuotaWarmer.xcodeproj -scheme QuotaWarmer build
```

Build a local Release app, replace any existing `/Applications/QuotaWarmer.app`, clear quarantine, and launch it:

```bash
scripts/local-package.command
```

Run the regression suites (the same command CI runs):

```bash
swift test
```

The suites live in `Tests/RegressionTests/`:

- `Tests/RegressionTests/quota-extractor-regression.swift` — quota parsing, warm-up commands, cost estimates
- `Tests/RegressionTests/quota-display-regression.swift` — left/used display, bar colors, menu-bar text, theme cycle, wake-time input, `quotawarmer://` URL parsing, hotkey spec
- `Tests/RegressionTests/accounts-history-regression.swift` — multi-account identity, quota history, the `status.json` export

## Project Structure

```text
Sources/QuotaWarmer/
  Models/       Shared app and quota types
  Services/     Quota checks, scheduling, notifications, updates, warm-up commands
  Views/        SwiftUI menu bar label, popover, provider, and settings screens
  Assets.xcassets/
project.yml     XcodeGen project definition
Tests/         Regression suites (run with `swift test`; Package.swift is test-only)
scripts/       Packaging helpers, statusline script, model-catalog checker
```

## Release Process

Releases are cut automatically once CI is green on `main` (`auto-release.yml` bumps the version from commit subjects, tags, and runs `release-unsigned.yml`). Pushing a `vMAJOR.MINOR.PATCH` tag also runs `release-unsigned.yml`, which builds an ad-hoc signed (not notarized) DMG, publishes the GitHub Release with `latest.json`, and updates the Homebrew cask.

A signed + notarized build (`release.yml`) is manual-only and needs these repository secrets:

| Secret | Purpose |
| --- | --- |
| `APPLE_CERTIFICATE` | Base64-encoded Developer ID Application `.p12` |
| `APPLE_CERTIFICATE_PASSWORD` | Password for the `.p12` |
| `APPLE_SIGNING_IDENTITY` | Developer ID Application signing identity |
| `APPLE_ID` | Apple ID used for notarization |
| `APPLE_PASSWORD` | App-specific password for notarization |
| `APPLE_TEAM_ID` | Apple Developer Team ID |
| `KEYCHAIN_PASSWORD` | Temporary CI keychain password |

## License

MIT
