import SwiftUI
import AppKit

// Makes the hosting NSWindow transparent so our rounded corners don't bleed.
private struct WindowTransparencyConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = true
        }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

extension AppearanceMode {
    /// Applies the theme app-wide. `nil` hands control back to macOS, so the
    /// panel follows System Settings — including live light/dark switches.
    @MainActor
    func apply() {
        switch self {
        case .system: NSApp.appearance = nil
        case .light:  NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:   NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

enum AppTab: Hashable {
    case main
    case tool(ProviderID)
    case history
    case settings
}

struct MenuContent: View {
    @EnvironmentObject var appState: AppState
    @AppStorage(AppearanceMode.defaultsKey) private var appearanceRaw = AppearanceMode.system.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var appearance: AppearanceMode { AppearanceMode(rawValue: appearanceRaw) ?? .system }

    /// Content-driven height, never shorter than the sidebar's icons need;
    /// Settings and the not-yet-measured first frame fall back to the fixed height.
    private var panelHeight: CGFloat {
        AppState.panelHeight(forMeasured: appState.panelContentHeight, sidebarSlots: appState.sidebarSlotCount)
    }

    var body: some View {
        panel
            .frame(width: DS.totalWidth, height: panelHeight)
            .scaleEffect(DS.panelScale, anchor: .topLeading)
            .frame(
                width: DS.totalWidth * DS.panelScale,
                height: panelHeight * DS.panelScale,
                alignment: .topLeading
            )
            .clipShape(RoundedRectangle(cornerRadius: DS.R.xl, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DS.R.xl, style: .continuous)
                    .stroke(DS.C.border, lineWidth: 1)
            )
            .padding(2)
            .background(WindowTransparencyConfigurator())
            .onPreferenceChange(PanelHeightKey.self) { appState.panelContentHeight = $0 }
    }

    private var panel: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle()
                .fill(DS.C.border)
                .frame(width: 1)
            mainContent
        }
        .background(DS.C.bg)
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 6) {
            SidebarSlot(isSelected: appState.selectedTab == .main, help: "Overview", shortcut: "1") {
                appState.selectedTab = .main
            } icon: {
                Image(systemName: appState.selectedTab == .main ? "house.fill" : "house")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(appState.selectedTab == .main ? DS.C.ink : DS.C.textSub)
            }

            ForEach(appState.providers) { tool in
                SidebarToolItem(
                    tool: tool,
                    toolState: appState.state(for: tool),
                    isSelected: appState.selectedTab == .tool(tool)
                ) { appState.selectedTab = .tool(tool) }
            }

            Spacer()

            SidebarSlot(isSelected: appState.selectedTab == .history, help: "History", shortcut: "2") {
                appState.selectedTab = .history
            } icon: {
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(appState.selectedTab == .history ? DS.C.ink : DS.C.textSub)
            }

            // Theme: System → Light → Dark. The icon shows the current theme.
            SidebarSlot(isSelected: false, help: "Theme: \(appearance.label) — click for \(appearance.next.label)") {
                let next = appearance.next
                appearanceRaw = next.rawValue
                next.apply()
            } icon: {
                Image(systemName: appearance.symbolName)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(DS.C.textSub)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
            }

            SidebarSlot(isSelected: appState.selectedTab == .settings, help: "Settings", shortcut: "3") {
                appState.selectedTab = .settings
            } icon: {
                Image(systemName: "gearshape")
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(appState.selectedTab == .settings ? DS.C.ink : DS.C.textSub)
            }
        }
        .padding(.top, 14)
        .padding(.bottom, 14)
        .frame(width: DS.sidebarWidth)
        .background(DS.C.sidebar)
    }

    // MARK: - Main content

    @ViewBuilder
    private var mainContent: some View {
        if appState.showWelcomeGuide {
            WelcomeGuideView()
                .frame(width: DS.contentWidth)
                .frame(maxHeight: .infinity)
        } else {
            tabContent
        }
    }

