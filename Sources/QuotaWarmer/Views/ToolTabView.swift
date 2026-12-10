import SwiftUI

struct ToolTabView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject var toolState: ToolState
    let onSetMode: (ToolMode) -> Void
    let onActivate: () -> Void
    let onRefresh: () -> Void

    /// Read fresh on every render, like the overview. AppState's 1 s UI timer
    /// re-renders this view while the panel is visible (and once on open). A
    /// view-local `Timer.publish` + `@State` clock froze here: the parent
    /// rebuilds this struct every second, each rebuild made a new publisher and
    /// `onReceive` resubscribed before it ever fired, so the countdown and pace
    /// stayed at the time the tab was opened until it was switched away and back.
    private var now: Date { Date() }

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Page.spacing) {
            header
            quotaCard
            if let issue = ToolStatusCopy.providerIssue(for: toolState) {
                Text(issue)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DS.C.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            AutoWarmStatusLine(toolState: toolState, now: now)
            if toolState.tool.kind.isCLI {
                tokenUsageSection
            }
            actions
        }
        .padding(.horizontal, DS.Page.side)
        .padding(.top, DS.Page.top)
        .padding(.bottom, DS.Page.bottom)
        .reportsPanelHeight()
        .frame(maxHeight: .infinity, alignment: .top)
        .background(DS.C.bg)
    }

    private var header: some View {
        PanelHeader(title: LocalizedStringKey(toolState.tool.shortName),
                    glyph: toolState.tool.kind.glyphAssetName) {
            if toolState.isFetchingQuota {
                Image(systemName: "hourglass")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(DS.C.textSub)
                    .accessibilityLabel(Text("Updating quota"))
            }
            activeControl
        }
    }

    /// Groups whose expanded state the user toggled (non-primary groups start
    /// collapsed; the primary group's model list too).
    @State private var expandedGroups: Set<String> = []

    /// Session + Weekly in one card, laid out exactly like the overview rows.
    /// A provider with separately limited model groups (Antigravity) gets one
    /// section per group: the primary group open, the others collapsed.
    @ViewBuilder
    private var quotaCard: some View {
        if let groups = toolState.quotaSnapshot?.groups, !groups.isEmpty {
            groupedQuotaCard(groups)
        } else {
            singleQuotaCard
        }
    }

    private func groupedQuotaCard(_ groups: [QuotaGroup]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                if index > 0 {
                    Rectangle().fill(DS.C.borderSoft).frame(height: 1)
                }
                groupSection(group)
            }
        }
        .padding(DS.Page.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dsCard()
    }

    private func groupSection(_ group: QuotaGroup) -> some View {
        let expanded = group.isPrimary || expandedGroups.contains(group.id)
        let modelsKey = "models:" + group.id
        let showModels = expandedGroups.contains(modelsKey)
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                // No animation: the panel window follows the content height, and an
                // animated height resizes the window every frame (its frame flickers).
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    let key = group.isPrimary ? modelsKey : group.id
                    if expandedGroups.contains(key) { expandedGroups.remove(key) } else { expandedGroups.insert(key) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: (group.isPrimary ? showModels : expanded) ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(DS.C.textMuted)
                        .frame(width: 10)
                    Text(group.name)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(DS.C.text)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if !expanded {
                        Text(groupSummary(group))
                            .font(DS.mono(10.5, weight: .medium))
                            .foregroundStyle(DS.C.textSub)
                            .lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(group.name))
            .accessibilityValue(Text(expanded ? String(localized: "Expanded") : groupSummary(group)))
            .help(group.isPrimary
                  ? String(localized: "Show the models that share this group's limits")
                  : String(localized: "Show this group's limits"))

            if expanded {
                if !group.models.isEmpty, group.isPrimary ? showModels : true {
                    Text(group.models.joined(separator: " · "))
                        .font(.system(size: 10.5))
                        .foregroundStyle(DS.C.textSub)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 16)
                }
                windowRow(
                    title: String(localized: "Session"),
                    accessibilityName: String(localized: "\(group.name) 5-hour window"),
                    metric: group.fiveHour,
                    resetAt: group.fiveHour?.resetAt,
                    windowDuration: toolState.tool.windowDuration
                )
                windowRow(
                    title: String(localized: "Weekly"),
                    accessibilityName: String(localized: "\(group.name) weekly window"),
                    metric: group.weekly,
                    resetAt: group.weekly?.resetAt,
                    windowDuration: toolState.tool.weeklyWindowDuration
                )
            }
        }
    }

    private func groupSummary(_ group: QuotaGroup) -> String {
        QuotaDisplay.groupSummary(
            fiveHour: group.fiveHour?.remainingFraction,
            weekly: group.weekly?.remainingFraction,
            mode: toolState.displayMode
        )
    }

    private var singleQuotaCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            windowRow(
                title: String(localized: "Session"),
                accessibilityName: String(localized: "\(toolState.tool.shortName) 5-hour window"),
                metric: toolState.primaryMetric,
                resetAt: toolState.resetAt,
                windowDuration: toolState.tool.windowDuration
            )
            Rectangle()
                .fill(DS.C.borderSoft)
                .frame(height: 1)
            windowRow(
                title: String(localized: "Weekly"),
                accessibilityName: String(localized: "\(toolState.tool.shortName) weekly window"),
                metric: toolState.weeklyMetric,
                resetAt: toolState.weeklyMetric?.resetAt,
                windowDuration: toolState.tool.weeklyWindowDuration
            )
            if let credits = toolState.quotaSnapshot?.resetCredits, !credits.isEmpty {
                Rectangle()
                    .fill(DS.C.borderSoft)
                    .frame(height: 1)
                ResetCreditsRow(credits: credits, now: now) { await appState.useResetCredit($0, for: toolState.tool) }
            }
        }
        .padding(DS.Page.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dsCard()
    }

    private func windowRow(
        title: String, accessibilityName: String, metric: QuotaMetric?, resetAt: Date?, windowDuration: TimeInterval
    ) -> some View {
        let quotaLeft = metric?.remainingFraction ?? 0
        let leftText = ToolStatusCopy.quotaLeftText(for: toolState, metric: metric)
        let pace = QuotaPace.compute(
            quotaLeft: quotaLeft,
            resetAt: resetAt,
            windowDuration: windowDuration,
            now: now,
            fallbackResetText: fallbackResetText(metric: metric)
        )
        return QuotaWindowRow(
            title: title,
            accessibilityName: accessibilityName,
            hasMetric: metric != nil,
            quotaLeft: quotaLeft,
            leftText: leftText,
            pace: pace,
            refreshing: toolState.isFetchingQuota,
            statusColor: ToolStatusCopy.rowStatusColor(for: toolState, hasMetric: metric != nil),
            compact: true,
            displayMode: toolState.displayMode
        )
    }

    private var tokenUsageSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Estimated API-equivalent cost")
                    .dsSectionLabel()
                Spacer(minLength: 8)
                if toolState.isFetchingTokenUsage {
                    Image(systemName: "hourglass")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(DS.C.textMuted)
                        .accessibilityLabel(Text("Updating cost estimate"))
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                tokenUsageRow("Today", usage: toolState.tokenUsageSummary?.today)
                tokenUsageRow("Yesterday", usage: toolState.tokenUsageSummary?.yesterday)
                tokenUsageRow("Last 30 Days", usage: toolState.tokenUsageSummary?.last30Days)
            }
        }
        .padding(DS.Page.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dsCard()
    }

    private func tokenUsageRow(_ title: LocalizedStringKey, usage: TokenUsageDay?) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(DS.C.textSub)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text(tokenUsageValue(usage))
                .font(DS.mono(11, weight: .semibold))
                .foregroundStyle(usage == nil ? DS.C.textMuted : DS.C.text)
                .lineLimit(1)
                .minimumScaleFactor(0.74)
        }
    }

    private func tokenUsageValue(_ usage: TokenUsageDay?) -> String {
        guard let usage else { return "--" }
        return "\(formatCost(usage.costUSD, partial: usage.partialCostUSD)) · \(formatTokenCount(usage.totalTokens))"
    }

    private func formatCost(_ value: Double?, partial: Double? = nil) -> String {
        guard let value else {
            // Some usage used an unpriced model: show the priced part as a floor.
            guard let partial else { return String(localized: "Unavailable") }
            return String(format: "$%.2f+", partial)
        }
        return String(format: "$%.2f", value)
    }

    private func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000_000 {
            return String(localized: "\(compactCount(count, divisor: 1_000_000_000))B tokens")
        }
        if count >= 1_000_000 {
            return String(localized: "\(compactCount(count, divisor: 1_000_000))M tokens")
        }
        if count >= 1_000 {
            return String(localized: "\(compactCount(count, divisor: 1_000))K tokens")
        }
        let number = Self.integerFormatter.string(from: NSNumber(value: count)) ?? "\(count)"
        return String(localized: "\(number) tokens")
    }

    private func compactCount(_ count: Int, divisor: Double) -> String {
        let scaled = Double(count) / divisor
        if scaled >= 10 {
            return "\(Int(scaled.rounded()))"
        }
        return trimmed(scaled)
    }

    private func trimmed(_ value: Double) -> String {
        let formatted = String(format: "%.1f", value)
        return formatted.hasSuffix(".0") ? String(formatted.dropLast(2)) : formatted
    }

    private func fallbackResetText(metric: QuotaMetric?) -> String {
        ToolStatusCopy.resetFallback(for: toolState, metric: metric)
    }

    private var activeControl: some View {
        ToolModeMenu(mode: toolState.mode, compact: true) { onSetMode($0) }
            .fixedSize()
    }

    private static let integerFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter
    }()

    private var actions: some View {
        HStack(spacing: 8) {
            Button(action: onActivate) {
                Label("Warm", systemImage: "bolt.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(height: 30)
                    .padding(.horizontal, 14)
                    .foregroundStyle(DS.C.onAccent)
                    .background(DS.C.accent(toolState.tool), in: Capsule())
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(toolState.isWarming)
            .accessibilityLabel(Text("Warm \(toolState.tool.shortName) now"))

            Button(action: onRefresh) {
                Label("Refresh", systemImage: toolState.isFetchingQuota ? "hourglass" : toolState.quotaBackoffActive ? "clock.arrow.circlepath" : "arrow.clockwise")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(height: 30)
                    .padding(.horizontal, 14)
                    .foregroundStyle(DS.C.textSub)
                    .background(DS.C.surfaceHigh, in: Capsule())
                    .overlay(Capsule().stroke(DS.C.border, lineWidth: 1))
            }
            .buttonStyle(PressableButtonStyle())
            // See MainTabView: a rate-limit backoff must not disable Refresh.
            .disabled(toolState.isFetchingQuota)
            .keyboardShortcut("r", modifiers: .command)
            .accessibilityLabel(Text("Refresh \(toolState.tool.shortName) quota now"))
        }
    }
}

struct LogEntryView: View {
    let entry: WarmupLog
    let accent: Color

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(Self.formatter.string(from: entry.timestamp))
                    .font(DS.mono(8))
                    .foregroundStyle(DS.C.textMuted)
                Text(entry.mode.uppercased())
                    .font(DS.mono(8, weight: .bold))
                    .foregroundStyle(accent)
                Text(entry.command)
                    .font(DS.mono(9))
                    .foregroundStyle(DS.C.textSub)
            }
            Text(entry.output)
                .font(DS.mono(9))
                .foregroundStyle(DS.C.textSub)
                .textSelection(.enabled)
                .lineLimit(6)
        }
        .padding(DS.Space.sm)
        .background(DS.C.bg, in: RoundedRectangle(cornerRadius: DS.R.sm))
        .overlay(RoundedRectangle(cornerRadius: DS.R.sm).stroke(DS.C.border))
    }
}

