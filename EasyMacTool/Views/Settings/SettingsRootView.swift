import AppKit
import SwiftUI

struct SettingsRootView: View {
    enum Section: String, CaseIterable, Identifiable {
        case windowSwitcher = "窗口切换"
        case windowLayout = "窗口布局"
        case mouse = "鼠标与键盘"
        case clipboard = "剪切板"
        case capture = "截图录屏"
        case systemMonitor = "系统监控"
        case permissions = "权限"
        case about = "关于"
        var id: String { rawValue }
    }

    @EnvironmentObject private var settings: AppSettings
    @State private var selection: Section

    init(initial: Section = .windowSwitcher) {
        _selection = State(initialValue: initial)
    }

    private var master: Binding<Bool>? {
        switch selection {
        case .windowSwitcher: return $settings.windowSwitcherEnabled
        case .windowLayout: return $settings.windowLayoutEnabled
        case .clipboard: return $settings.clipboardCapturingEnabled
        case .systemMonitor: return $settings.systemMonitorEnabled
        default: return nil
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 28, height: 28)
                Text("EasyMacTool").font(.system(size: 15, weight: .semibold))
                Text("v" + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""))
                    .font(.callout).foregroundStyle(DesignTokens.Aurora.muted)
                Spacer()
            }
            .padding(.leading, 88)
            .frame(height: 48)
            .background(DesignTokens.Aurora.cardSurface)
            HStack(spacing: 0) {
                sidebar
                VStack(spacing: 0) {
                    HStack {
                        Text(selection.rawValue)
                            .scaledSystemFont(DesignTokens.SettingsTypography.pageTitle, weight: .bold)
                        Spacer()
                        if selection == .mouse {
                            MouseMasterSwitch()
                        } else if let master {
                            Toggle("启用" + selection.rawValue, isOn: master)
                                .labelsHidden().toggleStyle(MasterSwitchStyle())
                        }
                    }
                    .padding(.horizontal, 24).padding(.top, 18)
                    detail.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
        }
        .foregroundStyle(DesignTokens.Colors.foreground)
        .tint(DesignTokens.Aurora.accent)
        .background(DesignTokens.Aurora.pageBackground)
        .frame(minWidth: 760, minHeight: 520)
        .ignoresSafeArea(.container, edges: .top)
        .background(SceneWindowReader { SettingsWindowSession.shared.attach($0) })
        // 权限缺失时跳转到「权限设置」section，让用户立即看到各项权限状态。
        .onReceive(NotificationCenter.default.publisher(for: .focusPermissionSection)) { _ in
            selection = .permissions
        }
        // 从菜单栏「系统监控」入口定位到系统监控 section。
        .onReceive(NotificationCenter.default.publisher(for: .focusSystemMonitorSection)) { _ in
            selection = .systemMonitor
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            VStack(spacing: 3) {
                ForEach(Section.allCases) { section in
                    SidebarNavItem(
                        section: section,
                        isSelected: selection == section,
                        iconName: iconName(for: section)
                    ) {
                        selection = section
                    }
                }
            }
            .padding(.horizontal, 10)

            Spacer(minLength: 0)

        }
        .padding(.top, 20)
        .frame(width: DesignTokens.Settings.sidebarWidth)
        .background(DesignTokens.Aurora.sidebarBackground)
    }

    @ViewBuilder
    private var detail: some View {
        switch selection {
        case .windowSwitcher:
            WindowSwitcherSettingsView()
        case .windowLayout:
            WindowLayoutSettingsView()
        case .mouse:
            MouseSettingsView()
        case .clipboard:
            ClipboardSettingsView()
        case .capture:
            CaptureSettingsView()
        case .systemMonitor:
            SystemMonitorSettingsView()
        case .permissions:
            PermissionsSettingsView()
        case .about:
            AboutView()
        }
    }

    private func iconName(for section: Section) -> String {
        switch section {
        case .windowSwitcher: return "square.grid.2x2"
        case .windowLayout: return "rectangle.split.2x2"
        case .mouse: return "computermouse"
        case .clipboard: return "list.clipboard"
        case .capture: return "camera.viewfinder"
        case .systemMonitor: return "gauge"
        case .permissions: return "shield"
        case .about: return "info"
        }
    }

}

/// Resolve the hosting window without replacing SwiftUI's window delegate.
struct SceneWindowReader: NSViewRepresentable {
    let attach: (NSWindow) -> Void

    final class Reader: NSView {
        var attach: ((NSWindow) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { attach?(window) }
        }
    }

    func makeNSView(context: Context) -> Reader {
        let reader = Reader()
        reader.attach = attach
        return reader
    }
    func updateNSView(_ view: Reader, context: Context) {}
}

@MainActor
final class SettingsWindowSession: NSObject {
    static let shared = SettingsWindowSession()
    weak var menuWindow: NSWindow?
    private weak var window: NSWindow?
    private var focusedID: CGWindowID?

