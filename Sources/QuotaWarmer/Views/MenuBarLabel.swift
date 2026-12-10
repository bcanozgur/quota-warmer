import AppKit
import SwiftUI

/// Builds the menu-bar status-item image from `AppState`. Drives the AppKit
/// `NSStatusItem` button (see `AppDelegate`) — we use a plain status item rather
/// than `MenuBarExtra` so the icon supports both a left-click panel and a
/// right-click menu. Both pinned tools are composited into one `NSImage`.
@MainActor
enum MenuBarStatus {
    static func image(for appState: AppState) -> NSImage {
        let items = composeItems(appState)
        let image = items.isEmpty ? fallbackImage(appState) : MenuBarComposer.image(for: items)
        image.isTemplate = false
        return image
    }

    /// Keep Awake (or a lid-closed `disablesleep` still in effect) is on. The
    /// status item then gets an orange frame (`AppDelegate.applyKeepAwakeFrame`, which also
    /// narrows the item to the frame).
    static func keepAwakeOn(_ appState: AppState) -> Bool {
        appState.keepAwakeEnabled || appState.lidSleepDisabled
    }

    /// Everything the image depends on, as a string. Equal keys draw identical
    /// images, so the caller can skip rebuilding.
    static func contentKey(for appState: AppState) -> String {
        let items = composeItems(appState)
        let awake = keepAwakeOn(appState) ? "awake|" : ""
        guard !items.isEmpty else { return "\(awake)fallback|\(isHealthy(appState))" }
        return awake + items.map { item in
            "\(item.assetName)|\(item.text)|\(item.dotColor)|\(item.dimmed)"
        }.joined(separator: "||")
    }

    /// Spoken summary for the status item: the drawn image has no accessibility
    /// of its own, and the status dots are color-only without these words.
    static func accessibilityLabel(for appState: AppState) -> String {
        let items = composeItems(appState)
        let awake = keepAwakeOn(appState) ? ", " + String(localized: "Keep Awake on") : ""
        guard !items.isEmpty else {
            let summary = isHealthy(appState)
                ? String(localized: "all healthy") : String(localized: "needs attention")
            return "QuotaWarmer, \(summary)\(awake)"
        }
        return "QuotaWarmer, " + items.map(\.spoken).joined(separator: "; ") + awake
    }

    private static func isHealthy(_ appState: AppState) -> Bool {
        guard !appState.globalPassive, !appState.watcherStale else { return false }
        return appState.toolStates.values.allSatisfy { state in
            if !state.isMonitored { return true }
            return state.sourceHealth == .healthy && state.freshness == .fresh
        }
    }

    /// Tools the user has pinned to the menu bar, shown side by side. Order
    /// follows `AppState.providers` so the layout is stable.
    private static func visibleTools(_ appState: AppState) -> [ProviderID] {
        appState.providers.filter { appState.state(for: $0).menuBarVisible }
    }

    private static func composeItems(_ appState: AppState) -> [MenuBarComposer.Item] {
        visibleTools(appState).map { tool in
            let st = appState.state(for: tool)
            // Dim only when data is expired or unhealthy — stale (5–30min) is
            // recent enough with a 5-minute refresh interval and should not dim.
            let prominent = st.isWarming || (st.isMonitored && st.sourceHealth == .healthy
                && st.freshness != .expired && st.freshness != .unknown)

            // Idle 5h windows drop their sliding projected reset, rolled-over
            // windows report restored quota, and settling windows show only the
            // countdown — see `QuotaDisplay.menuBarText`. The percent follows
            // the tool's remaining/used display mode.
            let text = QuotaDisplay.menuBarText(
                QuotaDisplay.MenuBarInput(
                    isWarming: st.isWarming,
                    sessionSettling: st.sessionSettling,
                    timeUntilReset: st.timeUntilReset,
                    isIdleFiveHourWindow: st.primaryMetric?.isIdleFiveHourWindow == true,
                    primaryWindowRolledOver: st.primaryWindowRolledOver,
                    remainingFraction: st.primaryMetric?.remainingFraction
                ),
                mode: st.displayMode
            )

            return MenuBarComposer.Item(
                assetName: tool.kind.glyphAssetName,
                dotColor: nsStatusColor(for: st, appState: appState),
                // An added account is told apart from the default by its initial.
                text: tool.badge.map { "\($0) \(text)" } ?? text,
                spoken: "\(tool.shortName) \(text), \(spokenStatus(st, appState: appState))",
                // Neutral menu-bar-white text (the colored status dot conveys
                // state), not a saturated color.
                textColor: .white,
                dimmed: !prominent
            )
        }
    }

    /// Words for the state the dot color shows (same branches as `nsStatusColor`).
    private static func spokenStatus(_ state: ToolState, appState: AppState) -> String {
        if appState.globalPassive { return String(localized: "paused") }
        if !state.isMonitored { return String(localized: "off") }
        if state.sourceHealth == .healthy && state.freshness == .fresh {
            return state.mode == .monitor ? String(localized: "monitoring") : String(localized: "healthy")
        }
        if state.sourceHealth == .authFailure || state.sourceHealth == .unavailable {
            return String(localized: "needs attention")
        }
        return String(localized: "stale")
    }

