import AppKit
import CoreGraphics
import SwiftUI

struct WindowLayoutSettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    /// 全局录制互斥：同一时刻仅一个录制器可处于录制态。
    @State private var globalRecording = false

    var body: some View {
        // 动作列表扩展为全部可绑定动作后内容变长，需与截图/录屏设置页一致地滚动。
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Settings.contentSpacing) {
                if !settings.windowLayoutEnabled {
                    Label("窗口布局已关闭。开启右上角总开关后，布局快捷键、键盘径向菜单和拖拽吸附才会生效。", systemImage: "pause.circle")
                        .foregroundStyle(DesignTokens.Aurora.tint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                LayoutGuide()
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
            .foregroundStyle(DesignTokens.Aurora.muted)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Radial menu

    private var radialSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "键盘径向菜单", systemImage: "circle.grid.cross")
            SettingsCard(spacing: 10) {
                SettingsToggleRow(
                    title: "启用键盘触发",
                    description: "按住录制的键，移动指针选择布局，松开确认。鼠标组合在「鼠标与键盘」中设置。",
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
                caption("可录制单个按键、组合键或左右修饰键。单键会在所有应用中占用，建议选用不常用的功能键。")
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
            if !settings.windowLayoutEnabled { caption("录入的快捷键会保存，开启窗口布局后生效。") }
            // 按动作类别分组渲染（半屏 / 三分屏 / 四分屏与四角 / 通用）。
            ForEach(WindowLayoutAction.Category.allCases) { category in
                let actions = Self.shortcutActions(in: category)
                if !actions.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(category.title)
                            .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                            .foregroundStyle(DesignTokens.Aurora.muted)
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
                .foregroundStyle(DesignTokens.Aurora.tint)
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

/// Record a single key, a shortcut or a modifier-only chord.
private struct KeyTriggerRecorderView: View {
    @Binding var trigger: RadialKeyTrigger
    @Binding var isGlobalRecording: Bool

    @State private var isRecording = false
    @State private var monitor: Any?
    @State private var currentMods: UInt64 = 0
    @State private var rejection: String?
    @State private var recordingTimeout: Timer?

    var body: some View {
        HStack(spacing: 6) {
            recorderButton
            Button {
                rejection = nil
                trigger = .none
            } label: {
                Image(systemName: "arrow.counterclockwise")
            }
            .buttonStyle(.plain)
            .help("恢复默认键盘触发")
            .accessibilityLabel("恢复默认键盘触发")
            .disabled(isGlobalRecording || trigger.isNone)
            if let rejection { Text(rejection).font(.caption).foregroundStyle(.orange) }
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
            Text(isRecording ? "按下任意键…" : trigger.displayString)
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
                            ? AnyShapeStyle(DesignTokens.Aurora.accent)
                            : AnyShapeStyle(DesignTokens.Aurora.cardBorder),
                            lineWidth: isRecording ? 1.5 : 1
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("录制径向菜单触发键")
        .accessibilityValue(isRecording ? "正在录制" : trigger.displayString)
        .accessibilityHint(isRecording ? "按下键位或按住修饰键后松开以确认" : "按下后录制键位，Esc 取消")
        .onDisappear { stopRecording() }
    }

    private func startRecording() {
        guard monitor == nil else { return }
        if isGlobalRecording { return }
        isRecording = true
        isGlobalRecording = true
        currentMods = 0
        HotkeyManager.shared.beginRecording()
        rejection = nil
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { event in
            let held = UInt64(event.modifierFlags.rawValue) & ModifierBits.deviceMask
            if event.type == .keyDown {
                defer { stopRecording() }
                guard event.keyCode != 53 else { return nil }
                let settings = AppSettings.shared
                let flags = CGEventFlags(rawValue: held)
                if let reason = AppSettings.globalShortcutConflictDescription(
                    keyCode: event.keyCode, modifiers: flags, switcherShortcuts: settings.shortcuts,
                    clipboardShortcut: settings.clipboardShortcut, layoutShortcuts: settings.windowLayoutShortcuts,
                    excludingWindowShortcutID: nil, capture: settings.captureSettings) {
                    rejection = reason
                    return nil
                }
                let key = MouseRule(modifiers: held, trigger: .key, source: event.keyCode)
                let config = MouseCenter.shared.config
                if ([config.global] + config.exceptions).contains(where: { profile in
                    profile.resolvedRules.contains { $0.overlaps(key) }
                }) {
                    rejection = "已被键盘映射使用"
                    return nil
                }
                trigger = RadialKeyTrigger(modifiersRaw: held, keyCode: event.keyCode)
                return nil
            }
            if held != 0 {
                // Keep the largest chord when keys are released one by one.
                if held.nonzeroBitCount >= currentMods.nonzeroBitCount { currentMods = held }
            } else if currentMods != 0 {
                trigger = RadialKeyTrigger(modifiersRaw: currentMods)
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

struct LayoutGuide: View {
    @State private var action: WindowLayoutAction = .rightHalf
    private let items: [WindowLayoutAction] = [
        .topLeft, .topHalf, .topRight, .leftHalf, .fullScreen,
        .rightHalf, .bottomLeft, .bottomHalf, .bottomRight
    ]
    var body: some View {
        SettingsCard {
            HStack(spacing: 22) {
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(44)), count: 3), spacing: 5) {
                    ForEach(items) { item in
                        Button { action = item } label: {
                            LayoutGlyph(action: item).frame(width: 23, height: 16).frame(width: 44, height: 32)
                                .foregroundStyle(action == item ? DesignTokens.Aurora.tint : DesignTokens.Aurora.muted)
                                .background(action == item ? DesignTokens.Aurora.selected : DesignTokens.Aurora.pageBackground,
                                            in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain).help(item.displayName)
                        .accessibilityAddTraits(item == action ? .isSelected : [])
                    }
                }.frame(width: 148)
                RadialDial(center: CGPoint(x: 56, y: 56), activeAction: action)
                    .frame(width: 112, height: 112)
                VStack(alignment: .leading, spacing: 6) {
                    Text(action.displayName).font(.headline)
                    Text("点击左侧布局预览方向。鼠标映射独立生效。")
                        .foregroundStyle(DesignTokens.Aurora.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
