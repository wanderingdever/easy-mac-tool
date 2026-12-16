import CoreGraphics
import Foundation

nonisolated enum SwitcherAppsToShow: String, Codable, CaseIterable, Identifiable {
    case all
    case active
    case nonActive
    /// 仅显示光标所在位置的窗口（对齐 AltTab `appsToShow == .underCursor`）。
    case underCursor
    /// 仅显示光标所在位置所属应用的窗口（对齐 AltTab `appsToShow == .appUnderCursor`）。
    case appUnderCursor

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all: return "全部应用"
        case .active: return "仅活跃应用"
        case .nonActive: return "非活跃应用"
        case .underCursor: return "光标下窗口"
        case .appUnderCursor: return "光标下应用"
        }
    }
}

nonisolated enum SwitcherWindowOrder: String, Codable, CaseIterable, Identifiable {
    case recentlyFocused
    case alphabetical
    /// 按窗口创建顺序（用 CGWindowID 递增近似，见方案 D3）。
    case recentlyCreated
    /// 按窗口所在 Space 分组，组内保持 MRU（见方案 D4）。
    case space

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .recentlyFocused: return "最近聚焦"
        case .alphabetical: return "字母顺序"
        case .recentlyCreated: return "最近创建"
        case .space: return "按空间"
        }
    }
}

nonisolated enum SwitcherScreensToShow: String, Codable, CaseIterable, Identifiable {
    case all
    case showingSwitcher

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all: return "所有屏幕"
        case .showingSwitcher: return "切换器所在屏幕"
        }
    }
}

nonisolated enum SwitcherTabGrouping: String, Codable, CaseIterable, Identifiable {
    case singleWindow
    case separateWindows

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .singleWindow: return "合并同标题窗口"
        case .separateWindows: return "显示为独立窗口"
        }
    }
}

/// 空间范围（对齐 AltTab `spacesToShow`），替代原 `currentSpaceOnly: Bool`。
nonisolated enum SwitcherSpacesToShow: String, Codable, CaseIterable, Identifiable {
    /// 全部空间（跨桌面）。
    case all
    /// 仅当前可见空间（默认）。
    case visible
    /// 仅非可见空间（其他桌面）。
    case nonVisible

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .all: return "全部空间"
        case .visible: return "仅可见空间"
        case .nonVisible: return "仅非可见空间"
        }
    }
}

/// 离屏 / 特殊窗口的呈现方式（对齐 AltTab `ShowHowPreference`）。
nonisolated enum SwitcherShowHow: String, Codable, CaseIterable, Identifiable {
    /// 正常显示在列表中。
    case show
    /// 完全不显示。
    case hide
    /// 保留在列表中但排到末尾。
    case atEnd

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .show: return "显示"
        case .hide: return "隐藏"
        case .atEnd: return "排到末尾"
        }
    }
}

/// One configurable global shortcut. Each shortcut has its own key combo,
/// window filter set, and release behavior.
struct ShortcutConfig: Codable, Identifiable, Hashable {
    let id: UUID
    var name: String
    var keyCode: CGKeyCode
    /// Stored as `UInt64` (CGEventFlags.rawValue) for Codable synthesis.
    var modifiersRaw: UInt64
    var minimizedWindows: SwitcherShowHow
    var hiddenWindows: SwitcherShowHow
    var fullscreenWindows: SwitcherShowHow
    var showWindowless: Bool
    /// 空间范围。默认 `.visible`：切换器只列当前桌面可见窗口；`.all` 可跨桌面切换。
    var spacesToShow: SwitcherSpacesToShow
    /// 每个应用只显示一个主窗口（优先当前聚焦窗口）。
    var showMainWindowOnly: Bool
    var screensToShow: SwitcherScreensToShow
    var tabGrouping: SwitcherTabGrouping
    var releaseBehavior: ReleaseBehavior
    /// Per-shortcut preview thumbnail size. Different shortcuts can use
    /// different sizes — e.g. a primary shortcut uses small previews while
    /// a secondary shortcut uses large ones.
    var previewSize: AppSettings.PreviewSize
    /// 展示模式覆盖。`nil` = 跟随全局 `AppSettings.switcherStyle`。
    var styleOverride: AppSettings.SwitcherStyle?
    var appsToShow: SwitcherAppsToShow
    var windowOrder: SwitcherWindowOrder
    /// 本快捷键不参与切换器的应用 bundleID 名单。
    var excludedBundleIDs: [String]
    /// Default shortcuts cannot be renamed or deleted.
    var isDefault: Bool
    var isSecondaryPreset: Bool

