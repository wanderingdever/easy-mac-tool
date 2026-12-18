import Combine
import CoreGraphics
import Foundation
import os

/// App-wide settings, persisted to the settings module as JSON. Shared with both the
/// SwiftUI settings window (via `@EnvironmentObject`) and the runtime services
/// (`HotkeyManager`, `WindowEnumerator`, `ScreenCaptureManager`).
@MainActor
final class AppSettings: ObservableObject {
    private static let logger = Logger(subsystem: "com.easymactool", category: "AppSettings")
    /// Which screen the switcher panel appears on (global — applies to all
    /// shortcuts). Per-shortcut preview size lives on `ShortcutConfig`.
    @Published var displayTarget: DisplayTarget = .active { didSet { debouncePersist() } }
    @Published var shortcuts: [ShortcutConfig] = ShortcutConfig.defaults { didSet { debouncePersist() } }
    /// Global hotkey to summon the clipboard history panel.
    @Published var clipboardShortcut: ShortcutConfig = AppSettings.defaultClipboardShortcut { didSet { debouncePersist() } }
    /// Max number of clipboard entries to keep.
    @Published var clipboardHistoryLimit: Int = 100 { didSet { debouncePersist() } }
    /// When true, re-selecting a clipboard item auto-pastes into the previously
    /// frontmost app (Paste-style). When false, only copies back to clipboard.
    @Published var clipboardAutoPaste: Bool = true { didSet { debouncePersist() } }
    /// 默认纯文本粘贴：开启后重新选中历史条目时只写回纯文本（剥掉 RTF/格式），
    /// 适合代码/网页粘贴场景。图片/文件/颜色条目不受影响。
    @Published var clipboardPlainPaste: Bool = false { didSet { debouncePersist() } }
    /// Lets users suspend clipboard observation without quitting the app.
    @Published var clipboardCapturingEnabled: Bool = true { didSet { debouncePersist() } }
    /// Whether clipboard history is retained across launches. Disabling this
    /// keeps the current in-memory session but removes on-disk history.
    @Published var clipboardPersistentHistoryEnabled: Bool = true { didSet { debouncePersist() } }
    /// 用户可配置的「忽略来源 app」bundleID 列表：这些 app 复制的剪贴板内容
    /// 不被记录（如 IM、特定工具）。在硬编码密码黑名单之上叠加。
    @Published var ignoredClipboardApps: [String] = [] { didSet { debouncePersist() } }
    /// 链接预览网络请求策略。默认关闭；手动模式仅在用户点击卡片按钮后请求。
    @Published var clipboardLinkPreviewMode: LinkPreviewMode = .disabled { didSet { debouncePersist() } }
    /// 忽略敏感内容：密码管理器约定标记（ConcealedType 等）与浏览器疑似密码。
    /// 默认开——关闭会改变既有安全行为（密码会被记录），属用户显式选择。
    @Published var clipboardIgnoreConfidentialContent: Bool = true { didSet { debouncePersist() } }
    /// 忽略临时内容（org.nspasteboard.TransientType）。默认开。
    @Published var clipboardIgnoreTransientContent: Bool = true { didSet { debouncePersist() } }
    /// 屏幕共享/录屏时隐藏剪切板面板（面板 window.sharingType = .none）。
    /// 说明：macOS 无公开「是否正在共享」API，开启后该面板在任何屏幕捕获
    ///（含普通截图）中均不可见，而非仅共享时隐藏。
    @Published var clipboardHideDuringScreenSharing: Bool = false { didSet { debouncePersist() } }
    /// 历史保留策略（时间维度），与「最大保留条数」叠加生效。
    @Published var clipboardRetentionPolicy: ClipboardRetentionPolicy = .forever { didSet { debouncePersist() } }
    /// 复制 / 粘贴提示音（系统音）。默认关，避免打扰。
    @Published var clipboardSoundEffectsEnabled: Bool = false { didSet { debouncePersist() } }
    /// 窗口切换功能全局开关。关闭后所有窗口切换快捷键透传至系统，
    /// 恢复 macOS 原生 Cmd+Tab 行为。
    @Published var windowSwitcherEnabled: Bool = true { didSet { debouncePersist() } }
    /// 鼠标悬停到缩略图上时是否直接移动键盘选中项。
    @Published var mouseHoverSelects: Bool = false { didSet { debouncePersist() } }
    /// 切换器的展示模式：缩略图 / 应用图标 / 标题列表。
    @Published var switcherStyle: SwitcherStyle = .thumbnails { didSet { debouncePersist() } }
    /// 缩略图上的状态角标（Space 编号 / 隐藏 / 全屏 / 最小化）总开关。
    @Published var switcherStatusBadgesEnabled: Bool = true { didSet { debouncePersist() } }
    /// 悬停/选中窗口时在切换器另一侧显示大预览面板。
    @Published var switcherLargePreviewEnabled: Bool = true { didSet { debouncePersist() } }
    /// 标题的省略位置（首 / 中 / 尾）。
    @Published var switcherTitleTruncation: SwitcherTitleTruncation = .end { didSet { debouncePersist() } }
    /// 是否用三指左右滑动呼出/切换窗口。
    @Published var trackpadSwipeEnabled: Bool = false { didSet { debouncePersist() } }

