import AppKit
import CoreGraphics
import Foundation

/// A global shortcut used by the capture module. Kept deliberately smaller
/// than `ShortcutConfig`; capture shortcuts only need a key combo.
nonisolated struct CaptureShortcut: Codable, Equatable {
    var keyCode: CGKeyCode
    var modifiersRaw: UInt64

    init(keyCode: CGKeyCode = KeyComboFormatter.unboundKeyCode, modifiers: CGEventFlags = []) {
        self.keyCode = keyCode
        self.modifiersRaw = modifiers.rawValue
    }

    var modifiers: CGEventFlags {
        get { CGEventFlags(rawValue: modifiersRaw) }
        set { modifiersRaw = newValue.rawValue }
    }

    var isUnset: Bool { keyCode == KeyComboFormatter.unboundKeyCode }

    private enum CodingKeys: String, CodingKey {
        case keyCode, modifiersRaw, isBound
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let storedKeyCode = try values.decode(CGKeyCode.self, forKey: .keyCode)
        modifiersRaw = try values.decode(UInt64.self, forKey: .modifiersRaw)
        if try values.decodeIfPresent(Bool.self, forKey: .isBound) == true {
            keyCode = storedKeyCode
        } else {
            keyCode = KeyComboFormatter.migratedKeyCode(storedKeyCode, modifiersRaw: modifiersRaw)
        }
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(keyCode, forKey: .keyCode)
        try values.encode(modifiersRaw, forKey: .modifiersRaw)
        // Disambiguate bare A from the legacy cleared key on the next launch.
        if keyCode == 0, modifiersRaw == 0 {
            try values.encode(true, forKey: .isBound)
        }
    }

    var displayString: String {
        KeyComboFormatter.format(keyCode: keyCode, modifiers: modifiers)
    }

    /// 编辑器内快捷键匹配：NSEvent 的修饰键转换成 CGEventFlags 四位后
    /// 与本组合精确比对。未设置的快捷键恒不匹配。
    func matches(_ event: NSEvent) -> Bool {
        guard !isUnset, CGKeyCode(event.keyCode) == keyCode else { return false }
        let ns = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        var cg: CGEventFlags = []
        if ns.contains(.command) { cg.insert(.maskCommand) }
        if ns.contains(.option)  { cg.insert(.maskAlternate) }
        if ns.contains(.shift)   { cg.insert(.maskShift) }
        if ns.contains(.control) { cg.insert(.maskControl) }
        return cg == modifiers
    }
}

/// Recording output format. GIF export can be added later without changing
/// the persisted model.
enum CaptureRecordingFormat: String, Codable, CaseIterable, Identifiable {
    case mp4

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .mp4: return "MP4"
        }
    }

    var fileExtension: String {
        switch self {
        case .mp4: return "mp4"
        }
    }
}

/// Tools and actions that can appear in the capture editor toolbar.
enum CaptureTool: String, Codable, CaseIterable, Identifiable {
    case undo
    case redo
    case rectangle
    case ellipse
    case arrow
    case pen
    case marker
    case mosaic
    case numbered
    case text
    case save
    case confirm
    case cancel
    case scrollCapture
    case pin
    case merge
    case colorPicker

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .undo: return "撤销"
        case .redo: return "重做"
        case .rectangle: return "矩形"
        case .ellipse: return "椭圆"
        case .arrow: return "箭头"
        case .pen: return "画笔"
        case .marker: return "高亮"
        case .mosaic: return "马赛克"
        case .numbered: return "序号"
        case .text: return "文字"
        case .save: return "保存"
        case .confirm: return "确认"
        case .cancel: return "取消"
        case .scrollCapture: return "长截图"
        case .pin: return "钉图"
        case .merge: return "图片合并"
        case .colorPicker: return "取色器"
        }
    }

    var systemImage: String {
        switch self {
        case .undo: return "arrow.uturn.backward"
        case .redo: return "arrow.uturn.forward"
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .arrow: return "arrow.right"
        case .pen: return "pencil.tip"
        case .marker: return "highlighter"
        case .mosaic: return "square.grid.3x3.square"
        case .numbered: return "number"
        case .text: return "textformat"
        case .save: return "square.and.arrow.down"
        case .confirm: return "checkmark"
        case .cancel: return "xmark"
        case .scrollCapture: return "arrow.down.doc"
        case .pin: return "pin"
        case .merge: return "square.on.square"
        case .colorPicker: return "eyedropper"
        }
    }
}