    /// What to do when the hold-modifier is released while the switcher is open.
    enum ReleaseBehavior: String, Codable, CaseIterable, Identifiable {
        case focus   // 释放后聚焦
        case hold    // 按住（需按 Enter 确认）
        var id: String { rawValue }
        var displayName: String {
            switch self {
            case .focus: return "释放后聚焦"
            case .hold: return "按住（Enter 确认）"
            }
        }
    }

    init(id: UUID = UUID(),
         name: String,
         keyCode: CGKeyCode,
         modifiers: CGEventFlags,
         minimizedWindows: SwitcherShowHow = .hide,
         hiddenWindows: SwitcherShowHow = .hide,
         fullscreenWindows: SwitcherShowHow = .show,
         showWindowless: Bool = true,
         spacesToShow: SwitcherSpacesToShow = .visible,
         showMainWindowOnly: Bool = false,
         screensToShow: SwitcherScreensToShow = .all,
         tabGrouping: SwitcherTabGrouping = .singleWindow,
         releaseBehavior: ReleaseBehavior = .focus,
         previewSize: AppSettings.PreviewSize = .small,
         styleOverride: AppSettings.SwitcherStyle? = nil,
         appsToShow: SwitcherAppsToShow = .all,
         windowOrder: SwitcherWindowOrder = .recentlyFocused,
         excludedBundleIDs: [String] = [],
         isDefault: Bool = false,
         isSecondaryPreset: Bool = false) {
        self.id = id
        self.name = name
        self.keyCode = keyCode
        self.modifiersRaw = modifiers.rawValue
        self.minimizedWindows = minimizedWindows
        self.hiddenWindows = hiddenWindows
        self.fullscreenWindows = fullscreenWindows
        self.showWindowless = showWindowless
        self.spacesToShow = spacesToShow
        self.showMainWindowOnly = showMainWindowOnly
        self.screensToShow = screensToShow
        self.tabGrouping = tabGrouping
        self.releaseBehavior = releaseBehavior
        self.previewSize = previewSize
        self.styleOverride = styleOverride
        self.appsToShow = appsToShow
        self.windowOrder = windowOrder
        self.excludedBundleIDs = excludedBundleIDs
        self.isDefault = isDefault
        self.isSecondaryPreset = isSecondaryPreset
    }

    var modifiers: CGEventFlags {
        get { CGEventFlags(rawValue: modifiersRaw) }
        set { modifiersRaw = newValue.rawValue }
    }

    var isUnset: Bool { keyCode == KeyComboFormatter.unboundKeyCode }

    var keyCombo: CaptureShortcut {
        get { CaptureShortcut(keyCode: keyCode, modifiers: modifiers) }
        set {
            keyCode = newValue.keyCode
            modifiersRaw = newValue.modifiersRaw
        }
    }

    var defaultKeyCombo: CaptureShortcut {
        if isDefault { return Self.defaults[0].keyCombo }
        if isSecondaryPreset { return Self.defaults[1].keyCombo }
        return CaptureShortcut()
    }

    // MARK: - Codable (backward compatibility)

    /// Custom decoder: tolerates persisted shortcuts from older versions that
    /// lack the `previewSize` field by falling back to `.small`.
    private enum CodingKeys: String, CodingKey {
        case id, name, keyCode, modifiersRaw
        case minimizedWindows, hiddenWindows, fullscreenWindows, showWindowless
        case spacesToShow, showMainWindowOnly, screensToShow, tabGrouping
        case releaseBehavior, previewSize, styleOverride, appsToShow, windowOrder
        case excludedBundleIDs, isDefault, isSecondaryPreset
        // 旧存档键：仅用于解码迁移，encode 不再写出。
        case showMinimized, showHidden, showFullscreen, currentSpaceOnly
    }

