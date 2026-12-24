import SwiftUI
import UniformTypeIdentifiers

struct MainTabView: View {
    @EnvironmentObject var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Persisted (`AppSettings.overviewCollapsed`): a card the user collapsed
    // stays collapsed across popover opens, tab switches and relaunches.
    @State private var collapsedTools: Set<String> = Set(AppSettings.shared.overviewCollapsed)
    /// The row whose drag handle is being dragged (reordering).
    @State private var draggingTool: ProviderID?

    var body: some View {
        // Fixed, non-scrolling overview — only Settings scrolls.
        VStack(alignment: .leading, spacing: DS.Page.spacing) {
            PanelHeader(title: "QuotaWarmer") { automationControl }
            if let warning = appState.watcherStatusText { watcherWarning(warning) }
            if appState.globalPassive { pausedBanner }
            if !outcomeTools.isEmpty { statusCard }
            providerList
        }
        .padding(.horizontal, DS.Page.side)
        .padding(.top, DS.Page.top)
        .padding(.bottom, DS.Page.bottom)
        .reportsPanelHeight()
        .frame(maxHeight: .infinity, alignment: .top)
        .background(DS.C.bg)
    }

    /// Shown only when no quota check has succeeded recently (moved here from
    /// the removed footer strip).
    private func watcherWarning(_ text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10, weight: .semibold))
            Text(text)
                .font(.system(size: 11.5, weight: .semibold))
        }
        .foregroundStyle(DS.C.yellow)
        .help("QuotaWarmer hasn't completed a quota check recently — it may be offline or blocked.")
    }

    /// Auto-warm is paused globally (Settings → Checks, or Shortcuts). The
    /// header no longer carries the pause control, so the state stays visible here.
    private var pausedBanner: some View {
        HStack(spacing: 6) {
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 11, weight: .semibold))
            Text("Automatic warm-ups are paused")
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: 6)
            Button(action: { appState.globalPassive = false }) {
                Text("Resume")
                    .font(.system(size: 10.5, weight: .semibold))
                    .padding(.horizontal, 10)
                    .frame(height: 22)
                    .background(DS.C.surfaceHigh, in: Capsule())
                    .overlay(Capsule().stroke(DS.C.border, lineWidth: 1))
                    .foregroundStyle(DS.C.text)
            }
            .buttonStyle(PressableButtonStyle())
            .help("Resume automatic warmups")
        }
        .foregroundStyle(DS.C.yellow)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .dsCard()
    }

    /// Keep Awake as a labeled pill so it reads as a mode, not a plain button.
    /// The icon is filled and the label says On/Off (not color alone); the
    /// tooltip and VoiceOver value spell the state out.
    private var keepAwakeButton: some View {
        let on = appState.keepAwakeEnabled || appState.lidSleepDisabled
        let help: LocalizedStringKey = !on
            ? (appState.keepAwakeLidClosed
                ? "Keep Awake is off: the Mac sleeps and locks as usual. Click to keep it awake, lid closed too."
                : "Keep Awake is off: the Mac sleeps and locks as usual. Click to keep it awake.")
            : (appState.lidSleepDisabled
                ? "Keep Awake is on, lid closed too: this Mac won't sleep, even on battery. Click to turn it off."
                : "Keep Awake is on: this Mac won't sleep or lock. Click to turn it off.")
        // Same orange as the menu-bar frame (`AppDelegate.applyKeepAwakeFrame`),
        // so the two read as one state. Text stays in text colors for contrast.
        let orange = Color(nsColor: .systemOrange)
        let tint = on ? DS.C.text : DS.C.textSub
        return Button(action: { appState.setKeepAwake(!on) }) {
            HStack(spacing: 6) {
                Image(systemName: on ? "cup.and.saucer.fill" : "cup.and.saucer")
                    .font(.system(size: 12, weight: .semibold))
                Text("Keep Awake")
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize()
                Text(on ? "On" : "Off")
                    .font(.system(size: 10, weight: .bold))
                    .padding(.horizontal, 6)
                    .frame(height: 16)
                    .background((on ? orange : DS.C.textMuted).opacity(on ? 0.30 : 0.18), in: Capsule())
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(on ? orange.opacity(0.14) : DS.C.surfaceHigh, in: Capsule())
            .overlay(Capsule().stroke(on ? orange : DS.C.border, lineWidth: on ? 1.5 : 1))
            .contentShape(Capsule())
        }
        .buttonStyle(PressableButtonStyle())
        .disabled(appState.lidSleepBusy)
        .opacity(appState.lidSleepBusy ? 0.5 : 1)
        .help(help)
        .accessibilityLabel(Text("Keep Awake"))
        .accessibilityValue(Text(on ? "On" : "Off"))
    }

    private var automationControl: some View {
        let fetching = appState.providers.contains { appState.state(for: $0).isFetchingQuota }
        return HStack(spacing: 7) {
            keepAwakeButton
            // Double-arrow icon (the per-tool buttons use a single arrow) = "all".
            // While refreshing it stays the same icon, just dimmed and not clickable.
            // Quota only: `refreshQuotaManually` never warms up.
            IconButton(
                systemName: "arrow.triangle.2.circlepath",
                help: "Refresh every account's quota now (no warm-up)",
                size: 26,
                isDisabled: fetching,
                shortcut: "r"
            ) {
                Task {
                    await withTaskGroup(of: Void.self) { group in
                        for tool in appState.providers {
                            group.addTask { await appState.refreshQuotaManually(for: tool) }
                        }
                    }
                }
            }
            .opacity(fetching ? 0.4 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: fetching)
        }
    }

    /// One card per provider, so each reads as its own panel.
    private var providerList: some View {
        VStack(spacing: DS.Page.spacing) {
            ForEach(appState.providers) { tool in
                providerRow(tool)
                    .dsCard()
                    .onDrop(of: [.text], delegate: ProviderReorderDropDelegate(
                        target: tool,
                        dragging: $draggingTool,
                        animate: !reduceMotion,
                        move: { appState.moveProvider($0, onto: tool) }
                    ))
            }
        }
    }

    private func providerRow(_ tool: ProviderID) -> some View {
        let state = appState.state(for: tool)
        let collapsed = collapsedTools.contains(tool.storageKey)
        return VStack(alignment: .leading, spacing: collapsed ? 0 : 10) {
            // Tool name on the left, the same mode / refresh / pin controls on
            // the right (where the reference shows the plan badge).
            HStack(spacing: 6) {
                reorderHandle(tool)
                Button(action: { toggleCollapsed(tool) }) {
                    HStack(spacing: 6) {
                        Text(tool.shortName)
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(DS.C.text)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Image(systemName: collapsed ? "chevron.down" : "chevron.up")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(DS.C.textMuted)
                    }
                    // The label's natural bounds are just the glyphs — pad the
                    // hit area out to a comfortably tappable rectangle instead
                    // of relying on precise glyph-edge hits.
                    .padding(.vertical, 4)
                    .padding(.trailing, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
                .layoutPriority(1)
                .accessibilityLabel(Text(collapsed ? "Expand \(tool.shortName) section" : "Collapse \(tool.shortName) section"))
                Spacer(minLength: 6)
                ToolModeMenu(mode: state.mode, compact: true) { appState.setMode($0, for: tool) }
                    .fixedSize()
                QuotaDisplayModeToggle(mode: state.displayMode, toolName: tool.shortName) {
                    appState.toggleDisplayMode(for: tool)
                }
                IconButton(
                    systemName: state.isFetchingQuota ? "hourglass" : state.quotaBackoffActive ? "clock.arrow.circlepath" : "arrow.clockwise",
                    help: "Refresh \(tool.shortName) quota now",
                    size: 26,
                    // Only an in-flight fetch disables Refresh. Disabling it
                    // during a rate-limit backoff made the control dead for the
                    // whole retry window — which is exactly when the user wants
                    // to retry. `refreshQuotaManually` forces through it.
                    isDisabled: state.isFetchingQuota
                ) { Task { await appState.refreshQuotaManually(for: tool) } }
                menuBarPin(tool, state)
            }

            if !collapsed {
                if let issue = providerIssue(state) {
                    Text(issue)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(DS.C.red)
                        .fixedSize(horizontal: false, vertical: true)
                }

                windowRow(state, title: String(localized: "Session"), name: String(localized: "\(tool.shortName) 5-hour window"), metric: state.primaryMetric,
                          resetAt: state.resetAt, windowDuration: tool.windowDuration,
                          settling: state.sessionSettling)
                Rectangle()
                    .fill(DS.C.borderSoft)
                    .frame(height: 1)
                windowRow(state, title: String(localized: "Weekly"), name: String(localized: "\(tool.shortName) weekly window"), metric: state.weeklyMetric,
                          resetAt: state.weeklyMetric?.resetAt, windowDuration: tool.weeklyWindowDuration)
                if let credits = state.quotaSnapshot?.resetCredits, !credits.isEmpty {
                    Rectangle()
                        .fill(DS.C.borderSoft)
                        .frame(height: 1)
                    ResetCreditsRow(credits: credits, now: Date()) { await appState.useResetCredit($0, for: tool) }
                }
                if state.mode == .autoWarm {
                    AutoWarmStatusLine(toolState: state)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, collapsed ? 6 : 10)
    }

    /// Drag this to reorder the cards; the panel sidebar and menu bar follow.
    /// VoiceOver gets Move Up / Move Down actions instead of dragging.
    private func reorderHandle(_ tool: ProviderID) -> some View {
        let order = appState.providers
        let index = order.firstIndex(of: tool)
        return DragGripIcon()
            .frame(width: 16, height: 22)
            .contentShape(Rectangle())
            .help("Drag to reorder")
            .onDrag {
                draggingTool = tool
                return NSItemProvider(object: tool.storageKey as NSString)
            }
            .accessibilityElement()
            .accessibilityLabel(Text("Reorder \(tool.shortName)"))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: Text("Move Up")) {
                if let index, index > 0 { appState.moveProvider(tool, onto: order[index - 1]) }
            }
            .accessibilityAction(named: Text("Move Down")) {
                if let index, index + 1 < order.count { appState.moveProvider(tool, onto: order[index + 1]) }
            }
    }

    private func toggleCollapsed(_ tool: ProviderID) {
        let key = tool.storageKey
        if collapsedTools.contains(key) {
            collapsedTools.remove(key)
        } else {
            collapsedTools.insert(key)
        }
        AppSettings.shared.overviewCollapsed = collapsedTools.sorted()
    }

    private func windowRow(_ state: ToolState, title: String, name: String, metric: QuotaMetric?, resetAt: Date?, windowDuration: TimeInterval, settling: Bool = false) -> some View {
        let quotaLeft = metric?.remainingFraction ?? 0
        // A just-opened window the provider transiently reports as near-empty:
        // show the reset countdown but neither the bogus "0% left" nor the
        // "behind pace / runs out" alarm until the real number settles.
        let settlingActive = settling && metric != nil
        // An idle (not-yet-started) 5h window only carries a sliding "if you
        // started now" projection, not a real boundary — rendering it as
        // "Resets in 4h 56m" makes a window that hasn't opened look active. Drop
        // the projected reset so the row falls back to "Not started yet".
        let effectiveReset = metric?.isIdleFiveHourWindow == true ? nil : resetAt
        let leftText = ToolStatusCopy.quotaLeftText(for: state, metric: metric, settling: settlingActive)
        let pace = QuotaPace.compute(
            quotaLeft: settlingActive ? 1 : quotaLeft,
            resetAt: effectiveReset,
            windowDuration: windowDuration,
            now: Date(),
            measuredAt: state.quotaSnapshot?.fetchedAt,
            fallbackResetText: fallbackResetText(state, metric: metric)
        )
        return QuotaWindowRow(
            title: title,
            accessibilityName: name,
            hasMetric: metric != nil,
            quotaLeft: settlingActive ? (pace.timeLeftFraction ?? quotaLeft) : quotaLeft,
            leftText: leftText,
            pace: pace,
            refreshing: state.isFetchingQuota || settlingActive,
            statusColor: ToolStatusCopy.rowStatusColor(for: state, hasMetric: metric != nil),
            compact: true,
            displayMode: state.displayMode,
            settling: settlingActive
        )
    }

    private func fallbackResetText(_ state: ToolState, metric: QuotaMetric?) -> String {
        ToolStatusCopy.resetFallback(for: state, metric: metric)
    }

    private func providerIssue(_ state: ToolState) -> String? {
        ToolStatusCopy.providerIssue(for: state)
    }

    /// Minimal pin toggle: shows/hides this tool's quota in the menu bar,
    /// independent of whether warmup is active.
    private func menuBarPin(_ tool: ProviderID, _ state: ToolState) -> some View {
        Button(action: { appState.setMenuBarVisible(tool, !state.menuBarVisible) }) {
            Image(systemName: "menubar.rectangle")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(state.menuBarVisible ? DS.C.accent(tool) : DS.C.textMuted)
                .opacity(state.menuBarVisible ? 1.0 : 0.45)
        }
        .buttonStyle(PressableButtonStyle())
        .help(state.menuBarVisible ? "Showing in menu bar — click to hide" : "Hidden from menu bar — click to show")
        .accessibilityLabel(Text(state.menuBarVisible ? "Hide \(tool.shortName) from menu bar" : "Show \(tool.shortName) in menu bar"))
    }

    // MARK: - Last warm-up status card ("did it actually work?")

    private var outcomeTools: [ProviderID] {
        // Only show a row once an actual warm-up outcome exists. Mode is already
        // visible in each provider row (its colored dot + status text), so the
        // Auto-warm state no longer adds a card here — that previously made the
        // panel grow/shrink on every mode toggle and jolt the scroll position.
        appState.providers.filter { tool in
            if case .none = appState.state(for: tool).lastWarmupOutcome { return false }
            return true
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(outcomeTools) { tool in
                outcomeRow(tool)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dsCard()
    }

    private func outcomeRow(_ tool: ProviderID) -> some View {
        let state = appState.state(for: tool)
        let info = outcomeInfo(state.lastWarmupOutcome, mode: state.mode)
        return HStack(alignment: .center, spacing: 7) {
            StatusDot(color: info.color, size: 7)
            // One line per tool keeps the overview inside the fixed panel height.
            Text(tool.shortName)
                .font(.system(size: 11.5, weight: .bold))
                .foregroundStyle(DS.C.text)
            Text(info.message)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(DS.C.textSub)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(info.message)
            Spacer(minLength: 6)
            if info.showWarm {
                Button(action: { appState.activate(tool) }) {
                    Text("Warm")
                        .font(.system(size: 10.5, weight: .semibold))
                        .padding(.horizontal, 12)
                        .frame(height: 24)
                        .background(DS.C.accent(tool), in: Capsule())
                        .foregroundStyle(DS.C.onAccent)
                }
                .buttonStyle(PressableButtonStyle())
                .disabled(state.isWarming)
                .accessibilityLabel(Text("Warm \(tool.shortName) now"))
            }
        }
    }

    private func outcomeInfo(_ outcome: WarmupOutcome, mode: ToolMode) -> (color: Color, message: String, showWarm: Bool) {
        switch outcome {
        case .none:
            if mode == .autoWarm {
                return (DS.C.green, String(localized: "Auto-warm on — the next fresh window will be claimed automatically."), false)
            }
            return (DS.C.textMuted, String(localized: "No warm-up yet."), false)
        case .pending:
            return (DS.C.yellow, String(localized: "Warm-up sent — verifying the window opened…"), false)
        case .confirmed(let at, let resetAt):
            var message = String(localized: "Window claimed at \(shortClock(at))")
            if let resetAt, resetAt > Date() {
                let remaining = quotaDurationText(Int(resetAt.timeIntervalSinceNow))
                message += " · " + String(localized: "resets in \(remaining)")
            }
            return (DS.C.green, message, false)
        case .unverified(let sentAt, _):
            return (
                DS.C.yellow,
                String(localized: "Command sent at \(shortClock(sentAt)), but live quota did not confirm that the window opened."),
                true
            )
        case .failed(_, let reason):
            return (DS.C.red, String(localized: "Warm-up failed: \(reason)"), true)
        }
    }

    private func shortClock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

struct HistoryRow: View {
    let event: HistoryEvent

    var body: some View {
        HStack(alignment: .top, spacing: DS.Space.sm) {
            Text(time(event.timestamp))
                .font(DS.mono(10))
                .foregroundStyle(DS.C.textMuted)
                .frame(width: 45, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(DS.C.text)
                Text(event.detail)
                    .font(.system(size: 10))
                    .foregroundStyle(DS.C.textMuted)
                    .lineLimit(2)
            }
        }
    }

    private var title: String {
        if let tool = event.tool {
            return "\(tool.shortName): \(event.title)"
        }
        return event.title
    }

    private func time(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}

/// Six dots in a square: the drag handle on each overview card.
struct DragGripIcon: View {
    var body: some View {
        Grid(horizontalSpacing: 3, verticalSpacing: 3) {
            ForEach(0..<3, id: \.self) { _ in
                GridRow {
                    Circle().frame(width: 3, height: 3)
                    Circle().frame(width: 3, height: 3)
                }
            }
        }
        .foregroundStyle(DS.C.textMuted)
        .accessibilityHidden(true)
    }
}

/// Live reorder: as the dragged card passes over another, they swap places.
/// Only a drag that started on one of our handles (`dragging` set) reorders;
/// other text dragged in from elsewhere is refused.
struct ProviderReorderDropDelegate: DropDelegate {
    let target: ProviderID
    @Binding var dragging: ProviderID?
    let animate: Bool
    let move: (ProviderID) -> Void

    func validateDrop(info: DropInfo) -> Bool { dragging != nil }

    func dropEntered(info: DropInfo) {
        guard let dragging, dragging != target else { return }
        if animate {
            withAnimation(.easeInOut(duration: 0.15)) { move(dragging) }
        } else {
            move(dragging)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: dragging == nil ? .forbidden : .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        let accepted = dragging != nil
        dragging = nil
        return accepted
    }
}
