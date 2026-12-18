import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// 浮起卡片（cardSurface + 发丝描边 + 柔和阴影）。
/// Toggle / Slider 统一品牌 tint；破坏操作保持语义红。
struct ClipboardSettingsView: View {
    @EnvironmentObject private var settings: AppSettings

    /// Triggers the "clear all" confirmation alert.
    @State private var showClearAlert = false
    /// Triggers the "delete 7-day-old" confirmation alert.
    @State private var showOldCleanupAlert = false
    @State private var globalRecording = false
    @State private var ignoredAppDisplayNames: [String: String] = [:]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Settings.contentSpacing) {
                ClipboardSample()
                hotkeySection
                behaviorSection
                privacySection
                SettingsCard(spacing: 8) {
                    StoragePathRow(title: "剪切板数据目录", url: ClipboardManager.storageDirectory)
                    Text("历史记录保存在 metadata.json，图片保存在 images。清理历史请使用下方按钮。")
                        .font(.caption).foregroundStyle(DesignTokens.Aurora.muted)
                }
                historySection
            }
            .padding(DesignTokens.Settings.contentPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(DesignTokens.Aurora.pageBackground)
        .onAppear(perform: refreshIgnoredAppDisplayNames)
        .onChange(of: settings.ignoredClipboardApps) { _, _ in
            refreshIgnoredAppDisplayNames()
        }
        .alert("清空全部剪切板历史？", isPresented: $showClearAlert) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) {
                ClipboardManager.shared.clearHistory()
            }
        } message: {
            Text("此操作不可撤销，将删除所有 \(ClipboardManager.shared.items.count) 条记录。")
        }
        .alert("删除7天前的记录？", isPresented: $showOldCleanupAlert) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) {
                ClipboardManager.shared.removeOlderThan(days: 7)
            }
        } message: {
            Text("将删除创建时间超过7天的所有剪切板记录。")
        }
    }

    // MARK: - Hotkey

    private var hotkeySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "呼出与预览", systemImage: "list.clipboard")
            SettingsCard {
                HStack(spacing: DesignTokens.Settings.formRowGap) {
                    Text("快捷键")
                        .scaledSystemFont(DesignTokens.SettingsTypography.toggleTitle, weight: .medium)
                        .foregroundStyle(.primary)
                    KeyRecorderView(
                        shortcut: $settings.clipboardShortcut.keyCombo,
                        defaultShortcut: AppSettings.defaultClipboardShortcut.keyCombo,
                        validationMessage: { keyCode, modifiers in
                            settings.shortcutConflictMessage(
                                keyCode: keyCode,
                                modifiers: modifiers,
                                includeClipboardShortcut: false
                            )
                        },
                        isGlobalRecording: $globalRecording
                    )
                    Spacer(minLength: 0)
                }
                Text("按下此组合键可在屏幕底部呼出剪切板历史。再次按下或按 Esc 关闭。")
                    .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                    .foregroundStyle(DesignTokens.Aurora.muted)
            }
        }
    }

    // MARK: - Behavior

    private var behaviorSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "行为", systemImage: "switch.2")
            SettingsCard {
                SettingsToggleRow(
                    title: "自动粘贴",
                    description: "选中条目后自动将其粘贴到当前应用。关闭则只写回剪切板。",
                    isOn: $settings.clipboardAutoPaste
                )
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "纯文本粘贴",
                    description: "重新选中文本/链接/颜色时只写回纯文本（剥掉字体、颜色等格式）。图片与文件不受影响。",
                    isOn: $settings.clipboardPlainPaste
                )
                SettingsRowDivider()
                VStack(alignment: .leading, spacing: 8) {
                    Text("链接预览")
                        .font(.headline)
                    Text("仅访问公网 http/https 地址；手动模式只在你点击卡片时联网。")
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Aurora.muted)
                    Picker("链接预览请求方式", selection: $settings.clipboardLinkPreviewMode) {
                        ForEach(AppSettings.LinkPreviewMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                SettingsRowDivider()
                soundEffectsRow
                SettingsRowDivider()
                ignoredAppsEditor
            }
        }
    }

    /// 音效：复制/粘贴系统提示音开关 + 试听。
    private var soundEffectsRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsToggleRow(
                title: "音效",
                description: "复制/粘贴时播放系统提示音。",
                isOn: $settings.clipboardSoundEffectsEnabled
            )
            Button {
                NSSound(named: NSSound.Name("Pop"))?.play()
            } label: {
                Label("试听", systemImage: "speaker.wave.2")
            }
            .controlSize(.small)
            .disabled(!settings.clipboardSoundEffectsEnabled)
        }
    }

    // MARK: - Privacy

    /// 隐私：敏感内容 / 临时内容忽略开关 + 屏幕共享时隐藏。
    private var privacySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "隐私", systemImage: "lock.shield")
            SettingsCard {
                SettingsToggleRow(
                    title: "忽略敏感内容",
                    description: "不记录密码管理器（1Password 等）与系统密码字段写入的内容。关闭后这些内容也会被记录。",
                    isOn: $settings.clipboardIgnoreConfidentialContent
                )
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "忽略临时内容",
                    description: "不记录带有 TransientType 标记的临时内容（如 KeePassXC「N 秒后清除」）。",
                    isOn: $settings.clipboardIgnoreTransientContent
                )
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "屏幕共享时隐藏面板",
                    description: "开启后面板不参与屏幕捕获（含普通截图与录屏）。macOS 无公开「是否正在共享」接口，故为「一律不可见」的保守语义。",
                    isOn: $settings.clipboardHideDuringScreenSharing
                )
            }
        }
    }

    /// 「忽略来源 app」编辑器：从应用列表选择添加，列表可移除。
    private var ignoredAppsEditor: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("忽略来源 app")
                .scaledSystemFont(DesignTokens.SettingsTypography.toggleTitle, weight: .medium)
                .foregroundStyle(.primary)
            Text("这些应用复制的剪贴板内容将不被记录。")
                .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                .foregroundStyle(DesignTokens.Aurora.muted)
            Button {
                presentIgnoreAppPicker()
            } label: {
                Label("选择要忽略的应用…", systemImage: "plus")
            }
            if !settings.ignoredClipboardApps.isEmpty {
                ForEach(settings.ignoredClipboardApps, id: \.self) { bundleID in
                    HStack(spacing: 8) {
                        AppIconView(bundleID: bundleID)
                        Text(ignoredAppDisplayNames[bundleID] ?? bundleID)
                            .scaledSystemFont(12, relativeTo: .caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 0)
                        Button {
                            settings.ignoredClipboardApps.removeAll { $0 == bundleID }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(DesignTokens.Aurora.muted)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("移除忽略应用")
                    }
                }
            }
        }
    }

    /// 调起系统原生 NSOpenPanel 选择要忽略的 .app 包，读取所选包的
    /// bundle ID 加入忽略列表。可多选，含未打开的应用。
    private func presentIgnoreAppPicker() {
        let panel = NSOpenPanel()
        panel.title = "选择要忽略的应用"
        panel.prompt = "选择"
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.application] // 仅 .app 包
        // 本 app 是菜单栏 app，设置窗口是唯一 canBecomeMain 窗口；优先以
        // sheet 挂载 key window，无 key window 时回退独立模态，避免面板无宿主。
        if let keyWindow = NSApp.keyWindow {
            panel.beginSheetModal(for: keyWindow) { response in
                self.applySelectedApps(from: panel, response: response)
            }
        } else {
            panel.begin { response in
                self.applySelectedApps(from: panel, response: response)
            }
        }
    }

    /// 把 NSOpenPanel 选中的 .app 包 bundle ID 追加到忽略列表（去重）。
    private func applySelectedApps(from panel: NSOpenPanel, response: NSApplication.ModalResponse) {
        guard response == .OK else { return }
        for url in panel.urls {
            guard let bundleID = Bundle(url: url)?.bundleIdentifier,
                  !bundleID.isEmpty,
                  !settings.ignoredClipboardApps.contains(bundleID) else { continue }
            settings.ignoredClipboardApps.append(bundleID)
        }
    }

    /// Resolve LaunchServices names only when the ignored-app list changes.
    private func refreshIgnoredAppDisplayNames() {
        let running = Dictionary(
            NSWorkspace.shared.runningApplications.compactMap { app in
                app.bundleIdentifier.map { ($0, app.localizedName) }
            },
            uniquingKeysWith: { first, _ in first }
        )
        var names: [String: String] = [:]
        for bundleID in settings.ignoredClipboardApps {
            if let name = running[bundleID] ?? nil {
                names[bundleID] = name
            } else if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                names[bundleID] = url.deletingPathExtension().lastPathComponent
            } else {
                names[bundleID] = bundleID
            }
        }
        ignoredAppDisplayNames = names
    }

    // MARK: - History

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "历史", systemImage: "tray")
            SettingsCard {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("保留时长")
                            .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                            .foregroundStyle(.primary)
                        Text("超过所选时长的记录会自动删除，与「最大保留」条数上限叠加生效。")
                            .scaledSystemFont(11, relativeTo: .caption)
                            .foregroundStyle(DesignTokens.Aurora.muted)
                    }
                    Spacer(minLength: 0)
                    Picker("", selection: $settings.clipboardRetentionPolicy) {
                        ForEach(AppSettings.ClipboardRetentionPolicy.allCases) { policy in
                            Text(policy.displayName).tag(policy)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "跨会话保留历史",
                    description: "关闭后历史仅保留在本次运行中，并立即删除磁盘上的剪切板数据。",
                    isOn: Binding(
                        get: { settings.clipboardPersistentHistoryEnabled },
                        set: { newValue in
                            settings.clipboardPersistentHistoryEnabled = newValue
                            ClipboardManager.shared.setPersistentHistoryEnabled(newValue)
                        }
                    )
                )
                SettingsRowDivider()
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: DesignTokens.Settings.formRowGap) {
                        Text("最大保留")
                            .scaledSystemFont(DesignTokens.SettingsTypography.formLabel)
                            .foregroundStyle(.primary)
                            .frame(width: DesignTokens.Settings.formLabelWidth, alignment: .leading)
                        Slider(value: historyLimitBinding, in: 50...1000, step: 50)
                            .tint(DesignTokens.Aurora.controlOn)
                        Text("\(settings.clipboardHistoryLimit)")
                            .scaledSystemFont(DesignTokens.SettingsTypography.sliderValue, design: .monospaced)
                            .frame(width: 48, alignment: .trailing)
                    }
                    // Range labels aligned under the slider track (clearing
                    // the form label column on the left and the value on the
                    // right), matching the design's slider-range-labels.
                    HStack {
                        Text("50")
                            .frame(width: DesignTokens.Settings.formLabelWidth, alignment: .leading)
                        Spacer()
                        Text("1000")
                            .frame(width: 48, alignment: .trailing)
                    }
                    .scaledSystemFont(DesignTokens.SettingsTypography.sliderRange)
                    .foregroundStyle(DesignTokens.Aurora.muted)
                }
                HStack(spacing: DesignTokens.Spacing.sm) {
                    DestructiveOutlineButton {
                        showOldCleanupAlert = true
                    } label: {
                        Label("删除7天前记录", systemImage: "calendar.badge.minus")
                    }
                    DestructiveOutlineButton {
                        showClearAlert = true
                    } label: {
                        Label("立即清空历史", systemImage: "trash")
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, 2)
            }
        }
    }

    /// Bridges the `Int` slider to a `Double` binding.
    private var historyLimitBinding: Binding<Double> {
        Binding(
            get: { Double(settings.clipboardHistoryLimit) },
            set: { newValue in
                let intVal = Int(newValue)
                if settings.clipboardHistoryLimit != intVal {
                    settings.clipboardHistoryLimit = intVal
                }
            }
        )
    }
}