/// Off / Monitor / Auto-warm selector used in the tool tab and the main
/// provider rows. Rendered as a plain, always-visible button (a colored dot +
/// the mode label) that cycles through the three modes on click — deliberately
/// not a `Menu`, which renders unreliably inside the menu-bar popover.
struct ToolModeMenu: View {
    let mode: ToolMode
    var compact: Bool = false
    let onSelect: (ToolMode) -> Void

    var body: some View {
        Button(action: { onSelect(mode.next) }) {
            HStack(spacing: 5) {
                StatusDot(color: ToolModeMenu.color(mode), size: 7)
                Text(mode.label)
                    .font(.system(size: compact ? 10 : 12, weight: .semibold))
                    .foregroundStyle(DS.C.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .padding(.horizontal, compact ? 9 : 12)
            .frame(height: compact ? 26 : 28)
            .background(DS.C.surface, in: Capsule())
            .overlay(Capsule().stroke(ToolModeMenu.color(mode).opacity(0.5), lineWidth: 1))
        }
        .buttonStyle(PressableButtonStyle())
        .help("Mode: \(mode.label). Click to cycle Off → Monitor → Auto-warm.")
        .accessibilityLabel(Text("Mode: \(mode.label). Activate to change."))
    }

    static func color(_ mode: ToolMode) -> Color {
        switch mode {
        case .off:      return DS.C.textMuted
        case .monitor:  return DS.C.blue
        case .autoWarm: return DS.C.green
        }
    }
}
