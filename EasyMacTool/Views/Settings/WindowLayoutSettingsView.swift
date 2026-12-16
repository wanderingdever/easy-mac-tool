import AppKit
import CoreGraphics
import SwiftUI

/// Window-layout settings (Aurora v2)：总开关 + 径向菜单 + 布局快捷键三张卡片。
struct WindowLayoutSettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    @ObservedObject private var radial = RadialLayoutController.shared
    /// 全局录制互斥：同一时刻仅一个录制器可处于录制态。
    @State private var globalRecording = false

    var body: some View {
        // 动作列表扩展为全部可绑定动作后内容变长，需与截图/录屏设置页一致地滚动。
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Settings.contentSpacing) {
                masterToggleSection
                radialSection
                draggingSection
                shortcutsSection
                Spacer(minLength: 0)
            }
            .padding(DesignTokens.Settings.contentPadding)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .background(DesignTokens.Aurora.pageBackground)
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .scaledSystemFont(DesignTokens.SettingsTypography.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Master toggle

    private var masterToggleSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "通用", systemImage: "gear")
            SettingsCard(spacing: 10) {
                SettingsToggleRow(
                    title: "启用窗口布局",
                    description: "通过快捷键或径向菜单快速排布当前窗口。关闭后不监听任何布局快捷键、零开销。",
                    isOn: $settings.windowLayoutEnabled
                )
            }
        }
    }

    // MARK: - Radial menu

    private var radialSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "径向菜单", systemImage: "circle.grid.cross")
            SettingsCard(spacing: 10) {
                SettingsToggleRow(
                    title: "启用径向菜单",
                    description: "短按保留中键点击。按住 180 毫秒呼出菜单，移动选择方向后松开排布窗口。",
                    isOn: $settings.windowLayoutRadialEnabled
                )
                SettingsRowDivider()
                HStack(alignment: .center, spacing: DesignTokens.Settings.formRowGap) {
                    Text("键盘触发")
                        .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                        .foregroundStyle(.primary)
                        .frame(width: DesignTokens.Settings.formLabelWidth, alignment: .leading)
                    KeyTriggerRecorderView(trigger: $settings.windowLayoutRadialKeyTrigger,
                                           isGlobalRecording: $globalRecording)
                    Spacer(minLength: 0)
                }
                caption("中心为全屏，四周为上下左右半屏与四角。纯点击（不移动鼠标）不会触发布局。")
                if settings.windowLayoutEnabled && settings.windowLayoutRadialEnabled {
                    caption(radial.tapReady ? "中键监听正常 · \(radial.middleStatus)" : "中键监听未就绪，请检查辅助功能授权。")
                    if let press = radial.lastMiddleButtonPress {
                        caption("最近中键按下 \(press.formatted(date: .omitted, time: .standard))")
                    }
                    caption("若按滚轮后未收到按钮 2，请检查 BetterMouse 或 Logi Options+ 的应用专属映射，设为标准中键。也可使用键盘触发。")
                }
            }
        }
    }

    // MARK: - Drag snapping

    private var draggingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "拖拽吸附", systemImage: "arrow.up.left.and.arrow.down.right")
            SettingsCard(spacing: 10) {
                SettingsToggleRow(
                    title: "拖动窗口到屏幕边缘时吸附",
                    description: "把窗口拖到屏幕边缘可吸附为半屏 / 三分 / 四角，并在落位前显示目标区域预览。需要同时开启上方「启用窗口布局」；关闭后不安装全局鼠标监听（零开销）。",
                    isOn: $settings.windowSnapEnabled
                )
            }
        }
    }

    // MARK: - Layout shortcuts

    private var shortcutsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "布局快捷键", systemImage: "keyboard")
            // 按动作类别分组渲染（半屏 / 三分屏 / 四分屏与四角 / 通用）。
            ForEach(WindowLayoutAction.Category.allCases) { category in
                let actions = Self.shortcutActions(in: category)
                if !actions.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(category.title)
                            .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 2)
                        SettingsCard(spacing: 0, contentInsets: Self.shortcutCardInsets) {
                            ForEach(Array(actions.enumerated()), id: \.element.rawValue) { index, action in
                                layoutActionRow(action: action)
                                if index < actions.count - 1 {
                                    SettingsRowDivider()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// 布局快捷键卡片的内边距（所有分组共用）。
    private static let shortcutCardInsets = EdgeInsets(
        top: DesignTokens.Settings.groupRowVPadding,
        leading: DesignTokens.Settings.groupRowHPadding,
        bottom: DesignTokens.Settings.groupRowVPadding,
        trailing: DesignTokens.Settings.groupRowHPadding
    )

    /// 设置页展示的全部布局动作（三分 / 四分 / 中间半屏 / 几乎最大化 / 居中 /
    /// 撤销 / 恢复初始 均可单独绑定；四角同时仍可经径向拨盘使用）。
    private static let allShortcutActions: [WindowLayoutAction] = WindowLayoutAction.allCases

    private static func shortcutActions(in category: WindowLayoutAction.Category) -> [WindowLayoutAction] {
        allShortcutActions.filter { $0.category == category }
    }

    private func layoutActionRow(action: WindowLayoutAction) -> some View {
        HStack(spacing: DesignTokens.Settings.formRowGap) {
            Image(systemName: validatedIcon(action))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(DesignTokens.Aurora.brandGradient)
                .frame(width: 22)
            Text(action.displayName)
                .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
            KeyRecorderView(
                shortcut: Binding(
                    get: { settings.windowLayoutShortcuts.first { $0.action == action }?.keyCombo ?? CaptureShortcut() },
                    set: { combo in
                        var updated = settings.windowLayoutShortcuts.filter { $0.action != action }
                        if !combo.isUnset {
                            updated.append(LayoutShortcut(action: action, keyCode: combo.keyCode, modifiers: combo.modifiers))
                        }
                        settings.windowLayoutShortcuts = updated
                    }
                ),
                validationMessage: { keyCode, modifiers in
                    settings.shortcutConflictMessage(keyCode: keyCode,
                                                           modifiers: modifiers,
                                                           excludingLayoutAction: action)
                },
                isGlobalRecording: $globalRecording
            )
        }
    }

    /// 校验 SF Symbol 可用性，不可用时回退占位符号（避免高版本才有的图标缺失）。
    private func validatedIcon(_ action: WindowLayoutAction) -> String {
        NSImage(systemSymbolName: action.systemImage, accessibilityDescription: nil) != nil
            ? action.systemImage
            : "rectangle.dashed"
    }

}

/// Records a modifier-hold trigger (with left/right awareness) for summoning
/// the radial menu. Click to arm, hold the desired modifier(s), then release;
/// the held modifier set is captured.
private struct KeyTriggerRecorderView: View {
    @Binding var trigger: RadialKeyTrigger
    @Binding var isGlobalRecording: Bool

    @State private var isRecording = false
    @State private var monitor: Any?
    @State private var currentMods: UInt64 = 0
    @State private var recordingTimeout: Timer?

    var body: some View {
        HStack(spacing: 6) {
            recorderButton
            Button {
                trigger = .none
            } label: {
                Image(systemName: "arrow.counterclockwise")
            }
            .buttonStyle(.plain)
            .help("恢复默认键盘触发")
            .accessibilityLabel("恢复默认键盘触发")
            .disabled(isGlobalRecording || trigger.isNone)
        }
    }

    private var recorderButton: some View {
        Button {
            if isRecording {
                stopRecording()
            } else {
                startRecording()
            }
        } label: {
            Text(isRecording ? "按住修饰键…" : trigger.displayString)
                .scaledSystemFont(DesignTokens.SettingsTypography.kbd, design: .monospaced)
                .tracking(0.6)
                .foregroundStyle(isRecording ? DesignTokens.Aurora.tint : DesignTokens.Colors.foreground)
                .frame(minWidth: 90)
                .padding(.vertical, 5)
                .padding(.horizontal, 14)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.Settings.navItemRadius + 2, style: .continuous)
                        .fill(DesignTokens.Aurora.cardSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Settings.navItemRadius + 2, style: .continuous)
                        .strokeBorder(
                            isRecording
                            ? AnyShapeStyle(DesignTokens.Aurora.brandGradient)
                            : AnyShapeStyle(DesignTokens.Aurora.cardBorder),
                            lineWidth: isRecording ? 1.5 : 1
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("录制径向菜单触发键")
        .accessibilityValue(isRecording ? "正在录制" : trigger.displayString)
        .accessibilityHint(isRecording ? "按住修饰键后松开以确认" : "按下后开始录制修饰键")
        .onDisappear { stopRecording() }
    }

    private func startRecording() {
        guard monitor == nil else { return }
        if isGlobalRecording { return }
        isRecording = true
        isGlobalRecording = true
        currentMods = 0
        HotkeyManager.shared.beginRecording()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged]) { event in
            let held = UInt64(event.modifierFlags.rawValue) & ModifierBits.deviceMask
            if held != 0 {
                currentMods = held
            } else if currentMods != 0 {
                // All modifiers released: confirm the captured set.
                trigger.modifiersRaw = currentMods
                currentMods = 0
                stopRecording()
            }
            return event
        }
        let timeout = Timer(timeInterval: 10, repeats: false) { _ in
            Task { @MainActor in stopRecording() }
        }
        RunLoop.main.add(timeout, forMode: .common)
        recordingTimeout = timeout
    }

    private func stopRecording() {
        recordingTimeout?.invalidate()
        recordingTimeout = nil
        if let monitor = monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        guard isRecording else { return }
        isRecording = false
        isGlobalRecording = false
        HotkeyManager.shared.endRecording()
    }
}
