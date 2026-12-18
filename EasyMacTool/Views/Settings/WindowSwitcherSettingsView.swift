import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// 顶部「多屏幕」全局卡片 + 下方「快捷键」master-detail 卡片。
/// 柔和阴影），与剪切板、权限页保持一致的视觉语言。
struct WindowSwitcherSettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    @State private var selectedShortcutID: ShortcutConfig.ID?
    /// 多屏幕分段的本地状态：避免直接在视图更新阶段写回 @Published 触发
    /// "Publishing changes from within view updates" 警告，改由 onChange 写回。
    @State private var displayTarget: AppSettings.DisplayTarget = .active
    @State private var globalRecording = false
    @State private var stacked = false
    @State private var presetConflict: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Settings.contentSpacing) {
                SwitcherSample(size: settings.shortcuts.first { $0.id == selectedShortcutID }?.previewSize ?? .medium)
                globalToggleSection
                switcherDisplaySection
                displayTargetSection
                shortcutSection
            }
            .padding(DesignTokens.Settings.contentPadding)
            .frame(maxWidth: .infinity, alignment: .top)
            .onAppear {
                displayTarget = settings.displayTarget
                selectFirstShortcutIfNeeded()
            }
            .onChange(of: displayTarget) { _, newValue in
                settings.displayTarget = newValue
            }
            .onChange(of: selectedShortcutID) { _, newValue in
                if newValue == nil {
                    selectedShortcutID = settings.shortcuts.first?.id
                }
            }
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 720 } action: { stacked = $0 }
        .scrollIndicators(.hidden)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(DesignTokens.Aurora.pageBackground)
    }

    // MARK: - Global toggle

    /// 窗口切换功能全局开关：关闭后所有窗口切换快捷键恢复系统原生行为。
    private var globalToggleSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "切换行为", systemImage: "rectangle.on.rectangle")
            SettingsCard(spacing: 10) {
                SettingsToggleRow(
                    title: "悬停自动选中",
                    description: "鼠标悬停到缩略图上时直接移动键盘选中项，点击仍然立即激活。",
                    isOn: $settings.mouseHoverSelects
                )
                SettingsToggleRow(
                    title: "触控板滑动切换",
                    description: settings.windowSwitcherEnabled
                        ? "三指左右滑动呼出切换器，已打开时滑动切换选中项。"
                        : "窗口切换已关闭，开启右上角总开关后手势才会生效。",
                    isOn: $settings.trackpadSwipeEnabled
                )
                Picker("展示模式", selection: $settings.switcherStyle) {
                    ForEach(AppSettings.SwitcherStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 360, alignment: .leading)
            }
        }
    }

    // MARK: - Display (global)

    /// 「显示」分区：状态角标 / 大预览 / 标题省略位置（全局，方案 2.6）。
    private var switcherDisplaySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "显示", systemImage: "eye")
            SettingsCard(spacing: 10) {
                SettingsToggleRow(
                    title: "显示窗口状态角标",
                    description: "在缩略图上显示 Space 编号、隐藏、全屏、最小化角标。",
                    isOn: $settings.switcherStatusBadgesEnabled
                )
                SettingsToggleRow(
                    title: "悬停显示大预览",
                    description: "在切换器另一侧显示当前选中窗口的大预览面板。",
                    isOn: $settings.switcherLargePreviewEnabled
                )
                Picker("标题省略位置", selection: $settings.switcherTitleTruncation) {
                    ForEach(AppSettings.SwitcherTitleTruncation.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 360, alignment: .leading)
            }
        }
    }

    // MARK: - Multi-screen target (global)

    private var displayTargetSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "多屏幕", systemImage: "display")
            SettingsCard(spacing: 10) {
                // 与「预览图大小」的 segmented Picker 一致：非空 label + .labelsHidden()，
                // 不包 HStack，直接放在 VStack(.leading) 里顶格，避免前导空格。
                Picker("显示于", selection: $displayTarget) {
                    ForEach(AppSettings.DisplayTarget.allCases) { target in
                        Text(target.displayName).tag(target)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 480, alignment: .leading)
                Text("切换窗口面板在哪个屏幕弹出。当前：\(settings.displayTarget.displayName)")
                    .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                    .foregroundStyle(DesignTokens.Aurora.muted)
            }
        }
    }

    // MARK: - Shortcuts

    private var shortcutSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "快捷键", systemImage: "keyboard")

            // 快捷键详情直接展开：右侧不再内嵌滚动视图，整页由外层
            // ScrollView 承接，避免卡片高度被压死并出现内部滚动条。
            let layout = stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            layout {
                shortcutListColumn.frame(width: stacked ? nil : 220)
                Rectangle()
                    .fill(DesignTokens.Aurora.insetSeparator)
                    .frame(width: stacked ? nil : 1, height: stacked ? 1 : nil)
                shortcutDetail.frame(maxWidth: .infinity)
            }
            .frame(minHeight: 360)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .auroraSettingsCard()
        }
    }

    /// Left column: the shortcut list on top, add/delete buttons at the bottom
    /// 略深的表面，与右侧详情形成层次。
    private var shortcutListColumn: some View {
        VStack(spacing: 0) {
            shortcutList
            Spacer(minLength: 0)
            SettingsRowDivider()
            // Toolbar with + / − buttons at the bottom, like macOS settings.
            HStack(spacing: 4) {
                ShortcutToolbarButton(icon: "plus", accessibilityLabel: "添加快捷键") {
                    let modifiers: CGEventFlags = [.maskCommand, .maskAlternate]
                    let conflict = settings.shortcutConflictMessage(keyCode: 0x30, modifiers: modifiers)
                    var new = ShortcutConfig(name: nextShortcutName(),
                                             keyCode: KeyComboFormatter.unboundKeyCode,
                                             modifiers: [])
                    if conflict == nil {
                        new.keyCombo = CaptureShortcut(keyCode: 0x30, modifiers: modifiers)
                    }
                    settings.shortcuts.append(new)
                    selectedShortcutID = new.id
                }
                ShortcutToolbarButton(icon: "minus",
                                      accessibilityLabel: "删除快捷键",
                                      disabled: !canDeleteSelected) {
                    deleteSelectedShortcut()
                }
                if !missingPresets.isEmpty {
                    ShortcutToolbarButton(icon: "arrow.counterclockwise",
                                          accessibilityLabel: "补回内置快捷键",
                                          disabled: globalRecording) {
                        restoreMissingPresets()
                    }
                }
                Spacer()
            }
            .padding(6)
        }
        .background(Color.primary.opacity(0.025))
        .alert("无法恢复默认快捷键", isPresented: Binding(
            get: { presetConflict != nil },
            set: { if !$0 { presetConflict = nil } }
        )) {
            Button("好", role: .cancel) {}
        } message: {
            Text(presetConflict ?? "")
        }
    }

    private var missingPresets: [ShortcutConfig] {
        ShortcutConfig.defaults.filter { preset in
            if preset.isDefault { return !settings.shortcuts.contains(where: \.isDefault) }
            return !settings.shortcuts.contains(where: \.isSecondaryPreset)
        }
    }

    private func restoreMissingPresets() {
        let presets = missingPresets
        for preset in presets {
            if let message = settings.shortcutConflictMessage(keyCode: preset.keyCode, modifiers: preset.modifiers) {
                presetConflict = "\(preset.displayString)：\(message)"
                return
            }
        }
        settings.shortcuts.append(contentsOf: presets)
        selectedShortcutID = presets.first?.id
    }

    private var shortcutList: some View {
        VStack(spacing: 4) {
            ForEach(settings.shortcuts) { shortcut in
                ShortcutItemView(
                    shortcut: shortcut,
                    isSelected: selectedShortcutID == shortcut.id
                ) {
                    selectedShortcutID = shortcut.id
                }
            }
        }
        .padding(6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var canDeleteSelected: Bool {
        guard let id = selectedShortcutID,
              let shortcut = settings.shortcuts.first(where: { $0.id == id }) else { return false }
        return !shortcut.isDefault
    }

    private func deleteSelectedShortcut() {
        guard let id = selectedShortcutID,
              let index = settings.shortcuts.firstIndex(where: { $0.id == id }),
              !settings.shortcuts[index].isDefault else { return }
        settings.shortcuts.remove(at: index)
        let newIndex = min(index, settings.shortcuts.count - 1)
        selectedShortcutID = settings.shortcuts.indices.contains(newIndex)
            ? settings.shortcuts[newIndex].id
            : settings.shortcuts.first?.id
    }

    private func nextShortcutName() -> String {
        let existing = Set(settings.shortcuts.map(\.name))
        var suffix = 2
        while existing.contains("快捷键 \(suffix)") { suffix += 1 }
        return "快捷键 \(suffix)"
    }

    @ViewBuilder
    private var shortcutDetail: some View {
        if settings.shortcuts.contains(where: { $0.id == selectedShortcutID }) {
            // P2: get/set 均按 id 定位元素——原先闭包捕获构造时的 index，
            // 数组在两次 body 求值之间变化（删除/新增/重排）后 get 读到
            // 错误元素、set 写错目标甚至越界崩溃。
            ShortcutDetailView(shortcut: Binding(
                get: {
                    // id 查不到（数组刚被并发修改的瞬态帧）时返回占位配置，
                    // 下一帧外层 if 会移除整个详情视图。
                    settings.shortcuts.first(where: { $0.id == selectedShortcutID })
                        ?? ShortcutConfig(name: "", keyCode: KeyComboFormatter.unboundKeyCode, modifiers: [])
                },
                set: { newValue in
                    if let index = settings.shortcuts.firstIndex(where: { $0.id == selectedShortcutID }),
                       settings.shortcuts[index] != newValue {
                        settings.shortcuts[index] = newValue
                    }
                }
            ), isGlobalRecording: $globalRecording)
            .id(selectedShortcutID)
        } else {
            ContentUnavailableView("未选择快捷键",
                                   systemImage: "keyboard",
                                   description: Text("从左侧选择一个快捷键进行编辑"))
        }
    }

    private func selectFirstShortcutIfNeeded() {
        if selectedShortcutID == nil, let first = settings.shortcuts.first {
            selectedShortcutID = first.id
        }
    }
}

/// 两行布局：名称 + 徽标在上，按键组合在下。
private struct ShortcutItemView: View {
    let shortcut: ShortcutConfig
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(shortcut.name)
                        .scaledSystemFont(13, weight: .medium)
                        .lineLimit(1)
                    if shortcut.isDefault {
                        Text("默认")
                            .scaledSystemFont(10, weight: .medium, relativeTo: .caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(badgeBg))
                            .foregroundStyle(badgeFg)
                    }
                }
                Text(shortcut.displayString)
                    .scaledSystemFont(12, design: .monospaced, relativeTo: .caption)
                    .foregroundStyle(isSelected ? DesignTokens.Aurora.tint : DesignTokens.Aurora.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(EdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10))
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(backgroundFill)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .animation(reduceMotion ? nil : DesignTokens.Aurora.standard, value: isSelected)
        .animation(reduceMotion ? nil : DesignTokens.Aurora.standard, value: isHovered)
        .auroraHover($isHovered, animated: false)
    }

    private var backgroundFill: AnyShapeStyle {
        if isSelected {
            return AnyShapeStyle(DesignTokens.Aurora.selected)
        } else if isHovered {
            return AnyShapeStyle(Color.primary.opacity(0.05))
        } else {
            return AnyShapeStyle(.clear)
        }
    }

    private var badgeBg: Color {
        isSelected ? Color.white.opacity(0.22) : DesignTokens.Aurora.tint.opacity(0.14)
    }

    private var badgeFg: Color {
        DesignTokens.Aurora.tint
    }
}