/// Persisted capture-module settings.
struct CaptureSettings: Codable, Equatable {
    var screenshotEnabled = true
    var recordingEnabled = true

    var screenshotShortcut = CaptureSettings.defaultShortcut(for: .screenshot)
    var countdownScreenshotShortcut = CaptureSettings.defaultShortcut(for: .countdownScreenshot)
    var recordingShortcut = CaptureSettings.defaultShortcut(for: .recording)
    var stopRecordingShortcut = CaptureSettings.defaultShortcut(for: .stopRecording)
    var colorPickerShortcut = CaptureSettings.defaultShortcut(for: .colorPicker)
    var pinClipboardImageShortcut = CaptureSettings.defaultShortcut(for: .pinClipboardImage)
    var mergeImagesShortcut = CaptureSettings.defaultShortcut(for: .mergeImages)
    var presetAreaShortcut = CaptureSettings.defaultShortcut(for: .presetArea)

    /// 固定尺寸预设区域截图（`presetAreaShortcut`）的选区大小，逻辑点。
    var presetAreaWidth = 400
    var presetAreaHeight = 300

    // 编辑器面板内快捷键（仅编辑器窗口内生效，不进全局路由）。
    // 按 EditorHotkeyAction.rawValue 存字典：新增动作只需加枚举 case 与默认键，
    // 不必再添加存储字段（也不必同步 init/CodingKeys/解码回退三处）。
    /// 编辑器面板内快捷键：按 `EditorHotkeyAction.rawValue` 存。
    var editorShortcuts: [String: CaptureShortcut] = [:]

    /// 倒计时截图秒数（3...10）。
    var countdownSeconds = 3

    var recordingFormat: CaptureRecordingFormat = .mp4
    var showRecordingHUD = true

    /// 默认 capture 快捷键（开箱即用，不与窗口切换 ⌘⇥/⌘⇧⇥、剪贴板 ⌘⇧V、
    /// 系统保留 ⌘⇧3/4/5 冲突）。
    static func defaultShortcut(for action: CaptureHotkeyAction) -> CaptureShortcut {
        let modifiers: CGEventFlags = [.maskCommand, .maskShift]
        let keyCode: CGKeyCode
        switch action {
        case .screenshot:          keyCode = 0x00   // A
        case .countdownScreenshot: keyCode = 0x02   // D
        case .recording:           keyCode = 0x0F   // R
        case .stopRecording:       keyCode = 0x05   // G
        case .colorPicker:         keyCode = 0x0E   // E
        case .pinClipboardImage:   keyCode = 0x23   // P
        case .mergeImages:          keyCode = 0x2E   // M
        case .presetArea:          keyCode = 0x03   // F
        }
        return CaptureShortcut(keyCode: keyCode, modifiers: modifiers)
    }