/// hover/按下时填充浅红 surface，圆角 8 与全应用控件圆角一致。
/// ButtonStyle 无法持有 hover 状态，用 View 包装实现 hover fill。
private struct DestructiveOutlineButton<Label: View>: View {
    let action: () -> Void
    @ViewBuilder var label: () -> Label
    @State private var isHovering = false

    var body: some View {
        Button(action: action) { label() }
            .buttonStyle(HoverStyle(isHovering: isHovering))
            .auroraHover($isHovering, animated: false)
    }

    private struct HoverStyle: ButtonStyle {
        var isHovering: Bool
        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(DesignTokens.Colors.error)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(configuration.isPressed || isHovering
                              ? DesignTokens.Colors.errorSurface
                              : Color.clear)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(DesignTokens.Colors.error.opacity(0.6), lineWidth: 1)
                )
                .animation(DesignTokens.Aurora.standard, value: isHovering)
        }
    }
}

/// 按 bundle ID 显示应用图标（复用 AppIconCache，未运行的 app 显示占位符）。
private struct AppIconView: View {
    let bundleID: String
    var body: some View {
        if let icon = AppIconCache.icon(for: bundleID) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 22, height: 22)
        } else {
            Image(systemName: "app")
                .frame(width: 22, height: 22)
        }
    }
}

/// Local examples only. No clipboard history or remote link fetches in Settings.
struct ClipboardSample: View {
    @State private var category = "全部"
    @State private var examples = [
        ClipboardItem(kind: .text("项目备忘\n整理窗口布局与快捷键"), sourceAppName: "备忘录"),
        ClipboardItem(kind: .image(nil, thumbnail: NSApp.applicationIconImage), sourceAppName: "EasyMacTool"),
        ClipboardItem(kind: .color(WarmPalette.rgb(0xE94B0A), hex: "#E94B0A"), sourceAppName: "取色器")
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("卡片预览").font(.headline)
                Spacer()
                Picker("预览分类", selection: $category) {
                    Text("全部").tag("全部")
                    ForEach(examples) { item in Text(item.typeLabel).tag(item.typeLabel) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 246)
            }
            ScrollView(.horizontal) {
                HStack(spacing: 12) {
                    ForEach(examples.filter { category == "全部" || $0.typeLabel == category }) { item in
                        ClipboardCard(item: item, isHover: item.typeLabel == category, height: 142)
                            .allowsHitTesting(false)
                    }
                }.padding(6)
            }
        }
    }
}