    // MARK: - 截图录屏
    /// 截图/录屏模块设置：快捷键、录制输出、编辑器工具栏布局。
    @Published var captureSettings = CaptureSettings() { didSet { debouncePersist() } }

    // MARK: - 系统监控
    /// 系统监控总开关。关闭时不采样、不启动定时器、菜单栏不渲染指标块（零开销）。
    @Published var systemMonitorEnabled: Bool = false { didSet { debouncePersist() } }
    /// 采样间隔（秒）。
    @Published var monitorInterval: Int = 2 {
        didSet {
            let normalized = Self.normalizedMonitorInterval(monitorInterval)
            if monitorInterval != normalized {
                monitorInterval = normalized
                return
            }
            debouncePersist()
        }
    }
    /// 温度单位（TemperatureUnit.rawValue）。
    @Published var temperatureUnit: String = TemperatureUnit.celsius.rawValue { didSet { debouncePersist() } }
    /// 各菜单栏指标是否启用（key: MenuBarMetric.settingsKey → enabled）。
    @Published var menuBarMetrics: [String: Bool] = [:] { didSet { debouncePersist() } }
    /// 菜单栏指标显示顺序（MenuBarMetric.rawValue 数组）。
    @Published var menuBarMetricOrder: [String] = [] { didSet { debouncePersist() } }
    /// 设置页预览区各 section 是否显示。
    @Published var monitorShowCPU: Bool = true { didSet { debouncePersist() } }
    @Published var monitorShowGPU: Bool = true { didSet { debouncePersist() } }
    @Published var monitorShowMemory: Bool = true { didSet { debouncePersist() } }
    @Published var monitorShowNetwork: Bool = true { didSet { debouncePersist() } }
    @Published var monitorShowDisk: Bool = true { didSet { debouncePersist() } }
    @Published var monitorShowPower: Bool = true { didSet { debouncePersist() } }
    @Published var monitorShowFan: Bool = true { didSet { debouncePersist() } }

    // MARK: - 窗口布局
    /// 控制键盘布局快捷键、修饰键径向菜单与拖拽吸附。
    @Published var windowLayoutEnabled: Bool = false { didSet { debouncePersist() } }
    /// 键盘径向菜单开关。仅在迁移旧配置时决定是否创建中键映射。
    @Published var windowLayoutRadialEnabled: Bool = true { didSet { debouncePersist() } }
    /// 允许直接按住一个键，也支持区分左右的修饰键。
    @Published var windowLayoutRadialKeyTrigger: RadialKeyTrigger = .none { didSet { debouncePersist() } }
    /// 每个布局动作的自定义快捷键。
    @Published var windowLayoutShortcuts: [LayoutShortcut] = WindowLayoutAction.defaultShortcuts { didSet { debouncePersist() } }
    /// 拖动窗口到屏幕边缘时吸附并显示预览。关闭后不安装全局鼠标监听（零开销）。
    @Published var windowSnapEnabled: Bool = false { didSet { debouncePersist() } }

    private let defaults: any SettingsBacking
    private let storageKey = "appSettings.v1"
    /// 防抖 persist：0.5 秒内多次变更只执行最后一次，避免在视图更新周期中
    /// 同步 IO 以及频繁 persist 的性能开销。
    private var persistWorkItem: DispatchWorkItem?
    /// Suppresses observer-triggered persistence while applying one decoded snapshot.
    private var isLoading = false

