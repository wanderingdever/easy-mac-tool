import AppKit
import AVFoundation
import SwiftUI

/// 截图录屏设置页：截图 / 录屏 / 保存与命名 / 快捷键 / 编辑器工具栏。
struct CaptureSettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    @State private var globalRecording = false
    @State private var screenshotSavePath = Defaults.screenshotSaveDirectory.path
    @State private var recordingSavePath = Defaults.recordingSaveDirectory.path
    @State private var askSaveLocation = Defaults.askSaveLocation
    @State private var autoRevealSavedFiles = Defaults.autoRevealSavedFiles

    // 通用区块：贴图跨桌面 / 窗口阴影 / 美化默认值 / 截图质量 / 录制保存偏好 / 录制音频 / 文件名规则。
    // 全部从 Defaults 读取，改动时同步写回（与 askSaveLocation 现有模式一致）。
    @State private var pinText = PinTextPreferences.current
    @State private var pinAcrossSpaces = Defaults.pinAcrossSpaces
    @State private var pinShowsBorder = Defaults.pinShowsBorder
    @State private var windowShadowEnabled = Defaults.windowShadowEnabled
    @State private var windowShadowSize = Defaults.windowShadowSize
    @State private var beautifyAutoEnabled = Defaults.beautifyAutoEnabled
    @State private var lastBeautifyPresetID = Defaults.lastBeautifyPresetID
    @State private var lastBeautifyPadding = Defaults.lastBeautifyPadding
    @State private var lastBeautifyShadowEnabled = Defaults.lastBeautifyShadowEnabled
    @State private var screenshotSaveQuality = Defaults.screenshotSaveQuality
    @State private var screenshotClipboardQuality = Defaults.screenshotClipboardQuality
    @State private var recordingSavePreference = Defaults.recordingSavePreference
    @State private var recordingSystemAudioEnabled = Defaults.recordingSystemAudioEnabled
    @State private var recordingMicrophoneEnabled = Defaults.recordingMicrophoneEnabled
    @State private var recordingMicrophoneDeviceUID = Defaults.recordingMicrophoneDeviceUID
    @State private var recordingCountdownSeconds = Defaults.recordingCountdownSeconds
    @State private var imageFilenameTemplate = Defaults.imageFilenameTemplate
    @State private var recordingFilenameTemplate = Defaults.recordingFilenameTemplate
    @State private var filenamePreset: FilenamePresetOption = .custom
    /// P2: 最近一次预设选择的时间——预设应用是程序化写模板，会触发
    /// onChange → syncFilenamePreset，把显式选择按模板内容回落（"恢复
    /// 默认"与"简短"产出相同模板，sync 无法区分），造成 Picker 回显
    /// 错乱。选择后短窗口内跳过重算。
    @State private var presetPickedAt = Date.distantPast
    @FocusState private var filenameFocusTarget: FilenameField?

    private enum Page: String, CaseIterable {
        case screenshot = "截图", pin = "贴图", recording = "录屏", save = "保存与命名", shortcuts = "快捷键", toolbar = "工具栏"
    }
    @State private var page: Page = .screenshot

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Settings.contentSpacing) {
                SettingsTabs(pages: Page.allCases, selection: $page)
                switch page {
                case .screenshot: screenshotSection
                case .pin: pinSection
                case .recording: recordingSection
                case .save: saveNamingSection
                case .shortcuts: shortcutSection
                case .toolbar: toolbarSection
                }
            }
            .padding(DesignTokens.Settings.contentPadding)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .scrollIndicators(.hidden)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(DesignTokens.Aurora.pageBackground)
    }

    // MARK: - 截图

    private var screenshotSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Settings.contentSpacing) {
            SettingsSectionHeader(title: "截图", systemImage: "camera.viewfinder")
            screenshotBasicsCard
            windowShadowCard
            beautifyDefaultsCard
            screenshotQualityCard
        }
    }

    // MARK: - 录屏

    private var recordingSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Settings.contentSpacing) {
            SettingsSectionHeader(title: "录屏", systemImage: "record.circle")
            recordingBasicsCard
            recordingAudioCard
        }
    }

    // MARK: - 保存与命名

    private var saveNamingSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Settings.contentSpacing) {
            SettingsSectionHeader(title: "保存与命名", systemImage: "folder")
            savePathCard
            filenameRuleCard
        }
    }

    /// 截图基础：开关、倒计时截图秒数、预设区域尺寸、贴图跨桌面。
    private var screenshotBasicsCard: some View {
        SettingsCard(spacing: 10) {
            SettingsToggleRow(
                title: "启用截图",
                description: "允许使用截图快捷键呼出选区遮罩。",
                isOn: captureBinding.screenshotEnabled
            )
            SettingsRowDivider()
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("倒计时秒数")
                        .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                        .foregroundStyle(.primary)
                    Text("倒计时截图快捷键触发后等待秒数，Esc 可取消。")
                        .scaledSystemFont(11, relativeTo: .caption)
                        .foregroundStyle(DesignTokens.Aurora.muted)
                }
                Spacer(minLength: 0)
                Stepper(value: captureBinding.countdownSeconds, in: 3...10) {
                    Text("\(captureBinding.countdownSeconds.wrappedValue) 秒")
                        .scaledSystemFont(12)
                        .monospacedDigit()
                }
            }
            SettingsRowDivider()
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("预设区域尺寸")
                        .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                        .foregroundStyle(.primary)
                    Text("「预设区域截图」快捷键的固定选区大小（逻辑点）。")
                        .scaledSystemFont(11, relativeTo: .caption)
                        .foregroundStyle(DesignTokens.Aurora.muted)
                }
                Spacer(minLength: 0)
                Stepper(value: captureBinding.presetAreaWidth, in: 50...4000, step: 10) {
                    Text("\(captureBinding.presetAreaWidth.wrappedValue)")
                        .scaledSystemFont(12)
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
                Text("×")
                    .foregroundStyle(DesignTokens.Aurora.muted)
                Stepper(value: captureBinding.presetAreaHeight, in: 50...4000, step: 10) {
                    Text("\(captureBinding.presetAreaHeight.wrappedValue)")
                        .scaledSystemFont(12)
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
            }
        }
    }

    private var pinSection: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Settings.contentSpacing) {
            SettingsSectionHeader(title: "贴图文字", systemImage: "text.viewfinder")
            SettingsCard(spacing: 10) {
                SettingsToggleRow(title: "自动识别贴图中的文字",
                                  description: "钉住后在本机识别。关闭后可点击贴图工具栏的「复制全部文字」开始识别。",
                                  isOn: $pinText.automatic)
                SettingsRowDivider()
                SettingsToggleRow(title: "直接选择图片文字",
                                  description: "拖选后按 ⌘C 复制，⌘A 全选。按 Esc 先取消选区，再关闭贴图。",
                                  isOn: $pinText.selectable)
                SettingsRowDivider()
                SettingsToggleRow(title: "选中文字后自动复制",
                                  description: "松开鼠标时用选中文字替换剪贴板内容。",
                                  isOn: $pinText.copyOnSelection)
                    .disabled(!pinText.selectable)
                SettingsRowDivider()
                SettingsToggleRow(title: "显示文字识别区域",
                                  description: "仅在可选文字上显示淡橙色蒙层，图片其他部分保持原样。",
                                  isOn: $pinText.highlight)
                    .disabled(!pinText.selectable)
                SettingsRowDivider()
                HStack {
                    Text("识别引擎").scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                    Spacer()
                    Picker("识别引擎", selection: $pinText.engine) {
                        ForEach(PinTextPreferences.Engine.allCases, id: \.self) { engine in
                            Text(engine.title).tag(engine)
                        }
                    }.labelsHidden().frame(width: 190)
                }
            }
            SettingsSectionHeader(title: "贴图窗口", systemImage: "pin")
            SettingsCard(spacing: 10) {
                SettingsToggleRow(title: "按住空格拖动贴图",
                                  description: "按住空格可以从文字区域拖动整张图片。空白处可直接拖动。",
                                  isOn: $pinText.spaceToDrag)
                SettingsRowDivider()
                SettingsToggleRow(
                    title: L10n.pinAcrossSpaces,
                    description: L10n.pinAcrossSpacesHint,
                    isOn: pinAcrossSpacesBinding
                )
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "钉图显示边框",
                    description: "开启后钉图外围会有一圈深色描边（窗口阴影）；关闭则图片直接贴住桌面。",
                    isOn: pinShowsBorderBinding
                )
            }
        }
        .onChange(of: pinText) { _, value in PinTextPreferences.current = value }
    }

    /// 录屏基础：开关、录制 HUD、录制倒计时、录制保存格式。
    private var recordingBasicsCard: some View {
        SettingsCard(spacing: 10) {
            SettingsToggleRow(
                title: "启用录屏",
                description: "允许使用录屏快捷键开始屏幕录制。",
                isOn: captureBinding.recordingEnabled
            )
            SettingsRowDivider()
            SettingsToggleRow(
                title: "录制时显示 HUD",
                description: "录制过程中显示当前时长和停止按钮。",
                isOn: captureBinding.showRecordingHUD
            )
            SettingsRowDivider()
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("录制倒计时")
                        .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                        .foregroundStyle(.primary)
                    Text("开始录制前等待的秒数，Esc 可取消；0 表示立即开始。")
                        .scaledSystemFont(11, relativeTo: .caption)
                        .foregroundStyle(DesignTokens.Aurora.muted)
                }
                Spacer(minLength: 0)
                Stepper(value: recordingCountdownBinding, in: 0...10) {
                    Text("\(recordingCountdownBinding.wrappedValue) 秒")
                        .scaledSystemFont(12)
                        .monospacedDigit()
                }
            }
            SettingsRowDivider()
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("录制保存格式")
                        .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                        .foregroundStyle(.primary)
                    Text("录制结束后按所选方式保存。手动选择会弹出保存面板。")
                        .scaledSystemFont(11, relativeTo: .caption)
                        .foregroundStyle(DesignTokens.Aurora.muted)
                }
                Spacer(minLength: 0)
                Picker("", selection: recordingSavePreferenceBinding) {
                    ForEach(RecordingSavePreference.allCases, id: \.self) { preference in
                        Text(preference.displayName).tag(preference)
                    }
                }
                .labelsHidden()
                .frame(width: 150)
            }
        }
    }

    /// 存储路径与保存行为（截图/录屏共用）。
    private var savePathCard: some View {
        SettingsCard(spacing: 10) {
            Text("存储路径")
                .scaledSystemFont(DesignTokens.SettingsTypography.subHeader, weight: .semibold)
                .foregroundStyle(.primary)
                .padding(.top, 4)
            SavePathRow(
                title: L10n.screenshotSavePathLabel,
                path: screenshotSavePath,
                onChoose: {
                    chooseDirectory(current: Defaults.screenshotSaveDirectory) { url in
                        Defaults.screenshotSaveDirectory = url
                        refreshSavePaths()
                    }
                },
                onReveal: { revealDirectory(Defaults.screenshotSaveDirectory) }
            )
            SettingsRowDivider()
            SavePathRow(
                title: L10n.recordingSavePathLabel,
                path: recordingSavePath,
                onChoose: {
                    chooseDirectory(current: Defaults.recordingSaveDirectory) { url in
                        Defaults.recordingSaveDirectory = url
                        refreshSavePaths()
                    }
                },
                onReveal: { revealDirectory(Defaults.recordingSaveDirectory) }
            )
            SettingsRowDivider()
            SettingsToggleRow(
                title: L10n.askSaveLocationLabel,
                description: L10n.askSaveLocationHint,
                isOn: askSaveLocationBinding
            )
            SettingsRowDivider()
            SettingsToggleRow(
                title: L10n.autoRevealSavedFilesLabel,
                description: L10n.autoRevealSavedFilesHint,
                isOn: autoRevealSavedFilesBinding
            )
        }
    }

    /// 窗口截图阴影：开关 + 大小滑块 + 实时预览。
    private var windowShadowCard: some View {
        SettingsCard(spacing: 10) {
            SettingsToggleRow(
                title: L10n.windowShadowToggleLabel,
                description: L10n.windowShadowToggleHint,
                isOn: windowShadowEnabledBinding
            )
            SettingsRowDivider()
            HStack {
                Text(L10n.windowShadowSizeLabel)
                    .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Text("\(Int(windowShadowSize.rounded()))")
                    .scaledSystemFont(12)
                    .monospacedDigit()
                    .foregroundStyle(DesignTokens.Aurora.muted)
            }
            Slider(
                value: windowShadowSizeBinding,
                in: Defaults.windowShadowSizeMin...Defaults.windowShadowSizeMax,
                step: 1
            )
            .tint(DesignTokens.Aurora.controlOn)
            .disabled(!windowShadowEnabled)
            WindowShadowPreview(shadowSize: CGFloat(windowShadowSize), isEnabled: windowShadowEnabled)
            Text(L10n.windowShadowSizeHint)
                .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                .foregroundStyle(DesignTokens.Aurora.muted)
            Text("仅对点选窗口的截图生效，区域截图不添加阴影。")
                .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                .foregroundStyle(DesignTokens.Aurora.muted)
        }
    }

    /// 美化默认值：进入编辑器自动开启 + 默认预设/边距/阴影。
    private var beautifyDefaultsCard: some View {
        SettingsCard(spacing: 10) {
            SettingsToggleRow(
                title: L10n.beautifyAutoToggleLabel,
                description: L10n.beautifyAutoToggleHint,
                isOn: beautifyAutoEnabledBinding
            )
            SettingsRowDivider()
            Text(L10n.beautifyDefaultPresetLabel)
                .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                .foregroundStyle(.primary)
            HStack(spacing: 8) {
                ForEach(BeautifyPreset.toolbarPresets(preferredIDs: Defaults.beautifyToolbarPresetIDs), id: \.id) { preset in
                    BeautifyPresetSwatch(
                        preset: preset,
                        isSelected: preset.id == (lastBeautifyPresetID ?? BeautifyPreset.defaultPreset.id)
                    ) {
                        lastBeautifyPresetID = preset.id
                        Defaults.lastBeautifyPresetID = preset.id
                    }
                }
                Spacer(minLength: 0)
            }
            SettingsRowDivider()
            HStack {
                Text(L10n.beautifyDefaultPaddingLabel)
                    .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Text("\(Int(lastBeautifyPadding.rounded()))")
                    .scaledSystemFont(12)
                    .monospacedDigit()
                    .foregroundStyle(DesignTokens.Aurora.muted)
            }
            Slider(
                value: lastBeautifyPaddingBinding,
                in: Double(BeautifyRenderer.paddingSliderMin)...Double(BeautifyRenderer.paddingSliderMax)
            )
            .tint(DesignTokens.Aurora.controlOn)
            SettingsRowDivider()
            SettingsToggleRow(
                title: L10n.beautifyShadowEffect,
                isOn: lastBeautifyShadowEnabledBinding
            )
        }
    }

    /// 截图质量：保存到文件 / 复制到剪贴板。
    private var screenshotQualityCard: some View {
        SettingsCard(spacing: 10) {
            Text(L10n.screenshotQualityTitle)
                .scaledSystemFont(DesignTokens.SettingsTypography.subHeader, weight: .semibold)
                .foregroundStyle(.primary)
            Text(L10n.screenshotQualitySubtitle)
                .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                .foregroundStyle(DesignTokens.Aurora.muted)
            SettingsRowDivider()
            qualityPickerRow(
                title: L10n.screenshotQualitySaveLabel,
                hint: screenshotSaveQuality.localizedHint,
                selection: screenshotSaveQualityBinding
            )
            SettingsRowDivider()
            qualityPickerRow(
                title: L10n.screenshotQualityClipboardLabel,
                hint: screenshotClipboardQuality.localizedHint,
                selection: screenshotClipboardQualityBinding
            )
        }
    }

    /// 录制系统音频 / 麦克风。
    private var recordingAudioCard: some View {
        SettingsCard(spacing: 10) {
            SettingsToggleRow(
                title: L10n.recordingSystemAudioLabel,
                description: L10n.recordingSystemAudioHint,
                isOn: recordingSystemAudioEnabledBinding
            )
            SettingsRowDivider()
            SettingsToggleRow(
                title: L10n.recordingMicrophoneLabel,
                description: L10n.recordingMicrophoneHint,
                isOn: recordingMicrophoneEnabledBinding
            )
            SettingsRowDivider()
            HStack {
                Text(L10n.recordingMicrophoneDeviceLabel)
                    .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Picker("", selection: recordingMicrophoneDeviceBinding) {
                    Text(L10n.recordingMicrophoneDeviceDefault).tag(String?.none)
                    ForEach(AudioInputDevices.available(), id: \.uid) { device in
                        Text(device.name).tag(String?.some(device.uid))
                    }
                }
                .labelsHidden()
                .frame(width: 190)
                .disabled(!recordingMicrophoneEnabled)
            }
        }
    }

    /// 文件名规则：预设 + 图片/录制模板 + 变量插入 + 实时预览。
    private var filenameRuleCard: some View {
        SettingsCard(spacing: 10) {
            Text(L10n.filenameRuleTitle)
                .scaledSystemFont(DesignTokens.SettingsTypography.subHeader, weight: .semibold)
                .foregroundStyle(.primary)
            Text(L10n.filenameRuleSubtitle)
                .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                .foregroundStyle(DesignTokens.Aurora.muted)
            SettingsRowDivider()
            HStack {
                Text(L10n.filenameRulePresetLabel)
                    .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Picker("", selection: filenamePresetBinding) {
                    ForEach(FilenamePresetOption.allCases, id: \.self) { option in
                        Text(option.title).tag(option)
                    }
                }
                .labelsHidden()
                .frame(width: 150)
            }
            SettingsRowDivider()
            filenameTemplateField(
                label: L10n.filenameRuleImageLabel,
                text: $imageFilenameTemplate,
                preview: FilenameTemplate.previewFileName(
                    kind: .image,
                    template: imageFilenameTemplate,
                    fileExtension: "png"
                )
            )
            .focused($filenameFocusTarget, equals: .image)
            SettingsRowDivider()
            filenameTemplateField(
                label: L10n.filenameRuleRecordingLabel,
                text: $recordingFilenameTemplate,
                preview: FilenameTemplate.previewFileName(
                    kind: .recording,
                    template: recordingFilenameTemplate,
                    fileExtension: "mp4",
                    imageSize: nil
                )
            )
            .focused($filenameFocusTarget, equals: .recording)
            SettingsRowDivider()
            HStack {
                Text(L10n.filenameRuleVariablesLabel)
                    .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                ForEach(FilenameTemplateToken.allCases) { token in
                    Button(token.displayText) {
                        insertVariable(token)
                    }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                }
                Spacer(minLength: 0)
            }
        }
        .onChange(of: imageFilenameTemplate) { _, newValue in
            Defaults.imageFilenameTemplate = newValue
            syncFilenamePreset()
        }
        .onChange(of: recordingFilenameTemplate) { _, newValue in
            Defaults.recordingFilenameTemplate = newValue
            syncFilenamePreset()
        }
    }

    // MARK: - 快捷键

    /// 快捷键行 label 统一列宽：最长"钉住剪贴板图片"7 字 ≈ 98pt + 余量，
    /// 保证所有行（两组、长短 label）的输入框左边缘严格对齐。
    private let shortcutLabelWidth: CGFloat = 112
    private let shortcutColumns = [GridItem(.adaptive(minimum: 320), spacing: DesignTokens.Settings.formRowGap)]

    private var shortcutSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "快捷键", systemImage: "keyboard")
            globalShortcutCard
            editorShortcutCard
        }
    }

    /// 全局快捷键：在所有应用中生效，需至少一个修饰键（走系统级 CGEventTap）。
    private var globalShortcutCard: some View {
        SettingsCard(spacing: 10) {
            Text("全局快捷键")
                .scaledSystemFont(DesignTokens.SettingsTypography.subHeader, weight: .semibold)
                .foregroundStyle(.primary)
            Text("在所有应用中生效，需至少一个修饰键（⌘⌥⌃⇧）或功能键。")
                .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                .foregroundStyle(DesignTokens.Aurora.muted)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 560, alignment: .leading)
            SettingsRowDivider()
            LazyVGrid(
                columns: shortcutColumns,
                alignment: .leading,
                spacing: DesignTokens.Settings.contentSpacing
            ) {
                ForEach(CaptureHotkeyAction.allCases) { action in
                    HStack(spacing: DesignTokens.Settings.formRowGap) {
                        Text(action.displayName)
                            .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .frame(width: shortcutLabelWidth, alignment: .leading)
                        Spacer(minLength: 0)
                        KeyRecorderView(
                            shortcut: shortcutBinding(for: action),
                            defaultShortcut: CaptureSettings.defaultShortcut(for: action),
                            validationMessage: { keyCode, modifiers in
                                settings.shortcutConflictMessage(
                                    keyCode: keyCode,
                                    modifiers: modifiers,
                                    excludingCaptureAction: action
                                )
                            },
                            isGlobalRecording: $globalRecording
                        )
                    }
                }
            }
        }
    }

    /// 编辑器内快捷键（面板操作 / 标注工具 / 编辑操作）：仅在截图编辑面板
    /// 打开时生效，不进全局路由，支持无修饰键（allowsBareKey），可录制/清除/
    /// 校验冲突，交互与全局快捷键一致。
    private var editorShortcutCard: some View {
        SettingsCard(spacing: 10) {
            Text("编辑器快捷键")
                .scaledSystemFont(DesignTokens.SettingsTypography.subHeader, weight: .semibold)
                .foregroundStyle(.primary)
            Text("仅在截图编辑面板打开时生效，支持无修饰键（如直接按字母或回车）。")
                .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                .foregroundStyle(DesignTokens.Aurora.muted)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 560, alignment: .leading)
            ForEach(EditorShortcutGroup.allCases) { group in
                SettingsRowDivider()
                Text(group.title)
                    .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel, weight: .semibold)
                    .foregroundStyle(DesignTokens.Aurora.muted)
                    .padding(.top, 2)
                LazyVGrid(
                    columns: shortcutColumns,
                    alignment: .leading,
                    spacing: DesignTokens.Settings.contentSpacing
                ) {
                    ForEach(EditorHotkeyAction.allCases.filter { $0.group == group }) { action in
                        HStack(spacing: DesignTokens.Settings.formRowGap) {
                            Text(action.displayName)
                                .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .frame(width: shortcutLabelWidth, alignment: .leading)
                            Spacer(minLength: 0)
                            KeyRecorderView(
                                shortcut: editorShortcutBinding(for: action),
                                defaultShortcut: CaptureSettings.defaultEditorShortcut(for: action),
                                validationMessage: { keyCode, modifiers in
                                    settings.editorShortcutConflictMessage(
                                        keyCode: keyCode,
                                        modifiers: modifiers,
                                        excluding: action
                                    )
                                },
                                isGlobalRecording: $globalRecording,
                                allowsBareKey: true
                            )
                        }
                    }
                }
            }
            SettingsRowDivider()
            Text("Esc 始终可取消截图、Enter 在裁剪阶段确认裁剪（固定，不可修改）。")
                .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                .foregroundStyle(DesignTokens.Aurora.muted)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 560, alignment: .leading)
                .padding(.horizontal, 4)
        }
    }

    // MARK: - 工具栏

    private var toolbarSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "工具栏", systemImage: "square.grid.2x2")
            SettingsCard(spacing: 10) {
                ToolbarSettingsPaneRepresentable()
                    .frame(minHeight: 520)
            }
        }
    }

    // MARK: - Bindings

    private var captureBinding: Binding<CaptureSettings> {
        Binding(
            get: { settings.captureSettings },
            set: { settings.captureSettings = $0 }
        )
    }

    private func shortcutBinding(for action: CaptureHotkeyAction) -> Binding<CaptureShortcut> {
        Binding(
            get: { settings.captureSettings.shortcut(for: action) },
            set: { newValue in
                var capture = settings.captureSettings
                capture.setShortcut(newValue, for: action)
                settings.captureSettings = capture
            }
        )
    }

    private func editorShortcutBinding(for action: EditorHotkeyAction) -> Binding<CaptureShortcut> {
        Binding(
            get: { settings.captureSettings.shortcut(for: action) },
            set: { newValue in
                var capture = settings.captureSettings
                capture.setShortcut(newValue, for: action)
                settings.captureSettings = capture
            }
        )
    }

    private var askSaveLocationBinding: Binding<Bool> {
        Binding(
            get: { askSaveLocation },
            set: { newValue in
                askSaveLocation = newValue
                Defaults.askSaveLocation = newValue
            }
        )
    }

    private var autoRevealSavedFilesBinding: Binding<Bool> {
        Binding(
            get: { autoRevealSavedFiles },
            set: { newValue in
                autoRevealSavedFiles = newValue
                Defaults.autoRevealSavedFiles = newValue
            }
        )
    }

    private var pinAcrossSpacesBinding: Binding<Bool> {
        Binding(
            get: { pinAcrossSpaces },
            set: { newValue in
                pinAcrossSpaces = newValue
                Defaults.pinAcrossSpaces = newValue
            }
        )
    }

    private var pinShowsBorderBinding: Binding<Bool> {
        Binding(
            get: { pinShowsBorder },
            set: { newValue in
                pinShowsBorder = newValue
                Defaults.pinShowsBorder = newValue
                // 已钉起的图片立即跟随设置，避免用户以为开关没生效。
                PinLauncher.applyBorderPreferenceToAllPins()
            }
        )
    }

    private var recordingCountdownBinding: Binding<Int> {
        Binding(
            get: { recordingCountdownSeconds },
            set: { newValue in
                recordingCountdownSeconds = newValue
                Defaults.recordingCountdownSeconds = newValue
            }
        )
    }

    private var windowShadowEnabledBinding: Binding<Bool> {
        Binding(
            get: { windowShadowEnabled },
            set: { newValue in
                windowShadowEnabled = newValue
                Defaults.windowShadowEnabled = newValue
            }
        )
    }

    private var windowShadowSizeBinding: Binding<Double> {
        Binding(
            get: { windowShadowSize },
            set: { newValue in
                windowShadowSize = newValue
                Defaults.windowShadowSize = newValue
            }
        )
    }

    private var beautifyAutoEnabledBinding: Binding<Bool> {
        Binding(
            get: { beautifyAutoEnabled },
            set: { newValue in
                beautifyAutoEnabled = newValue
                Defaults.beautifyAutoEnabled = newValue
            }
        )
    }

    private var lastBeautifyPaddingBinding: Binding<Double> {
        Binding(
            get: { lastBeautifyPadding },
            set: { newValue in
                lastBeautifyPadding = newValue
                Defaults.lastBeautifyPadding = newValue
            }
        )
    }

    private var lastBeautifyShadowEnabledBinding: Binding<Bool> {
        Binding(
            get: { lastBeautifyShadowEnabled },
            set: { newValue in
                lastBeautifyShadowEnabled = newValue
                Defaults.lastBeautifyShadowEnabled = newValue
            }
        )
    }

    private var recordingSavePreferenceBinding: Binding<RecordingSavePreference> {
        Binding(
            get: { recordingSavePreference },
            set: { newValue in
                recordingSavePreference = newValue
                Defaults.recordingSavePreference = newValue
            }
        )
    }

    private var screenshotSaveQualityBinding: Binding<ScreenshotImageQuality> {
        Binding(
            get: { screenshotSaveQuality },
            set: { newValue in
                screenshotSaveQuality = newValue
                Defaults.screenshotSaveQuality = newValue
            }
        )
    }

    private var screenshotClipboardQualityBinding: Binding<ScreenshotImageQuality> {
        Binding(
            get: { screenshotClipboardQuality },
            set: { newValue in
                screenshotClipboardQuality = newValue
                Defaults.screenshotClipboardQuality = newValue
            }
        )
    }

    private var recordingSystemAudioEnabledBinding: Binding<Bool> {
        Binding(
            get: { recordingSystemAudioEnabled },
            set: { newValue in
                recordingSystemAudioEnabled = newValue
                Defaults.recordingSystemAudioEnabled = newValue
            }
        )
    }

    private var recordingMicrophoneEnabledBinding: Binding<Bool> {
        Binding(
            get: { recordingMicrophoneEnabled },
            set: { newValue in
                guard newValue else {
                    recordingMicrophoneEnabled = false
                    Defaults.recordingMicrophoneEnabled = false
                    return
                }
                // 显式按需请求麦克风权限：录制时 AVAudioEngine 访问输入节点
                // 会命中 TCC，未授权前不能开这个开关，否则录音会失败
                // （用途说明缺失时进程还会被终止）。
                switch AVCaptureDevice.authorizationStatus(for: .audio) {
                case .authorized:
                    recordingMicrophoneEnabled = true
                    Defaults.recordingMicrophoneEnabled = true
                case .notDetermined:
                    AVCaptureDevice.requestAccess(for: .audio) { granted in
                        Task { @MainActor in
                            if granted {
                                recordingMicrophoneEnabled = true
                                Defaults.recordingMicrophoneEnabled = true
                            } else {
                                recordingMicrophoneEnabled = false
                                Defaults.recordingMicrophoneEnabled = false
                                ToastWindow.show(message: "麦克风权限未授予，无法录制麦克风")
                            }
                        }
                    }
                default:
                    // 已拒绝/受限：系统不会再弹窗，直接回滚并提示去系统设置开启。
                    recordingMicrophoneEnabled = false
                    Defaults.recordingMicrophoneEnabled = false
                    ToastWindow.show(message: "麦克风权限未授予，请在系统设置中开启")
                }
            }
        )
    }

    private var recordingMicrophoneDeviceBinding: Binding<String?> {
        Binding(
            get: { recordingMicrophoneDeviceUID },
            set: { newValue in
                recordingMicrophoneDeviceUID = newValue
                Defaults.recordingMicrophoneDeviceUID = newValue
            }
        )
    }

    private var filenamePresetBinding: Binding<FilenamePresetOption> {
        Binding(
            get: { filenamePreset },
            set: { newValue in
                filenamePreset = newValue
                applyFilenamePreset(newValue)
            }
        )
    }

    // MARK: - 文件名规则辅助

    private func filenameTemplateField(label: String, text: Binding<String>, preview: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                .foregroundStyle(.primary)
            TextField("", text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12).monospaced())
            Text(preview)
                .scaledSystemFont(11, relativeTo: .caption)
                .foregroundStyle(DesignTokens.Aurora.muted)
                .lineLimit(1)
                .truncationMode(.middle)
                .monospaced()
        }
    }

    private func applyFilenamePreset(_ preset: FilenamePresetOption) {
        switch preset {
        case .custom:
            break
        case .short:
            imageFilenameTemplate = "EasyMacTool-{date}-{time}"
            recordingFilenameTemplate = "EasyMacTool-rec-{date}-{time}"
        case .compact:
            imageFilenameTemplate = "c-{date}-{time}"
            recordingFilenameTemplate = "r-{date}-{time}"
        case .unique:
            imageFilenameTemplate = "EasyMacTool-{date}-{time}-{rand:3}"
            recordingFilenameTemplate = "EasyMacTool-rec-{date}-{time}-{rand:3}"
        case .counter:
            imageFilenameTemplate = "EasyMacTool-{date}-{daily:3}"
            recordingFilenameTemplate = "EasyMacTool-rec-{date}-{daily:3}"
        case .restore:
            imageFilenameTemplate = Defaults.defaultImageFilenameTemplate
            recordingFilenameTemplate = Defaults.defaultRecordingFilenameTemplate
        }
        Defaults.imageFilenameTemplate = imageFilenameTemplate
        Defaults.recordingFilenameTemplate = recordingFilenameTemplate
    }

    private func syncFilenamePreset() {
        let pairs: [(FilenamePresetOption, String, String)] = [
            (.short, "EasyMacTool-{date}-{time}", "EasyMacTool-rec-{date}-{time}"),
            (.compact, "c-{date}-{time}", "r-{date}-{time}"),
            (.unique, "EasyMacTool-{date}-{time}-{rand:3}", "EasyMacTool-rec-{date}-{time}-{rand:3}"),
            (.counter, "EasyMacTool-{date}-{daily:3}", "EasyMacTool-rec-{date}-{daily:3}"),
        ]
        filenamePreset = pairs.first(where: {
            $0.1 == imageFilenameTemplate && $0.2 == recordingFilenameTemplate
        })?.0 ?? .custom
    }

    private func insertVariable(_ token: FilenameTemplateToken) {
        let tokenText = token.tokenText
        if filenameFocusTarget == .recording {
            recordingFilenameTemplate += tokenText
            Defaults.recordingFilenameTemplate = recordingFilenameTemplate
        } else {
            imageFilenameTemplate += tokenText
            Defaults.imageFilenameTemplate = imageFilenameTemplate
        }
    }

    private func qualityPickerRow(title: String, hint: String, selection: Binding<ScreenshotImageQuality>) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                    .foregroundStyle(.primary)
                Text(hint)
                    .scaledSystemFont(11, relativeTo: .caption)
                    .foregroundStyle(DesignTokens.Aurora.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Picker("", selection: selection) {
                ForEach(ScreenshotImageQuality.allCases, id: \.self) { quality in
                    Text(quality.localizedTitle).tag(quality)
                }
            }
            .labelsHidden()
            .frame(width: 130)
            .padding(.top, 2)
        }
    }

    // MARK: - 存储路径

    private func refreshSavePaths() {
        screenshotSavePath = Defaults.screenshotSaveDirectory.path
        recordingSavePath = Defaults.recordingSaveDirectory.path
    }

    private func chooseDirectory(current: URL, commit: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = current
        panel.prompt = L10n.savePathChoose
        if panel.runModal() == .OK, let url = panel.url {
            commit(url)
        }
    }

    private func revealDirectory(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}