    private static func nsStatusColor(for state: ToolState, appState: AppState) -> NSColor {
        // Off / globally-paused tools get a neutral gray dot so they no longer
        // look like an error (which is red).
        if appState.globalPassive || !state.isMonitored { return .systemGray }
        if state.sourceHealth == .healthy && state.freshness == .fresh {
            return state.mode == .monitor ? .systemBlue : .systemGreen
        }
        if state.sourceHealth == .authFailure || state.sourceHealth == .unavailable { return .systemRed }
        return .systemYellow
    }

    /// Shown when no tool is pinned to the menu bar: a flame glyph plus an
    /// overall-health dot, so the status item is never blank.
    private static func fallbackImage(_ appState: AppState) -> NSImage {
        let healthy = isHealthy(appState)
        let size = NSSize(width: 21, height: 18)
        return NSImage(size: size, flipped: false) { _ in
            let glyphRect = NSRect(x: 0, y: 1, width: 14, height: 14)
            if let flame = NSImage(systemSymbolName: "flame.fill", accessibilityDescription: nil) {
                let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
                let img = flame.withSymbolConfiguration(cfg) ?? flame
                img.draw(in: glyphRect, from: .zero, operation: .sourceOver, fraction: 1,
                         respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
                NSColor(calibratedRed: 0.90, green: 0.38, blue: 0.05, alpha: 1).setFill()
                glyphRect.fill(using: .sourceAtop)
            }
            let dot: CGFloat = 6
            let dotRect = NSRect(x: glyphRect.maxX + 1, y: (size.height - dot) / 2, width: dot, height: dot)
            (healthy ? NSColor.systemGreen : NSColor.systemRed).setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            return true
        }
    }
}

/// Draws one or more provider glyphs (white, with a colored status dot) plus
/// their quota text into a single NSImage for use as the menu-bar label.
private enum MenuBarComposer {
    struct Item {
        let assetName: String
        let dotColor: NSColor
        let text: String
        /// Words for VoiceOver, e.g. "Claude 46% left, healthy".
        let spoken: String
        let textColor: NSColor
        let dimmed: Bool
    }

    private static let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
    private static let height: CGFloat = 18
    private static let glyph: CGFloat = 15
    private static let glyphGap: CGFloat = 3
    private static let itemGap: CGFloat = 13
    /// Thin vertical line centered in the gap between two pinned tools.
    private static let separatorWidth: CGFloat = 1
    private static let separatorHeight: CGFloat = 12

    static func image(for items: [Item]) -> NSImage {
        var widths: [CGFloat] = []
        var total: CGFloat = 0
        for (index, item) in items.enumerated() {
            var w = glyph
            let tw = textWidth(item.text)
            if tw > 0 { w += glyphGap + tw }
            widths.append(w)
            total += w
            if index < items.count - 1 { total += itemGap }
        }
        total = max(total, glyph)

        let size = NSSize(width: ceil(total), height: height)
        let image = NSImage(size: size, flipped: false) { _ in
            var x: CGFloat = 0
            for (index, item) in items.enumerated() {
                draw(item, at: x)
                x += widths[index] + itemGap
                if index < items.count - 1 { drawSeparator(centeredAt: x - itemGap / 2) }
            }
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func drawSeparator(centeredAt midX: CGFloat) {
        let rect = NSRect(
            x: (midX - separatorWidth / 2).rounded(),
            y: (height - separatorHeight) / 2,
            width: separatorWidth,
            height: separatorHeight
        )
        NSColor.white.withAlphaComponent(0.35).setFill()
        rect.fill()
    }

    private static func textWidth(_ text: String) -> CGFloat {
        guard !text.isEmpty else { return 0 }
        return ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    private static func draw(_ item: Item, at originX: CGFloat) {
        let alpha: CGFloat = item.dimmed ? 0.6 : 1.0
        let logoRect = NSRect(x: originX, y: (height - glyph) / 2, width: glyph, height: glyph)

        if let source = NSImage(named: item.assetName) {
            source.draw(
                in: logoRect,
                from: .zero,
                operation: .sourceOver,
                fraction: alpha,
                respectFlipped: true,
                hints: [.interpolation: NSImageInterpolation.high]
            )
            // Recolor the monochrome glyph to white, preserving its alpha.
            NSColor.white.withAlphaComponent(alpha).setFill()
            logoRect.fill(using: .sourceAtop)
        }

        // Status dot at the glyph's bottom-right corner.
        let dot: CGFloat = 5.5
        let dotRect = NSRect(x: logoRect.maxX - dot + 1, y: logoRect.minY - 0.5, width: dot, height: dot)
        item.dotColor.withAlphaComponent(alpha).setFill()
        NSBezierPath(ovalIn: dotRect).fill()
        NSColor.controlBackgroundColor.withAlphaComponent(0.9 * alpha).setStroke()
        let ring = NSBezierPath(ovalIn: dotRect.insetBy(dx: -0.5, dy: -0.5))
        ring.lineWidth = 0.75
        ring.stroke()

        guard !item.text.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: item.textColor.withAlphaComponent(alpha)
        ]
        let textSize = (item.text as NSString).size(withAttributes: attrs)
        let textY = (height - textSize.height) / 2
        (item.text as NSString).draw(
            at: NSPoint(x: logoRect.maxX + glyphGap, y: textY),
            withAttributes: attrs
        )
    }
}