    func open(using openWindow: OpenWindowAction) {
        dismissMenu()
        // Promote before ordering the scene so macOS installs our menu.
        if NSApp.activationPolicy() == .accessory { NSApp.setActivationPolicy(.regular) }
        if NSApp.isHidden { NSApp.unhide(nil) }
        NSApp.activate(ignoringOtherApps: true)
        openWindow(id: "settings")
        DispatchQueue.main.async { [weak self] in
            guard NSApp.activationPolicy() == .regular, let window = self?.window else { return }
            if window.isMiniaturized { window.deminiaturize(nil) }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.attachedSheet?.makeKey()
            self?.recordFocus()
        }
    }

    private func dismissMenu() {
        guard let menuWindow, menuWindow.isVisible else { return }
        // Directly ordering out MenuBarExtra leaves SwiftUI's toggle open.
        // Press only our main item through local AppKit (no global AX events).
        let bar = NSApp.accessibilityExtrasMenuBar() as? NSAccessibilityProtocol
        let items = bar?.accessibilityChildren()?.compactMap { $0 as? NSAccessibilityProtocol } ?? []
        let icon = items.first { $0.accessibilityTitle() == BlackEMenuBarIcon.menuTitle }
        let target = icon ?? (items.count == 1 ? items.first : nil)
        _ = target?.accessibilityPerformPress()
        if menuWindow.isVisible { menuWindow.close() }
    }

    func attach(_ window: NSWindow) {
        guard self.window !== window else { return }
        if let focusedID { AppUsageTracker.shared.forgetSettingsWindow(focusedID) }
        focusedID = nil
        let center = NotificationCenter.default
        center.removeObserver(self)
        self.window = window
        center.addObserver(self, selector: #selector(becameKey),
                           name: NSWindow.didBecomeKeyNotification, object: window)
        center.addObserver(self, selector: #selector(closing),
                           name: NSWindow.willCloseNotification, object: window)
        if window.isKeyWindow { scheduleFocus(window) }
    }

    @objc private func becameKey(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        scheduleFocus(window)
    }

    private func scheduleFocus(_ window: NSWindow) {
        // Skip the transient scene that AppDelegate closes on launch.
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window, self.window === window, window.isKeyWindow else { return }
            if NSApp.activationPolicy() == .accessory { NSApp.setActivationPolicy(.regular) }
            self.recordFocus()
        }
    }

    func recordFocus() {
        guard let window, window.isKeyWindow, window.windowNumber > 0,
              !window.isMiniaturized, NSApp.isActive else { return }
        let id = CGWindowID(window.windowNumber)
        focusedID = id
        AppUsageTracker.shared.recordSettingsFocus(id)
    }

    @objc private func closing(_ notification: Notification) {
        if let focusedID { AppUsageTracker.shared.forgetSettingsWindow(focusedID) }
        focusedID = nil
        // Hiding and minimizing keep the Dock icon. Only closing removes it.
        if NSApp.activationPolicy() == .regular { NSApp.setActivationPolicy(.accessory) }
    }
}

/// 选中/悬停切换使用统一 Aurora 过渡动画。
private struct SidebarNavItem: View {
    let section: SettingsRootView.Section
    let isSelected: Bool
    let iconName: String
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button {
            action()
        } label: {
            HStack(spacing: DesignTokens.Settings.navItemGap) {
                Image(systemName: iconName)
                    .font(.system(size: DesignTokens.Settings.navItemIconSize, weight: .medium))
                    .frame(width: DesignTokens.Settings.navItemIconSize,
                           height: DesignTokens.Settings.navItemIconSize)
                Text(section.rawValue)
                    .scaledSystemFont(DesignTokens.SettingsTypography.navItem,
                                      weight: isSelected ? .semibold : .regular)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(isSelected ? DesignTokens.Aurora.tint : DesignTokens.Colors.foreground)
            .padding(.vertical, DesignTokens.Settings.navItemVPadding)
            .padding(.horizontal, DesignTokens.Settings.navItemHPadding)
            .frame(minHeight: DesignTokens.Settings.navItemHeight)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Settings.navItemRadius + 2, style: .continuous)
                    .fill(backgroundFill)
            )
            .contentShape(Rectangle())
            .animation(reduceMotion ? nil : DesignTokens.Aurora.standard, value: isSelected)
            .animation(reduceMotion ? nil : DesignTokens.Aurora.standard, value: isHovered)
            .auroraHover($isHovered, animated: false)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .accessibilityLabel(section.rawValue)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var backgroundFill: AnyShapeStyle {
        if isSelected {
            return AnyShapeStyle(DesignTokens.Aurora.selected)
        } else if isHovered {
            return AnyShapeStyle(Color.primary.opacity(0.06))
        } else {
            return AnyShapeStyle(.clear)
        }
    }
}

private struct MouseMasterSwitch: View {
    @ObservedObject private var center = MouseCenter.shared
    var body: some View {
        Toggle("启用鼠标与键盘", isOn: $center.config.enabled).labelsHidden().toggleStyle(MasterSwitchStyle())
    }
}