    /// 编辑器内操作默认快捷键：钉图 P / 保存 ⌘S / 复制 ↩（Enter）/ 取消 X，
    /// 以及标注工具与编辑操作（V R O L A D H M E T N / F / ⌘Z / Z / ⌘X / ⌘C /
    /// ⌘V / ⌘A / Delete / 方向键）。Enter 走 confirmFromKeyboard 分阶段逻辑
    /// （裁剪阶段=确认裁剪、编辑阶段=复制到剪贴板）；Esc 保持硬编码永远取消，
    /// 不进配置；Enter 确认裁剪同样硬编码。
    static func defaultEditorShortcut(for action: EditorHotkeyAction) -> CaptureShortcut {
        switch action {
        case .pin:    return CaptureShortcut(keyCode: 0x23, modifiers: [])              // P
        case .save:   return CaptureShortcut(keyCode: 0x01, modifiers: [.maskCommand])  // ⌘S
        case .copy:   return CaptureShortcut(keyCode: 0x24, modifiers: [])              // ↩
        case .cancel: return CaptureShortcut(keyCode: 0x07, modifiers: [])              // X
        case .select:    return CaptureShortcut(keyCode: 0x09, modifiers: [])           // V
        case .rectangle: return CaptureShortcut(keyCode: 0x0F, modifiers: [])           // R
        case .ellipse:   return CaptureShortcut(keyCode: 0x1F, modifiers: [])           // O
        case .line:      return CaptureShortcut(keyCode: 0x25, modifiers: [])           // L
        case .arrow:     return CaptureShortcut(keyCode: 0x00, modifiers: [])           // A
        case .pen:       return CaptureShortcut(keyCode: 0x02, modifiers: [])           // D
        case .marker:    return CaptureShortcut(keyCode: 0x04, modifiers: [])           // H
        case .mosaic:    return CaptureShortcut(keyCode: 0x2E, modifiers: [])           // M
        case .eraser:    return CaptureShortcut(keyCode: 0x0E, modifiers: [])           // E
        case .text:      return CaptureShortcut(keyCode: 0x11, modifiers: [])           // T
        case .numbered:  return CaptureShortcut(keyCode: 0x2D, modifiers: [])           // N
        case .fill:      return CaptureShortcut(keyCode: 0x03, modifiers: [])           // F
        case .undo:      return CaptureShortcut(keyCode: 0x06, modifiers: [.maskCommand])   // ⌘Z
        case .redo:      return CaptureShortcut(keyCode: 0x06, modifiers: [])               // Z
        case .cutAnnotation:        return CaptureShortcut(keyCode: 0x07, modifiers: [.maskCommand]) // ⌘X
        case .copyAnnotation:       return CaptureShortcut(keyCode: 0x08, modifiers: [.maskCommand]) // ⌘C
        case .pasteAnnotation:      return CaptureShortcut(keyCode: 0x09, modifiers: [.maskCommand]) // ⌘V
        case .selectAllAnnotations: return CaptureShortcut(keyCode: 0x00, modifiers: [.maskCommand]) // ⌘A
        case .deleteAnnotation:     return CaptureShortcut(keyCode: 0x33, modifiers: [])             // Delete(51)
        case .nudgeLeft:  return CaptureShortcut(keyCode: 0x7B, modifiers: [])  // ←
        case .nudgeRight: return CaptureShortcut(keyCode: 0x7C, modifiers: [])  // →
        case .nudgeDown:  return CaptureShortcut(keyCode: 0x7D, modifiers: [])  // ↓
        case .nudgeUp:    return CaptureShortcut(keyCode: 0x7E, modifiers: [])  // ↑
        }
    }

    // MARK: - Codable (backward compatibility)

    /// 自定义解码：旧版本持久化的 JSON 缺少新增字段（countdownScreenshotShortcut、
    /// countdownSeconds）时回退到默认值，避免整个设置解码失败导致用户配置丢失。
    /// 已持久化的快捷键（含用户清除后的未绑定值）保留，不强制回退默认。
    private enum CodingKeys: String, CodingKey {
        case screenshotEnabled, recordingEnabled
        case screenshotShortcut, countdownScreenshotShortcut, recordingShortcut
        case stopRecordingShortcut, colorPickerShortcut, pinClipboardImageShortcut
        case mergeImagesShortcut
        case presetAreaShortcut, presetAreaWidth, presetAreaHeight
        case editorShortcuts
        case countdownSeconds, recordingFormat, showRecordingHUD
    }

    /// 旧版持久化格式里的 4 个独立编辑器快捷键字段，仅用于解码迁移。
    /// 放在独立枚举里，主 CodingKeys 便与存储属性逐一对应，不影响 Encodable 合成。
    private enum LegacyEditorShortcutKeys: String, CodingKey {
        case editorPinShortcut, editorSaveShortcut, editorCopyShortcut, editorCancelShortcut
    }