    init(defaults: any SettingsBacking = ModuleStore.shared) {
        self.defaults = defaults
        isLoading = true
        load()
        isLoading = false
    }

    /// Shared 单例：供 AppDelegate 在 applicationDidFinishLaunching 中
    /// 直接创建 AppCoordinator 使用，与 SwiftUI @StateObject 持有的
    /// 是同一实例，保证设置变更实时同步到 HotkeyManager。
    static let shared = AppSettings()

    /// Default clipboard hotkey: Cmd+Shift+V.
    static let defaultClipboardShortcut = ShortcutConfig(
        name: "剪切板",
        keyCode: 0x09,                   // V
        modifiers: [.maskCommand, .maskShift],
        isDefault: true
    )

    nonisolated static func normalizedMonitorInterval(_ value: Int) -> Int {
        max(1, value)
    }

    func shortcutConflictMessage(
        keyCode: CGKeyCode,
        modifiers: CGEventFlags,
        excludingWindowShortcutID: UUID? = nil,
        includeClipboardShortcut: Bool = true,
        excludingLayoutAction: WindowLayoutAction? = nil,
        excludingCaptureAction: CaptureHotkeyAction? = nil
    ) -> String? {
        if windowLayoutEnabled && windowLayoutRadialEnabled,
           windowLayoutRadialKeyTrigger.keyCode == keyCode,
           ModifierBits.overlaps(windowLayoutRadialKeyTrigger.modifiersRaw, modifiers.rawValue) {
            return "已被键盘径向菜单使用"
        }
        return Self.globalShortcutConflictDescription(
            keyCode: keyCode,
            modifiers: modifiers,
            switcherShortcuts: shortcuts,
            clipboardShortcut: includeClipboardShortcut ? clipboardShortcut : nil,
            layoutShortcuts: windowLayoutShortcuts,
            excludingWindowShortcutID: excludingWindowShortcutID,
            excludingLayoutAction: excludingLayoutAction,
            capture: captureSettings,
            excludingCaptureAction: excludingCaptureAction
        )
    }

    static func globalShortcutConflictDescription(
        keyCode: CGKeyCode,
        modifiers: CGEventFlags,
        switcherShortcuts: [ShortcutConfig],
        clipboardShortcut: ShortcutConfig?,
        layoutShortcuts: [LayoutShortcut],
        excludingWindowShortcutID: UUID?,
        excludingLayoutAction: WindowLayoutAction? = nil,
        capture: CaptureSettings? = nil,
        excludingCaptureAction: CaptureHotkeyAction? = nil
    ) -> String? {
        let combo = CaptureShortcut(keyCode: keyCode, modifiers: modifiers)
        guard !combo.isUnset else { return nil }
        if Self.isReservedSystemCombo(keyCode: keyCode, modifiers: modifiers) {
            return "系统保留快捷键，不可使用"
        }
        if let existing = switcherShortcuts.first(where: {
            $0.id != excludingWindowShortcutID && !$0.isUnset && $0.keyCombo.overlaps(combo)
        }) {
            return "已被窗口切换快捷键「\(existing.name)」使用"
        }
        if let clipboardShortcut, !clipboardShortcut.isUnset, clipboardShortcut.keyCombo.overlaps(combo) {
            return "已被剪切板快捷键使用"
        }
        if let message = Self.layoutShortcutConflictDescription(
            keyCode: keyCode,
            modifiers: modifiers,
            excludingAction: excludingLayoutAction,
            shortcuts: layoutShortcuts
        ) {
            return message
        }
        if let capture, let action = CaptureHotkeyAction.allCases.first(where: {
            $0 != excludingCaptureAction && capture.shortcut(for: $0).overlaps(combo)
        }) {
            return "已被\(action.displayName)快捷键使用"
        }
        return nil
    }