    @ViewBuilder
    private var tabContent: some View {
        switch appState.selectedTab {
        case .main:
            MainTabView()
                .frame(width: DS.contentWidth)
                .frame(maxHeight: .infinity)
        case .tool(let id) where appState.toolStates[id] != nil:
            VStack(spacing: 0) {
                if appState.showOnboarding {
                    OnboardingView()
                        .transition(.opacity)
                }
                ToolTabView(
                    toolState: appState.state(for: id),
                    onSetMode: { appState.setMode($0, for: id) },
                    onActivate: { appState.activate(id) },
                    onRefresh: { Task { await appState.refreshQuotaManually(for: id) } }
                )
                .frame(width: DS.contentWidth)
                .frame(maxHeight: .infinity)
                .id(id)
            }
            .frame(width: DS.contentWidth)
            .frame(maxHeight: .infinity)
        case .tool:
            // The account behind this tab was removed.
            MainTabView()
                .frame(width: DS.contentWidth)
                .frame(maxHeight: .infinity)
        case .history:
            HistoryTabView()
                .frame(width: DS.contentWidth)
                .frame(maxHeight: .infinity)
        case .settings:
            SettingsTabView()
                .frame(width: DS.contentWidth)
                .frame(maxHeight: .infinity)
        }
    }
}

// MARK: - Sidebar items

/// One icon slot in the narrow left rail. Selected state is shown with a soft
/// rounded highlight (OpenUsage-style) rather than a colored bar; hover gives a
/// faint highlight. Holds any icon (SF Symbol or template provider glyph).
struct SidebarSlot<Icon: View>: View {
    let isSelected: Bool
    let help: LocalizedStringKey
    /// Optional ⌘-number key that selects this slot while the panel is focused.
    var shortcut: KeyEquivalent? = nil
    let action: () -> Void
    @ViewBuilder var icon: () -> Icon

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            icon()
                .frame(width: 38, height: 32)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(highlight)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .stroke(isSelected ? DS.C.borderFocus : Color.clear, lineWidth: 1)
                )
                .frame(width: DS.sidebarWidth, height: 36)
                // A bar on the rail's leading edge marks the selected slot (not
                // fill alone, which read too faintly against the sidebar).
                .overlay(alignment: .leading) {
                    if isSelected {
                        Capsule()
                            .fill(DS.C.ink)
                            .frame(width: 3, height: 20)
                            .accessibilityHidden(true)
                    }
                }
        }
        .buttonStyle(PressableButtonStyle())
        .modifier(OptionalKeyboardShortcut(key: shortcut))
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(Text(help))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var highlight: Color {
        if isSelected { return DS.C.surfaceHigh }
        if hovering { return DS.C.surfaceHigh }
        return .clear
    }
}

/// Provider glyph slot in the sidebar. Observes the tool so the icon dims when
/// the tool isn't being monitored. Keeps the Claude/Codex glyphs untouched.
struct SidebarToolItem: View {
    let tool: ProviderID
    @ObservedObject var toolState: ToolState
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        SidebarSlot(isSelected: isSelected, help: LocalizedStringKey(tool.shortName), action: action) {
            Image(tool.kind.glyphAssetName)
                .resizable()
                .renderingMode(.template)
                .scaledToFit()
                .frame(width: 19, height: 19)
                .foregroundStyle(isSelected ? DS.C.ink : DS.C.text)
                .opacity(toolState.isMonitored || toolState.isWarming || isSelected ? 1.0 : 0.55)
                .overlay(alignment: .bottomTrailing) {
                    if let badge = tool.badge {
                        AccountBadge(text: badge, color: DS.C.accent(tool.kind))
                            .offset(x: 6, y: 5)
                    }
                }
        }
    }
}

/// Initial of an added account, shown on its provider glyph so two Claude (or
/// Codex) accounts can be told apart at a glance.
struct AccountBadge: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text)
            .font(.system(size: 8, weight: .heavy, design: .rounded))
            .foregroundStyle(DS.C.onAccent)
            .frame(minWidth: 12, minHeight: 12)
            .background(color, in: Circle())
            .overlay(Circle().stroke(DS.C.sidebar, lineWidth: 1.5))
    }
}