    init(screenshotEnabled: Bool = true,
         recordingEnabled: Bool = true,
         screenshotShortcut: CaptureShortcut? = nil,
         countdownScreenshotShortcut: CaptureShortcut? = nil,
         recordingShortcut: CaptureShortcut? = nil,
         stopRecordingShortcut: CaptureShortcut? = nil,
         colorPickerShortcut: CaptureShortcut? = nil,
         pinClipboardImageShortcut: CaptureShortcut? = nil,
         mergeImagesShortcut: CaptureShortcut? = nil,
         presetAreaShortcut: CaptureShortcut? = nil,
         presetAreaWidth: Int = 400,
         presetAreaHeight: Int = 300,
         editorShortcuts: [String: CaptureShortcut] = [:],
         countdownSeconds: Int = 3,
         recordingFormat: CaptureRecordingFormat = .mp4,
         showRecordingHUD: Bool = true) {
        self.screenshotEnabled = screenshotEnabled
        self.recordingEnabled = recordingEnabled
        self.screenshotShortcut = screenshotShortcut ?? Self.defaultShortcut(for: .screenshot)
        self.countdownScreenshotShortcut = countdownScreenshotShortcut ?? Self.defaultShortcut(for: .countdownScreenshot)
        self.recordingShortcut = recordingShortcut ?? Self.defaultShortcut(for: .recording)
        self.stopRecordingShortcut = stopRecordingShortcut ?? Self.defaultShortcut(for: .stopRecording)
        self.colorPickerShortcut = colorPickerShortcut ?? Self.defaultShortcut(for: .colorPicker)
        self.pinClipboardImageShortcut = pinClipboardImageShortcut ?? Self.defaultShortcut(for: .pinClipboardImage)
        self.mergeImagesShortcut = mergeImagesShortcut ?? Self.defaultShortcut(for: .mergeImages)
        self.presetAreaShortcut = presetAreaShortcut ?? Self.defaultShortcut(for: .presetArea)
        self.presetAreaWidth = presetAreaWidth
        self.presetAreaHeight = presetAreaHeight
        self.editorShortcuts = editorShortcuts
        self.countdownSeconds = countdownSeconds
        self.recordingFormat = recordingFormat
        self.showRecordingHUD = showRecordingHUD
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        screenshotEnabled = try c.decodeIfPresent(Bool.self, forKey: .screenshotEnabled) ?? true
        recordingEnabled = try c.decodeIfPresent(Bool.self, forKey: .recordingEnabled) ?? true
        screenshotShortcut = Self.shortcut(from: c, key: .screenshotShortcut, fallback: .screenshot)
        countdownScreenshotShortcut = Self.shortcut(from: c, key: .countdownScreenshotShortcut, fallback: .countdownScreenshot)
        recordingShortcut = Self.shortcut(from: c, key: .recordingShortcut, fallback: .recording)
        stopRecordingShortcut = Self.shortcut(from: c, key: .stopRecordingShortcut, fallback: .stopRecording)
        colorPickerShortcut = Self.shortcut(from: c, key: .colorPickerShortcut, fallback: .colorPicker)
        pinClipboardImageShortcut = Self.shortcut(from: c, key: .pinClipboardImageShortcut, fallback: .pinClipboardImage)
        mergeImagesShortcut = Self.shortcut(from: c, key: .mergeImagesShortcut, fallback: .mergeImages)
        presetAreaShortcut = Self.shortcut(from: c, key: .presetAreaShortcut, fallback: .presetArea)
        presetAreaWidth = try c.decodeIfPresent(Int.self, forKey: .presetAreaWidth) ?? 400
        presetAreaHeight = try c.decodeIfPresent(Int.self, forKey: .presetAreaHeight) ?? 300
        var editor = (try? c.decodeIfPresent([String: CaptureShortcut].self, forKey: .editorShortcuts)) ?? [:]
        // 旧版持久化格式把 4 个编辑器快捷键存成独立字段，字典为空时迁移过来。
        if editor.isEmpty, let legacy = try? decoder.container(keyedBy: LegacyEditorShortcutKeys.self) {
            let legacyMap: [(LegacyEditorShortcutKeys, EditorHotkeyAction)] = [
                (.editorPinShortcut, .pin),
                (.editorSaveShortcut, .save),
                (.editorCopyShortcut, .copy),
                (.editorCancelShortcut, .cancel),
            ]
            for (key, action) in legacyMap {
                if let shortcut = try? legacy.decodeIfPresent(CaptureShortcut.self, forKey: key) {
                    editor[action.rawValue] = shortcut
                }
            }
        }
        editorShortcuts = editor
        countdownSeconds = try c.decodeIfPresent(Int.self, forKey: .countdownSeconds) ?? 3
        recordingFormat = try c.decodeIfPresent(CaptureRecordingFormat.self, forKey: .recordingFormat) ?? .mp4
        showRecordingHUD = try c.decodeIfPresent(Bool.self, forKey: .showRecordingHUD) ?? true
    }