    /// 旧 Bool（true = 显示 / false = 隐藏）→ 三态。见方案 1.2 迁移规则。
    private static func migratedShowHow(_ legacy: Bool?,
                                        default fallback: SwitcherShowHow) -> SwitcherShowHow {
        guard let legacy else { return fallback }
        return legacy ? .show : .hide
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        let storedName = try c.decode(String.self, forKey: .name)
        name = storedName
        let storedKeyCode = try c.decode(CGKeyCode.self, forKey: .keyCode)
        let storedModifiers = try c.decode(UInt64.self, forKey: .modifiersRaw)
        modifiersRaw = storedModifiers
        keyCode = KeyComboFormatter.migratedKeyCode(storedKeyCode, modifiersRaw: storedModifiers)
        minimizedWindows = try c.decodeIfPresent(SwitcherShowHow.self, forKey: .minimizedWindows)
            ?? Self.migratedShowHow(try c.decodeIfPresent(Bool.self, forKey: .showMinimized),
                                    default: .hide)
        hiddenWindows = try c.decodeIfPresent(SwitcherShowHow.self, forKey: .hiddenWindows)
            ?? Self.migratedShowHow(try c.decodeIfPresent(Bool.self, forKey: .showHidden),
                                    default: .hide)
        fullscreenWindows = try c.decodeIfPresent(SwitcherShowHow.self, forKey: .fullscreenWindows)
            ?? Self.migratedShowHow(try c.decodeIfPresent(Bool.self, forKey: .showFullscreen),
                                    default: .show)
        showWindowless = try c.decodeIfPresent(Bool.self, forKey: .showWindowless) ?? true
        if let spaces = try c.decodeIfPresent(SwitcherSpacesToShow.self, forKey: .spacesToShow) {
            spacesToShow = spaces
        } else if let legacySpaceOnly = try c.decodeIfPresent(Bool.self, forKey: .currentSpaceOnly) {
            // 旧 currentSpaceOnly=true 等价于「仅可见空间」，false 等价于「全部空间」。
            spacesToShow = legacySpaceOnly ? .visible : .all
        } else {
            spacesToShow = .visible
        }
        showMainWindowOnly = try c.decodeIfPresent(Bool.self, forKey: .showMainWindowOnly) ?? false
        screensToShow = try c.decodeIfPresent(SwitcherScreensToShow.self, forKey: .screensToShow) ?? .all
        tabGrouping = try c.decodeIfPresent(SwitcherTabGrouping.self, forKey: .tabGrouping) ?? .singleWindow
        releaseBehavior = try c.decodeIfPresent(ReleaseBehavior.self, forKey: .releaseBehavior) ?? .focus
        previewSize = try c.decodeIfPresent(AppSettings.PreviewSize.self, forKey: .previewSize) ?? .small
        styleOverride = try c.decodeIfPresent(AppSettings.SwitcherStyle.self, forKey: .styleOverride)
        appsToShow = try c.decodeIfPresent(SwitcherAppsToShow.self, forKey: .appsToShow) ?? .all
        windowOrder = try c.decodeIfPresent(SwitcherWindowOrder.self, forKey: .windowOrder) ?? .recentlyFocused
        excludedBundleIDs = try c.decodeIfPresent([String].self, forKey: .excludedBundleIDs) ?? []
        let isPrimary = try c.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        isDefault = isPrimary
        let originalModifiers: CGEventFlags = [.maskCommand, .maskShift]
        let matchesOriginalSecondary = !isPrimary && storedName == "快捷键 2" && storedKeyCode == 0x30 &&
            storedModifiers == originalModifiers.rawValue
        isSecondaryPreset = try c.decodeIfPresent(Bool.self, forKey: .isSecondaryPreset) ?? matchesOriginalSecondary
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(keyCode, forKey: .keyCode)
        try c.encode(modifiersRaw, forKey: .modifiersRaw)
        try c.encode(minimizedWindows, forKey: .minimizedWindows)
        try c.encode(hiddenWindows, forKey: .hiddenWindows)
        try c.encode(fullscreenWindows, forKey: .fullscreenWindows)
        try c.encode(showWindowless, forKey: .showWindowless)
        try c.encode(spacesToShow, forKey: .spacesToShow)
        try c.encode(showMainWindowOnly, forKey: .showMainWindowOnly)
        try c.encode(screensToShow, forKey: .screensToShow)
        try c.encode(tabGrouping, forKey: .tabGrouping)
        try c.encode(releaseBehavior, forKey: .releaseBehavior)
        try c.encode(previewSize, forKey: .previewSize)
        try c.encodeIfPresent(styleOverride, forKey: .styleOverride)
        try c.encode(appsToShow, forKey: .appsToShow)
        try c.encode(windowOrder, forKey: .windowOrder)
        try c.encode(excludedBundleIDs, forKey: .excludedBundleIDs)
        try c.encode(isDefault, forKey: .isDefault)
        try c.encode(isSecondaryPreset, forKey: .isSecondaryPreset)
    }

    /// `true` for the Cmd+Shift+Tab-style backward variant (Shift is part of the
    /// configured modifiers). Forward variants return `false`.
    var isBackward: Bool { modifiers.contains(.maskShift) }

    /// A human-readable description of the key combo, e.g. "⌘⇥".
    var displayString: String { KeyComboFormatter.format(keyCode: keyCode, modifiers: modifiers) }

    /// Default presets so the switcher works out of the box. The first one is
    /// locked (cannot be renamed or deleted).
    static let defaults: [ShortcutConfig] = [
        ShortcutConfig(name: "默认",
                       keyCode: 0x30,         // Tab
                       modifiers: .maskCommand,
                       isDefault: true),
        ShortcutConfig(name: "快捷键 2",
                       keyCode: 0x30,         // Tab
                       modifiers: [.maskCommand, .maskShift],
                       isSecondaryPreset: true)
    ]
}