/// 文件名规则预设选项（对齐参考实现 FilenameRuleCard.Preset）。
private enum FilenamePresetOption: String, CaseIterable, Identifiable {
    case custom
    case short
    case compact
    case unique
    case counter
    case restore

    var id: String { rawValue }

    var title: String {
        switch self {
        case .custom: return L10n.filenameRulePresetCustom
        case .short: return L10n.filenameRulePresetShort
        case .compact: return L10n.filenameRulePresetCompact
        case .unique: return L10n.filenameRulePresetUnique
        case .counter: return L10n.filenameRulePresetCounter
        case .restore: return L10n.filenameRulePresetRestore
        }
    }
}

/// 文件名模板变量按钮。
private enum FilenameTemplateToken: String, CaseIterable, Identifiable {
    case date
    case time
    case daily
    case random
    case size

    var id: String { rawValue }

    var displayText: String {
        switch self {
        case .date: return "{date}"
        case .time: return "{time}"
        case .daily: return "{daily:3}"
        case .random: return "{rand:4}"
        case .size: return "{width}x{height}"
        }
    }

    var tokenText: String {
        switch self {
        case .date: return "{date}"
        case .time: return "{time}"
        case .daily: return "{daily:3}"
        case .random: return "{rand:4}"
        case .size: return "{width}x{height}"
        }
    }
}