    /// 字段缺失时使用默认值。已清除的绑定在重启后仍保留。
    private static func shortcut(
        from container: KeyedDecodingContainer<CodingKeys>,
        key: CodingKeys,
        fallback: CaptureHotkeyAction
    ) -> CaptureShortcut {
        guard let decoded = try? container.decodeIfPresent(CaptureShortcut.self, forKey: key) else {
            return defaultShortcut(for: fallback)
        }
        return decoded
    }

    var allShortcuts: [CaptureShortcut] {
        [
            screenshotShortcut,
            countdownScreenshotShortcut,
            recordingShortcut,
            stopRecordingShortcut,
            colorPickerShortcut,
            pinClipboardImageShortcut,
            mergeImagesShortcut,
            presetAreaShortcut
        ]
    }

    /// Returns the action whose shortcut matches, or nil.
    func action(for keyCode: CGKeyCode, modifiers: CGEventFlags) -> CaptureHotkeyAction? {
        for action in CaptureHotkeyAction.allCases {
            let shortcut = shortcut(for: action)
            guard !shortcut.isUnset else { continue }
            if shortcut.keyCode == keyCode && shortcut.modifiers == modifiers {
                return action
            }
        }
        return nil
    }

    func routableShortcut(for action: CaptureHotkeyAction,
                          screenRecordingAllowed: Bool,
                          recordingActive: Bool) -> CaptureShortcut? {
        guard !action.requiresScreenRecording || screenRecordingAllowed else { return nil }
        switch action {
        case .screenshot, .countdownScreenshot, .presetArea:
            guard screenshotEnabled else { return nil }
        case .recording:
            guard recordingEnabled, !recordingActive else { return nil }
        case .stopRecording:
            guard recordingActive else { return nil }
        case .colorPicker, .pinClipboardImage, .mergeImages:
            break
        }
        let combo = shortcut(for: action)
        return combo.isUnset ? nil : combo
    }

    func shortcut(for action: CaptureHotkeyAction) -> CaptureShortcut {
        switch action {
        case .screenshot: return screenshotShortcut
        case .countdownScreenshot: return countdownScreenshotShortcut
        case .recording: return recordingShortcut
        case .stopRecording: return stopRecordingShortcut
        case .colorPicker: return colorPickerShortcut
        case .pinClipboardImage: return pinClipboardImageShortcut
        case .mergeImages: return mergeImagesShortcut
        case .presetArea: return presetAreaShortcut
        }
    }

    mutating func setShortcut(_ shortcut: CaptureShortcut, for action: CaptureHotkeyAction) {
        switch action {
        case .screenshot: screenshotShortcut = shortcut
        case .countdownScreenshot: countdownScreenshotShortcut = shortcut
        case .recording: recordingShortcut = shortcut
        case .stopRecording: stopRecordingShortcut = shortcut
        case .colorPicker: colorPickerShortcut = shortcut
        case .pinClipboardImage: pinClipboardImageShortcut = shortcut
        case .mergeImages: mergeImagesShortcut = shortcut
        case .presetArea: presetAreaShortcut = shortcut
        }
    }

    // MARK: - 编辑器内操作快捷键（仅编辑器窗口内生效）

    func shortcut(for action: EditorHotkeyAction) -> CaptureShortcut {
        editorShortcuts[action.rawValue] ?? Self.defaultEditorShortcut(for: action)
    }

    mutating func setShortcut(_ shortcut: CaptureShortcut, for action: EditorHotkeyAction) {
        editorShortcuts[action.rawValue] = shortcut
    }

    /// 编辑器按键事件 → 动作：按配置逐一比对，返回第一个命中的动作。
    func editorAction(for event: NSEvent) -> EditorHotkeyAction? {
        EditorHotkeyAction.allCases.first { shortcut(for: $0).matches(event) }
    }
}

enum CaptureHotkeyAction: String, CaseIterable, Identifiable {
    case screenshot
    case countdownScreenshot
    case recording
    case stopRecording
    case colorPicker
    case pinClipboardImage
    case mergeImages
    case presetArea

    var id: String { rawValue }

    /// 该动作是否需要屏幕录制权限，用于「功能触发时按需请求」（方案 D1）。
    /// `.colorPicker` 走系统自带的 `NSColorSampler`，`.pinClipboardImage`
    /// 钉的是已在剪贴板里的图，`.mergeImages` 只合并已有文件 —— 三者都不
    /// 经过本进程的屏幕采集，因此不需要该权限。
    var requiresScreenRecording: Bool {
        switch self {
        case .screenshot, .countdownScreenshot, .recording, .presetArea:
            return true
        case .stopRecording, .colorPicker, .pinClipboardImage, .mergeImages:
            return false
        }
    }