/// A + / − toolbar button with hover highlight.
private struct ShortcutToolbarButton: View {
    let icon: String
    let accessibilityLabel: String
    var disabled: Bool = false
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15))
                .frame(width: 24, height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hoverBackground)
                )
                .foregroundStyle(disabled ? DesignTokens.Aurora.muted : Color.primary)
                .opacity(disabled ? 0.4 : 1.0)
        }
        .buttonStyle(.plain)
        .help(accessibilityLabel)
        .accessibilityLabel(accessibilityLabel)
        .focusEffectDisabled()
        .disabled(disabled)
        .onHover { hovering in
            guard !disabled else { return }
            isHovered = hovering
        }
    }

    private var hoverBackground: Color {
        (!disabled && isHovered) ? Color.primary.opacity(0.07) : Color.clear
    }
}

/// 分组卡片：cardSurface 浮起卡 + 渐变 chip 组标题，
/// Toggle 统一品牌 tint，与全设置页一致。
struct ShortcutDetailView: View {
    @EnvironmentObject private var settings: AppSettings
    @Binding var shortcut: ShortcutConfig
    @Binding var isGlobalRecording: Bool
    // 辅助功能权限状态：2s 定时刷新。显示最小化/隐藏窗口依赖 AX 枚举，
    // 未授权时两个开关无效却无任何反馈，需显式提示用户。
    @State private var axGranted = AccessibilityChecker.isTrusted

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
                groupCard("基本信息", systemImage: "info.circle") {
                    row("名称") {
                        if shortcut.isDefault {
                            Text(shortcut.name)
                                .foregroundStyle(DesignTokens.Aurora.muted)
                        } else {
                            TextField("名称", text: $shortcut.name)
                                .textFieldStyle(.plain)
                        }
                    }
                    SettingsRowDivider()
                    row("快捷键") {
                        KeyRecorderView(shortcut: $shortcut.keyCombo,
                                        defaultShortcut: shortcut.defaultKeyCombo,
                                        validationMessage: { keyCode, modifiers in
                                            settings.shortcutConflictMessage(
                                                keyCode: keyCode,
                                                modifiers: modifiers,
                                                excludingWindowShortcutID: shortcut.id
                                            )
                                        },
                                        isGlobalRecording: $isGlobalRecording)
                    }
                }
                groupCard("外观", systemImage: "photo") {
                    Picker("预览图大小", selection: $shortcut.previewSize) {
                        ForEach(AppSettings.PreviewSize.allCases) { size in
                            Text(size.displayName).tag(size)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Text("此快捷键切换窗口时的缩略图大小。当前：\(shortcut.previewSize.displayName)")
                        .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                        .foregroundStyle(DesignTokens.Aurora.muted)
                        .padding(.top, 2)
                    SettingsRowDivider()
                    Picker("展示模式", selection: Binding(
                        get: { shortcut.styleOverride },
                        set: { shortcut.styleOverride = $0 }
                    )) {
                        Text("跟随全局").tag(AppSettings.SwitcherStyle?.none)
                        ForEach(AppSettings.SwitcherStyle.allCases) { style in
                            Text(style.displayName).tag(AppSettings.SwitcherStyle?.some(style))
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 420, alignment: .leading)
                    Text("覆盖全局展示模式。当前：\(shortcut.styleOverride?.displayName ?? "跟随全局")")
                        .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                        .foregroundStyle(DesignTokens.Aurora.muted)
                        .padding(.top, 2)
                }
                groupCard("显示窗口", systemImage: "macwindow") {
                    Picker("空间范围", selection: $shortcut.spacesToShow) {
                        ForEach(SwitcherSpacesToShow.allCases) { option in
                            Text(option.displayName).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 360, alignment: .leading)
                    Text("控制切换器列出哪些桌面（Space）的窗口。默认仅当前桌面可见窗口。")
                        .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                        .foregroundStyle(DesignTokens.Aurora.muted)
                        .padding(.top, 2)
                    SettingsRowDivider()
                    Picker("应用范围", selection: $shortcut.appsToShow) {
                        ForEach(SwitcherAppsToShow.allCases) { option in
                            Text(option.displayName).tag(option)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(maxWidth: 220, alignment: .leading)
                    SettingsRowDivider()
                    Picker("排序方式", selection: $shortcut.windowOrder) {
                        ForEach(SwitcherWindowOrder.allCases) { option in
                            Text(option.displayName).tag(option)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(maxWidth: 220, alignment: .leading)
                    SettingsRowDivider()
                    Picker("屏幕范围", selection: $shortcut.screensToShow) {
                        ForEach(SwitcherScreensToShow.allCases) { option in
                            Text(option.displayName).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 360, alignment: .leading)
                    SettingsRowDivider()
                    Picker("标签页", selection: $shortcut.tabGrouping) {
                        ForEach(SwitcherTabGrouping.allCases) { option in
                            Text(option.displayName).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 360, alignment: .leading)
                    SettingsRowDivider()
                    Toggle("每个应用仅显示主窗口", isOn: $shortcut.showMainWindowOnly)
                        .toggleStyle(.switch)
                        .tint(DesignTokens.Aurora.controlOn)
                        .controlSize(.small)
                    SettingsRowDivider()
                    Toggle("显示无窗口应用", isOn: $shortcut.showWindowless)
                        .toggleStyle(.switch)
                        .tint(DesignTokens.Aurora.controlOn)
                        .controlSize(.small)
                    SettingsRowDivider()
                    showHowRow("最小化窗口", selection: $shortcut.minimizedWindows,
                               help: "最小化到 Dock 的窗口如何呈现")
                    SettingsRowDivider()
                    showHowRow("隐藏窗口", selection: $shortcut.hiddenWindows,
                               help: "被 Cmd+H 隐藏的应用的窗口如何呈现")
                    SettingsRowDivider()
                    showHowRow("全屏窗口", selection: $shortcut.fullscreenWindows,
                               help: "全屏窗口如何呈现")
                    if !axGranted {
                        Label("显示最小化/隐藏窗口需要『辅助功能』权限，当前未授予，开关暂不生效。",
                              systemImage: "exclamationmark.triangle.fill")
                            .scaledSystemFont(11, relativeTo: .caption)
                            .foregroundStyle(.orange)
                            .padding(.top, 2)
                    }
                    Text("「隐藏」= 不出现在列表；「排到末尾」= 保留但排在普通窗口之后。最小化和隐藏的窗口无法实时捕获，将显示最后已知预览或应用图标和窗口标题。")
                        .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                        .foregroundStyle(DesignTokens.Aurora.muted)
                        .padding(.top, 2)
                }
                groupCard("排除应用", systemImage: "nosign") {
                    if shortcut.excludedBundleIDs.isEmpty {
                        Text("未排除任何应用。切换器将显示所有应用（受上方范围与排序约束）。")
                            .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                            .foregroundStyle(DesignTokens.Aurora.muted)
                    } else {
                        ForEach(shortcut.excludedBundleIDs, id: \.self) { bundleID in
                            excludedAppRow(bundleID)
                            if bundleID != shortcut.excludedBundleIDs.last {
                                SettingsRowDivider()
                            }
                        }
                    }
                    Button {
                        addExcludedApp()
                    } label: {
                        Label("添加应用…", systemImage: "plus")
                    }
                    .buttonStyle(.link)
                    .controlSize(.small)
                    .padding(.top, 2)
                }
                groupCard("释放行为", systemImage: "hand.raised") {
                    Picker("快捷键释放后", selection: $shortcut.releaseBehavior) {
                        ForEach(ShortcutConfig.ReleaseBehavior.allCases) { behavior in
                            Text(behavior.displayName).tag(behavior)
                        }
                    }
                    .pickerStyle(.radioGroup)
                    .tint(DesignTokens.Aurora.controlOn)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .onAppear { refreshAccessibilityStatus() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                refreshAccessibilityStatus()
            }
    }

    private func groupCard(_ title: String, systemImage: String, @ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                AuroraIconChip(systemName: systemImage, size: 20)
                Text(title)
                    .scaledSystemFont(DesignTokens.SettingsTypography.groupHeader, weight: .semibold)
                    .foregroundStyle(.primary)
            }
            .padding(.horizontal, 4)
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .padding(.vertical, DesignTokens.Settings.groupRowVPadding)
            .padding(.horizontal, DesignTokens.Settings.groupRowHPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .auroraSettingsCard()
        }
    }

    private func row<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .center, spacing: DesignTokens.Settings.formRowGap) {
            Text(label)
                .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                .foregroundStyle(.primary)
                .frame(width: DesignTokens.Settings.formLabelWidth, alignment: .leading)
            content()
            Spacer(minLength: 0)
        }
    }

    /// 三态呈现方式行：标签 + 「显示 / 隐藏 / 排到末尾」分段选择。
    private func showHowRow(_ label: String,
                            selection: Binding<SwitcherShowHow>,
                            help: String) -> some View {
        HStack(alignment: .center, spacing: DesignTokens.Settings.formRowGap) {
            Text(label)
                .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                .foregroundStyle(.primary)
                .frame(width: DesignTokens.Settings.formLabelWidth, alignment: .leading)
            Picker(label, selection: selection) {
                ForEach(SwitcherShowHow.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 260, alignment: .leading)
            .help(help)
            Spacer(minLength: 0)
        }
    }

    /// 排除名单中的单行：应用图标 + 名称 + bundleID + 移除按钮。
    private func excludedAppRow(_ bundleID: String) -> some View {
        let info = appInfo(for: bundleID)
        return HStack(spacing: 8) {
            if let icon = info.icon {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 20, height: 20)
            } else {
                Image(systemName: "app.dashed")
                    .frame(width: 20, height: 20)
                    .foregroundStyle(DesignTokens.Aurora.muted)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(info.name)
                    .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                Text(bundleID)
                    .scaledSystemFont(11, relativeTo: .caption)
                    .foregroundStyle(DesignTokens.Aurora.muted)
            }
            Spacer(minLength: 0)
            Button {
                shortcut.excludedBundleIDs.removeAll { $0 == bundleID }
            } label: {
                Image(systemName: "minus.circle.fill")
                    .foregroundStyle(.red)
            }
            .buttonStyle(.plain)
            .help("从排除名单移除")
        }
    }

    /// 解析 bundleID 对应的显示名与应用图标；应用未安装时退回 bundleID 文本。
    private func appInfo(for bundleID: String) -> (name: String, icon: NSImage?) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            return (bundleID, nil)
        }
        let name = FileManager.default.displayName(atPath: url.path)
        return (name, NSWorkspace.shared.icon(forFile: url.path))
    }

    /// 打开系统原生文件选择器，把选定 .app 的 bundleID 加入排除名单。
    private func addExcludedApp() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "排除"
        panel.message = "选择要从此快捷键的切换器中排除的应用"
        guard panel.runModal() == .OK,
              let url = panel.url,
              let bundleID = Bundle(url: url)?.bundleIdentifier,
              !shortcut.excludedBundleIDs.contains(bundleID) else { return }
        shortcut.excludedBundleIDs.append(bundleID)
    }

    private func refreshAccessibilityStatus() {
        axGranted = AccessibilityChecker.isTrusted
    }
}

/// Use the real cell and a local window icon. Never capture another app for a settings preview.
private struct SwitcherSample: View {
    @EnvironmentObject var settings: AppSettings
    let size: AppSettings.PreviewSize
    @Environment(\.colorScheme) private var scheme
    @State private var item = WindowItem(id: 0, pid: 0, appName: "EasyMacTool",
        appIcon: NSApp.applicationIconImage, title: "EasyMacTool · 窗口布局",
        frame: CGRect(x: 0, y: 0, width: 1120, height: 760), scWindow: nil)

    var body: some View {
        HStack(spacing: 22) {
            WindowThumbnailCell(item: item, isSelected: true, isHover: false, size: size,
                                style: settings.switcherStyle, showStatusBadges: settings.switcherStatusBadgesEnabled)
                .task(id: scheme) {
                    let example = VStack(alignment: .leading, spacing: 20) {
                        Text("窗口布局").font(.largeTitle.bold())
                        LayoutGuide()
                    }
                    .padding(24).frame(width: 560, height: 380)
                    .background(DesignTokens.Aurora.pageBackground)
                    .environment(\.colorScheme, scheme)
                    item.latestImage = ImageRenderer(content: example).cgImage
                }
            VStack(alignment: .leading, spacing: 6) {
                Text("切换器预览").font(.headline)
                Text("随展示模式与当前快捷键的预览图大小更新。")
                    .foregroundStyle(DesignTokens.Aurora.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }
}