    func editorShortcutConflictMessage(keyCode: CGKeyCode,
                                       modifiers: CGEventFlags,
                                       excluding action: EditorHotkeyAction) -> String? {
        let combo = CaptureShortcut(keyCode: keyCode, modifiers: modifiers)
        guard !combo.isUnset else { return nil }
        if let message = shortcutConflictMessage(keyCode: keyCode, modifiers: modifiers) {
            return message
        }
        return EditorHotkeyAction.allCases.first {
            $0 != action && captureSettings.shortcut(for: $0).overlaps(combo)
        }.map { "已被编辑器「\($0.displayName)」快捷键使用" }
    }

    static func layoutShortcutConflictDescription(
        keyCode: CGKeyCode,
        modifiers: CGEventFlags,
        excludingAction: WindowLayoutAction?,
        shortcuts: [LayoutShortcut]
    ) -> String? {
        let combo = CaptureShortcut(keyCode: keyCode, modifiers: modifiers)
        return shortcuts.first {
            $0.action != excludingAction && !$0.isUnset && $0.keyCombo.overlaps(combo)
        }.map { "已被窗口布局「\($0.action.displayName)」使用" }
    }

    /// 系统关键组合：不允许录制为全局快捷键。
    /// CGEventTap 匹配成功后会吞掉事件（return nil），录制这些组合会导致
    /// 所有 app 的退出/关窗/隐藏/Spotlight/强制退出/截图快捷键全局失效。
    nonisolated private static let reservedSystemCombos: [(keyCode: CGKeyCode, modifiers: CGEventFlags)] = [
        (0x0C, .maskCommand),                          // Cmd+Q 退出
        (0x0D, .maskCommand),                          // Cmd+W 关窗
        (0x04, .maskCommand),                          // Cmd+H 隐藏
        (0x2E, .maskCommand),                          // Cmd+M 最小化
        (0x31, .maskCommand),                          // Cmd+Space Spotlight
        (0x35, [.maskCommand, .maskAlternate]),        // Cmd+Option+Esc 强制退出
        (0x14, [.maskCommand, .maskShift]),            // Cmd+Shift+3 全屏截图
        (0x15, [.maskCommand, .maskShift]),            // Cmd+Shift+4 区域截图
        (0x17, [.maskCommand, .maskShift]),            // Cmd+Shift+5 截图工具
    ]

    /// 判断给定组合是否为系统保留快捷键。HotkeyManager.matchShortcut 也用
    /// 此做防御性排除：即使旧版本设置中已存留了保留组合，也不匹配不吞键。
    nonisolated static func isReservedSystemCombo(keyCode: CGKeyCode, modifiers: CGEventFlags) -> Bool {
        reservedSystemCombos.contains { $0.keyCode == keyCode && $0.modifiers.matchesShortcut(modifiers) }
    }

    /// Which screen the switcher panel appears on.
    enum DisplayTarget: String, Codable, CaseIterable, Identifiable {
        case active   // 活跃屏幕（键盘焦点所在）
        case mouse    // 包含鼠标的屏幕
        case menuBar  // 包含菜单栏的屏幕（主屏幕）
        var id: String { rawValue }
        var displayName: String {
            switch self {
            case .active:  return "活跃屏幕"
            case .mouse:   return "包含鼠标的屏幕"
            case .menuBar:  return "包含菜单栏的屏幕"
            }
        }
    }

    enum PreviewSize: String, Codable, CaseIterable, Identifiable {
        case small, medium, large
        var id: String { rawValue }
        var displayName: String {
            switch self {
            case .small: return "小"
            case .medium: return "中"
            case .large: return "大"
            }
        }
        var thumbnailWidth: CGFloat {
            switch self {
            case .small: return 180
            case .medium: return 260
            case .large: return 360
            }
        }
        var thumbnailHeight: CGFloat {
            switch self {
            case .small: return 120
            case .medium: return 170
            case .large: return 230
            }
        }
        var captureScale: Double {
            switch self {
            case .small: return 0.18
            case .medium: return 0.28
            case .large: return 0.40
            }
        }
    }