private enum FilenameField {
    case image
    case recording
}

/// 窗口截图阴影实时预览（对齐参考实现 ShadowPreviewView 视觉）。
private struct WindowShadowPreview: View {
    let shadowSize: CGFloat
    let isEnabled: Bool

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // 桌面背景：仅背景裁剪圆角，保证卡片投影不被裁掉。
                LinearGradient(
                    colors: [
                        Color(red: 0.74, green: 0.78, blue: 0.85),
                        Color(red: 0.60, green: 0.64, blue: 0.72),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                let cardW = min(geo.size.width * 0.56, 210)
                let cardH: CGFloat = 64
                let lift = isEnabled ? min(shadowSize, 60) * 0.10 : 0
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.white)
                    .frame(width: cardW, height: cardH)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(Color(white: 0.93))
                            .frame(height: 16)
                    }
                    .overlay(alignment: .topLeading) {
                        HStack(spacing: 5) {
                            Circle().fill(Color(red: 1.00, green: 0.37, blue: 0.35)).frame(width: 7, height: 7)
                            Circle().fill(Color(red: 1.00, green: 0.74, blue: 0.18)).frame(width: 7, height: 7)
                            Circle().fill(Color(red: 0.31, green: 0.79, blue: 0.31)).frame(width: 7, height: 7)
                        }
                        .padding(.leading, 9)
                        .padding(.top, 4.5)
                    }
                    // 先裁圆角（标题栏条收进圆角内），再投影——投影在裁剪之后，得以保留。
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .shadow(
                        color: isEnabled ? Color.black.opacity(0.42) : .clear,
                        radius: isEnabled ? shadowSize * 0.62 : 0,
                        x: 0,
                        y: isEnabled ? -shadowSize * 0.30 : 0
                    )
                    .position(x: geo.size.width / 2, y: geo.size.height / 2 + lift)
            }
        }
        .frame(height: 120)
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.white.opacity(0.15), lineWidth: 1)
        )
    }
}