/// Renders a (keyCode, modifiers) combo as a macOS-style label, e.g. "⌘⇥".
nonisolated enum KeyComboFormatter {
    static let unboundKeyCode = CGKeyCode.max

    /// Older settings used zero for both A and a cleared shortcut. Clear
    /// always stored empty modifiers. Missing editor overrides use defaults.
    static func migratedKeyCode(_ keyCode: CGKeyCode, modifiersRaw: UInt64) -> CGKeyCode {
        keyCode == 0 && modifiersRaw == 0 ? unboundKeyCode : keyCode
    }

    static func format(keyCode: CGKeyCode, modifiers: CGEventFlags) -> String {
        guard keyCode != unboundKeyCode else { return "未设置" }
        var s = ""
        if modifiers.contains(.maskControl) { s += "⌃" }
        if modifiers.contains(.maskAlternate) { s += "⌥" }
        if modifiers.contains(.maskShift) { s += "⇧" }
        if modifiers.contains(.maskCommand) { s += "⌘" }
        s += label(for: keyCode)
        return s
    }

    /// Whether the key code is a standalone function key. These are the only
    /// bare keys allowed as global shortcuts, matching the reference recorder.
    static func isFunctionKey(_ code: CGKeyCode) -> Bool {
        let functionKeys: Set<CGKeyCode> = [
            0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64,
            0x65, 0x6D, 0x67, 0x6F, 0x69, 0x6B, 0x71, 0x6A,
            0x40, 0x4F, 0x50, 0x5A
        ]
        return functionKeys.contains(code)
    }

    private static func label(for code: CGKeyCode) -> String {
        switch code {
        case 0x30: return "⇥"
        case 0x24: return "↩"
        case 0x35: return "⎋"
        case 0x31: return "Space"
        case 0x33: return "Delete"
        case 0x75: return "Fwd Del"
        case 0x73: return "Home"
        case 0x77: return "End"
        case 0x74: return "PgUp"
        case 0x79: return "PgDn"
        case 0x7B: return "←"
        case 0x7C: return "→"
        case 0x7D: return "↓"
        case 0x7E: return "↑"
        case 0x7A: return "F1"
        case 0x78: return "F2"
        case 0x63: return "F3"
        case 0x76: return "F4"
        case 0x60: return "F5"
        case 0x61: return "F6"
        case 0x62: return "F7"
        case 0x64: return "F8"
        case 0x65: return "F9"
        case 0x6D: return "F10"
        case 0x67: return "F11"
        case 0x6F: return "F12"
        case 0x69: return "F13"
        case 0x6B: return "F14"
        case 0x71: return "F15"
        case 0x6A: return "F16"
        case 0x40: return "F17"
        case 0x4F: return "F18"
        case 0x50: return "F19"
        case 0x5A: return "F20"
        default:
            if let value = UCKeyTranslateMapper.char(for: code),
               let scalar = Unicode.Scalar(value) {
                return String(scalar)
            }
            return "Key\(code)"
        }
    }
}

/// Bridges virtual key codes to a printable character without importing Carbon.
/// Covers the common letters / digits; everything else falls back to the raw code.
nonisolated private enum UCKeyTranslateMapper {
    static func char(for code: CGKeyCode) -> UInt32? {
        switch code {
        case 0x00: return 0x61   // a
        case 0x0B: return 0x62   // b
        case 0x08: return 0x63   // c
        case 0x02: return 0x64   // d
        case 0x0E: return 0x65   // e
        case 0x03: return 0x66   // f
        case 0x05: return 0x67   // g
        case 0x04: return 0x68   // h
        case 0x22: return 0x69   // i
        case 0x26: return 0x6A   // j
        case 0x28: return 0x6B   // k
        case 0x25: return 0x6C   // l
        case 0x2E: return 0x6D   // m
        case 0x2D: return 0x6E   // n
        case 0x1F: return 0x6F   // o
        case 0x23: return 0x70   // p
        case 0x0C: return 0x71   // q
        case 0x0F: return 0x72   // r
        case 0x01: return 0x73   // s
        case 0x11: return 0x74   // t
        case 0x20: return 0x75   // u
        case 0x09: return 0x76   // v
        case 0x0D: return 0x77   // w
        case 0x07: return 0x78   // x
        case 0x10: return 0x79   // y
        case 0x06: return 0x7A   // z
        case 0x1D: return 0x30   // 0
        case 0x12: return 0x31   // 1
        case 0x13: return 0x32   // 2
        case 0x14: return 0x33   // 3
        case 0x15: return 0x34   // 4
        case 0x17: return 0x35   // 5
        case 0x16: return 0x36   // 6
        case 0x1A: return 0x37   // 7
        case 0x1C: return 0x38   // 8
        case 0x19: return 0x39   // 9
        default: return nil
        }
    }
}
