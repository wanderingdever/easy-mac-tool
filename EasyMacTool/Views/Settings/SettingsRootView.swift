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
        case .clipboard:
            return Binding(get: { settings.clipboardCapturingEnabled }, set: { value in
                guard settings.clipboardCapturingEnabled != value else { return }
                settings.clipboardCapturingEnabled = value
                ClipboardManager.shared.setCapturing(value)
            })
        case .systemMonitor:
            return Binding(get: { settings.systemMonitorEnabled }, set: { value in
                guard settings.systemMonitorEnabled != value else { return }
                settings.systemMonitorEnabled = value
                SystemMonitor.shared.setEnabled(value, interval: settings.monitorInterval)
            })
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
        .onReceive(NotificationCenter.default.publisher(for: .openSettings)) { _ in
            activateAndBringToFront()
        }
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

    /// Activates the app and brings the settings window to the front.
    private func activateAndBringToFront() {
        DispatchQueue.main.async {
            // 先激活 app，再显示窗口：确保首帧以正确外观渲染，避免
            // 偶发的「整页按钮全灰」渲染闪烁（此前先 orderFront 后 activate，
            NSApp.activate()
            // OverlayPanel.canBecomeMain=false、ClipboardPanel 同理、
            // MenuBarExtra 窗口也不能成为 main，因此设置窗口是唯一
            // canBecomeMain=true 的窗口，无需依赖标题字符串。
            for window in NSApp.windows where window.canBecomeMain {
                window.makeKeyAndOrderFront(nil)
            }
        }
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