/// 美化预设色块（对齐参考实现 BeautifySettingsSwatchView）。
private struct BeautifyPresetSwatch: View {
    let preset: BeautifyPreset
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                swatchContent
            }
            .frame(width: 24, height: 24)
            .clipShape(Circle())
            .overlay(
                Circle()
                    .stroke(
                        isSelected ? DesignTokens.Aurora.accent : Color.white.opacity(0.25),
                        lineWidth: isSelected ? 2 : 0.5
                    )
            )
        }
        .buttonStyle(.plain)
        .help(preset.displayName)
        .accessibilityLabel(preset.displayName)
    }

    @ViewBuilder
    private var swatchContent: some View {
        if preset.isTransparent {
            Canvas { context, size in
                let square: CGFloat = 4
                var y: CGFloat = 0
                var row = 0
                while y < size.height {
                    var x: CGFloat = 0
                    var col = 0
                    while x < size.width {
                        let isLight = (row + col) % 2 == 0
                        context.fill(
                            Path(CGRect(x: x, y: y, width: square, height: square)),
                            with: .color(isLight ? Color.white : Color(white: 0.85))
                        )
                        x += square
                        col += 1
                    }
                    y += square
                    row += 1
                }
            }
        } else if preset.isWallpaper {
            LinearGradient(
                colors: [
                    Color(red: 0.55, green: 0.75, blue: 0.92),
                    Color(red: 0.40, green: 0.65, blue: 0.45),
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        } else {
            LinearGradient(
                colors: [Color(preset.startColor), Color(preset.endColor)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}

/// 一行存储路径：标题 + 当前路径 + 「选择」「显示」按钮。
private struct SavePathRow: View {
    let title: String
    let path: String
    let onChoose: () -> Void
    let onReveal: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title)
                    .scaledSystemFont(DesignTokens.SettingsTypography.toggleTitle, weight: .medium)
                    .foregroundStyle(.primary)
                Spacer(minLength: 0)
                Button(L10n.savePathChoose, action: onChoose)
                    .controlSize(.small)
                Button(L10n.savePathReveal, action: onReveal)
                    .controlSize(.small)
            }
            Text(path)
                .scaledSystemFont(11, relativeTo: .caption)
                .foregroundStyle(DesignTokens.Aurora.muted)
                .lineLimit(1)
                .truncationMode(.middle)
                .monospaced()
        }
    }
}

private struct ToolbarSettingsPaneRepresentable: NSViewRepresentable {
    /// 该设置面板直接读写 `Defaults.toolbarLayout`（UserDefaults
    /// "editor.toolbarLayout"），编辑器也直接读它，因此这里是唯一数据源，
    /// 不需要再桥接回 captureSettings（那会丢弃面板支持的完整工具集）。
    func makeNSView(context: Context) -> ToolbarSettingsPane {
        ToolbarSettingsPane()
    }

    func updateNSView(_ nsView: ToolbarSettingsPane, context: Context) {}
}