    var displayName: String {
        switch self {
        case .screenshot: return "截图"
        case .countdownScreenshot: return "倒计时截图"
        case .recording: return "开始录屏"
        case .stopRecording: return "停止录屏"
        case .colorPicker: return "取色器"
        case .pinClipboardImage: return "钉住剪贴板图片"
        case .mergeImages: return "图片合并"
        case .presetArea: return "预设区域截图"
        }
    }
}

/// 编辑器快捷键分组：设置页按「面板操作 / 标注工具 / 编辑操作」三组呈现。
enum EditorShortcutGroup: String, CaseIterable, Identifiable {
    case panel    // 面板操作
    case tools    // 标注工具
    case editing  // 编辑操作

    var id: String { rawValue }

    var title: String {
        switch self {
        case .panel:   return "面板操作"
        case .tools:   return "标注工具"
        case .editing: return "编辑操作"
        }
    }
}

/// 编辑器面板内操作快捷键（钉图/保存/复制/取消、标注工具、编辑操作）。
/// 仅在截图编辑面板打开时生效，不进全局 CGEventTap 路由
/// （`CaptureHotkeyAction` 才走全局匹配——无修饰的 P/X/Enter 若进全局路由
/// 会拦截系统打字）。设置页可查看、可修改（KeyRecorderView）、
/// 可清除。
enum EditorHotkeyAction: String, CaseIterable, Identifiable {
    // 面板操作
    case pin      // 钉在屏幕
    case save     // 保存到文件
    case copy     // 复制到剪贴板
    case cancel   // 取消
    // 标注工具
    case select     // 选择/移动
    case rectangle  // 矩形
    case ellipse    // 椭圆
    case line       // 直线
    case arrow      // 箭头
    case pen        // 画笔
    case marker     // 高亮
    case mosaic     // 马赛克
    case eraser     // 橡皮
    case text       // 文字
    case numbered   // 序号
    case fill       // 填充开关
    // 编辑操作
    case undo                  // 撤销
    case redo                  // 重做
    case cutAnnotation         // 剪切标注
    case copyAnnotation        // 复制标注
    case pasteAnnotation       // 粘贴标注
    case selectAllAnnotations  // 全选标注
    case deleteAnnotation      // 删除标注
    case nudgeLeft             // 左移
    case nudgeRight            // 右移
    case nudgeDown             // 下移
    case nudgeUp               // 上移

    var id: String { rawValue }

    var group: EditorShortcutGroup {
        switch self {
        case .pin, .save, .copy, .cancel:
            return .panel
        case .select, .rectangle, .ellipse, .line, .arrow, .pen, .marker,
             .mosaic, .eraser, .text, .numbered, .fill:
            return .tools
        case .undo, .redo, .cutAnnotation, .copyAnnotation, .pasteAnnotation,
             .selectAllAnnotations, .deleteAnnotation,
             .nudgeLeft, .nudgeRight, .nudgeDown, .nudgeUp:
            return .editing
        }
    }

    var displayName: String {
        switch self {
        case .pin:    return "钉在屏幕"
        case .save:   return "保存到文件"
        case .copy:   return "复制到剪贴板"
        case .cancel: return "取消"
        case .select:    return "选择/移动"
        case .rectangle: return "矩形"
        case .ellipse:   return "椭圆"
        case .line:      return "直线"
        case .arrow:     return "箭头"
        case .pen:       return "画笔"
        case .marker:    return "高亮"
        case .mosaic:    return "马赛克"
        case .eraser:    return "橡皮"
        case .text:      return "文字"
        case .numbered:  return "序号"
        case .fill:      return "填充开关"
        case .undo:                 return "撤销"
        case .redo:                 return "重做"
        case .cutAnnotation:        return "剪切标注"
        case .copyAnnotation:       return "复制标注"
        case .pasteAnnotation:      return "粘贴标注"
        case .selectAllAnnotations: return "全选标注"
        case .deleteAnnotation:     return "删除标注"
        case .nudgeLeft:  return "左移标注"
        case .nudgeRight: return "右移标注"
        case .nudgeDown:  return "下移标注"
        case .nudgeUp:    return "上移标注"
        }
    }
}