    enum SwitcherStyle: String, Codable, CaseIterable, Identifiable {
        case thumbnails
        case appIcons
        case titles

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .thumbnails: return "缩略图"
            case .appIcons: return "应用图标"
            case .titles: return "标题"
            }
        }
    }

    /// 切换器标题的省略位置。
    enum SwitcherTitleTruncation: String, Codable, CaseIterable, Identifiable {
        case start
        case middle
        case end

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .start: return "首部省略"
            case .middle: return "中部省略"
            case .end: return "尾部省略"
            }
        }
    }

    enum LinkPreviewMode: String, Codable, CaseIterable, Identifiable {
        case disabled
        case manual
        case automatic

        var id: String { rawValue }
        var displayName: String {
            switch self {
            case .disabled: return "关闭"
            case .manual: return "手动获取"
            case .automatic: return "自动获取"
            }
        }
    }

    /// 剪贴板历史保留策略（时间维度）。与「最大保留条数」叠加生效：
    /// 先按条数裁剪，再按时间裁剪。
    enum ClipboardRetentionPolicy: String, Codable, CaseIterable, Identifiable {
        case forever
        case oneDay
        case oneWeek
        case oneMonth
        case threeMonths

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .forever: return "永久保留"
            case .oneDay: return "1 天"
            case .oneWeek: return "7 天"
            case .oneMonth: return "30 天"
            case .threeMonths: return "90 天"
            }
        }

        /// 保留天数；forever 为 nil（不按时间裁剪）。
        var retentionDays: Int? {
            switch self {
            case .forever: return nil
            case .oneDay: return 1
            case .oneWeek: return 7
            case .oneMonth: return 30
            case .threeMonths: return 90
            }
        }
    }

    // MARK: - Persistence

    private func debouncePersist() {
        guard !isLoading else { return }
        persistWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.persist()
        }
        persistWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: item)
    }

    /// 退出时强制同步 flush：取消防抖 WorkItem，立即同步写入设置文件。
    /// 由 AppDelegate.applicationWillTerminate 调用，确保 0.5s 防抖窗口内的
    /// 变更在进程终止前落盘。
    func flushForTermination() {
        persistWorkItem?.cancel()
        persistWorkItem = nil
        persist()
    }

    private struct Persisted: Codable {
        var version: Int?
        var displayTarget: DisplayTarget?
        var shortcuts: [ShortcutConfig]
        var clipboardShortcut: ShortcutConfig?
        var clipboardHistoryLimit: Int?
        var clipboardAutoPaste: Bool?
        var clipboardPlainPaste: Bool?
        var clipboardCapturingEnabled: Bool?
        var clipboardPersistentHistoryEnabled: Bool?
        var ignoredClipboardApps: [String]?
        var clipboardLinkPreviewMode: LinkPreviewMode?
        /// v1 兼容字段；读取后迁移到 clipboardLinkPreviewMode。
        var clipboardLinkPreviewEnabled: Bool?
        var clipboardIgnoreConfidentialContent: Bool?
        var clipboardIgnoreTransientContent: Bool?
        var clipboardHideDuringScreenSharing: Bool?
        var clipboardRetentionPolicy: ClipboardRetentionPolicy?
        var clipboardSoundEffectsEnabled: Bool?
        var windowSwitcherEnabled: Bool?
        var mouseHoverSelects: Bool?
        var switcherStyle: SwitcherStyle?
        var switcherStatusBadgesEnabled: Bool?
        var switcherLargePreviewEnabled: Bool?
        var switcherTitleTruncation: SwitcherTitleTruncation?
        var trackpadSwipeEnabled: Bool?
        var captureSettings: CaptureSettings?

        // 系统监控
        var systemMonitorEnabled: Bool?
        var monitorInterval: Int?
        var temperatureUnit: String?
        var menuBarMetrics: [String: Bool]?
        var menuBarMetricOrder: [String]?
        var monitorShowCPU: Bool?
        var monitorShowGPU: Bool?
        var monitorShowMemory: Bool?
        var monitorShowNetwork: Bool?
        var monitorShowDisk: Bool?
        var monitorShowPower: Bool?
        var monitorShowFan: Bool?
        // 窗口布局
        var windowLayoutEnabled: Bool?
        var windowLayoutRadialEnabled: Bool?
        var windowLayoutRadialKeyTrigger: RadialKeyTrigger?
        var windowLayoutShortcuts: [LayoutShortcut]?
        var windowSnapEnabled: Bool?
    }

    private func persist() {
        let snapshot = Persisted(
            version: 2,
            displayTarget: displayTarget,
            shortcuts: shortcuts,
            clipboardShortcut: clipboardShortcut,
            clipboardHistoryLimit: clipboardHistoryLimit,
            clipboardAutoPaste: clipboardAutoPaste,
            clipboardPlainPaste: clipboardPlainPaste,
            clipboardCapturingEnabled: clipboardCapturingEnabled,
            clipboardPersistentHistoryEnabled: clipboardPersistentHistoryEnabled,
            ignoredClipboardApps: ignoredClipboardApps,
            clipboardLinkPreviewMode: clipboardLinkPreviewMode,
            clipboardLinkPreviewEnabled: nil,
            clipboardIgnoreConfidentialContent: clipboardIgnoreConfidentialContent,
            clipboardIgnoreTransientContent: clipboardIgnoreTransientContent,
            clipboardHideDuringScreenSharing: clipboardHideDuringScreenSharing,
            clipboardRetentionPolicy: clipboardRetentionPolicy,
            clipboardSoundEffectsEnabled: clipboardSoundEffectsEnabled,
            windowSwitcherEnabled: windowSwitcherEnabled,
            mouseHoverSelects: mouseHoverSelects,
            switcherStyle: switcherStyle,
            switcherStatusBadgesEnabled: switcherStatusBadgesEnabled,
            switcherLargePreviewEnabled: switcherLargePreviewEnabled,
            switcherTitleTruncation: switcherTitleTruncation,
            trackpadSwipeEnabled: trackpadSwipeEnabled,
            captureSettings: captureSettings,
            systemMonitorEnabled: systemMonitorEnabled,
            monitorInterval: monitorInterval,
            temperatureUnit: temperatureUnit,
            menuBarMetrics: menuBarMetrics,
            menuBarMetricOrder: menuBarMetricOrder,
            monitorShowCPU: monitorShowCPU,
            monitorShowGPU: monitorShowGPU,
            monitorShowMemory: monitorShowMemory,
            monitorShowNetwork: monitorShowNetwork,
            monitorShowDisk: monitorShowDisk,
            monitorShowPower: monitorShowPower,
            monitorShowFan: monitorShowFan,
            windowLayoutEnabled: windowLayoutEnabled,
            windowLayoutRadialEnabled: windowLayoutRadialEnabled,
            windowLayoutRadialKeyTrigger: windowLayoutRadialKeyTrigger,
            windowLayoutShortcuts: windowLayoutShortcuts,
            windowSnapEnabled: windowSnapEnabled
        )
        do {
            let data = try JSONEncoder().encode(snapshot)
            defaults.set(data, forKey: storageKey)
        } catch {
            // 编码失败此前静默 return，用户调整设置后重启即丢失，且无任何日志
            // 可诊断。记录错误日志便于排查（如 ShortcutConfig 字段类型变更
            // 未提供迁移路径导致编码器抛错）。设置本身仍保留在内存中，
            // 当前会话工作正常，仅持久化失败。
            Self.logger.error("Failed to encode settings for persistence: \(error.localizedDescription, privacy: .public). Settings remain in memory but won't survive restart.")
        }
    }

    private func load() {
        guard let data = defaults.data(forKey: storageKey) else { return }
        do {
            let snapshot = try JSONDecoder().decode(Persisted.self, from: data)
            if (snapshot.version ?? 1) < 2 {
                Self.logger.info("Migrating settings from schema v1; optional fields use defaults.")
            }
            if let dt = snapshot.displayTarget { displayTarget = dt }
            // 空数组时回退到默认快捷键，避免切换器再也呼不出来
            shortcuts = snapshot.shortcuts.isEmpty ? ShortcutConfig.defaults : snapshot.shortcuts
            if let cs = snapshot.clipboardShortcut { clipboardShortcut = cs }
            if let limit = snapshot.clipboardHistoryLimit { clipboardHistoryLimit = limit }
            if let autoPaste = snapshot.clipboardAutoPaste { clipboardAutoPaste = autoPaste }
            if let plainPaste = snapshot.clipboardPlainPaste { clipboardPlainPaste = plainPaste }
            if let capturingEnabled = snapshot.clipboardCapturingEnabled {
                clipboardCapturingEnabled = capturingEnabled
            }
            if let persistentHistory = snapshot.clipboardPersistentHistoryEnabled {
                clipboardPersistentHistoryEnabled = persistentHistory
            }
            if let ignoredApps = snapshot.ignoredClipboardApps {
                ignoredClipboardApps = ignoredApps
            }
            if let mode = snapshot.clipboardLinkPreviewMode {
                clipboardLinkPreviewMode = mode
            } else if let legacyEnabled = snapshot.clipboardLinkPreviewEnabled {
                clipboardLinkPreviewMode = legacyEnabled ? .automatic : .disabled
            }
            if let v = snapshot.clipboardIgnoreConfidentialContent {
                clipboardIgnoreConfidentialContent = v
            }
            if let v = snapshot.clipboardIgnoreTransientContent {
                clipboardIgnoreTransientContent = v
            }
            if let v = snapshot.clipboardHideDuringScreenSharing {
                clipboardHideDuringScreenSharing = v
            }
            if let v = snapshot.clipboardRetentionPolicy {
                clipboardRetentionPolicy = v
            }
            if let v = snapshot.clipboardSoundEffectsEnabled {
                clipboardSoundEffectsEnabled = v
            }
            if let wsEnabled = snapshot.windowSwitcherEnabled {
                windowSwitcherEnabled = wsEnabled
            }
            if let mouseHoverSelects = snapshot.mouseHoverSelects {
                self.mouseHoverSelects = mouseHoverSelects
            }
            if let switcherStyle = snapshot.switcherStyle {
                self.switcherStyle = switcherStyle
            }
            if let v = snapshot.switcherStatusBadgesEnabled {
                switcherStatusBadgesEnabled = v
            }
            if let v = snapshot.switcherLargePreviewEnabled {
                switcherLargePreviewEnabled = v
            }
            if let v = snapshot.switcherTitleTruncation {
                switcherTitleTruncation = v
            }
            if let trackpadSwipeEnabled = snapshot.trackpadSwipeEnabled {
                self.trackpadSwipeEnabled = trackpadSwipeEnabled
            }
            if let captureSettings = snapshot.captureSettings {
                self.captureSettings = captureSettings
            }
            if let v = snapshot.systemMonitorEnabled { systemMonitorEnabled = v }
            if let v = snapshot.monitorInterval {
                monitorInterval = Self.normalizedMonitorInterval(v)
            }
            if let v = snapshot.temperatureUnit { temperatureUnit = v }
            if let v = snapshot.menuBarMetrics { menuBarMetrics = v }
            if let v = snapshot.menuBarMetricOrder { menuBarMetricOrder = v }
            if let v = snapshot.monitorShowCPU { monitorShowCPU = v }
            if let v = snapshot.monitorShowGPU { monitorShowGPU = v }
            if let v = snapshot.monitorShowMemory { monitorShowMemory = v }
            if let v = snapshot.monitorShowNetwork { monitorShowNetwork = v }
            if let v = snapshot.monitorShowDisk { monitorShowDisk = v }
            if let v = snapshot.monitorShowPower { monitorShowPower = v }
            if let v = snapshot.monitorShowFan { monitorShowFan = v }
            if let v = snapshot.windowLayoutEnabled { windowLayoutEnabled = v }
            if let v = snapshot.windowLayoutRadialEnabled { windowLayoutRadialEnabled = v }
            if let v = snapshot.windowLayoutRadialKeyTrigger { windowLayoutRadialKeyTrigger = v }
            // 空数组时保持默认（默认无快捷键），不覆盖用户清空后的状态
            if let layouts = snapshot.windowLayoutShortcuts, !layouts.isEmpty {
                windowLayoutShortcuts = layouts
            }
            if let v = snapshot.windowSnapEnabled { windowSnapEnabled = v }
        } catch {
            // 解码失败会回落默认值，随后任何 didSet 都会把默认快照写回、覆盖
            // 原数据。先把原始 blob 另存一份，便于事后排查/手工恢复。
            if let raw = defaults.data(forKey: storageKey) {
                let stamp = Int(Date().timeIntervalSince1970)
                defaults.set(raw, forKey: "\(storageKey).backup.\(stamp)")
            }
            Self.logger.error("Failed to decode persisted settings: \(error.localizedDescription, privacy: .public). Using defaults.")
        }
    }
}
