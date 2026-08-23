import CoreGraphics
import Foundation

/// A global shortcut used by the capture module. Kept deliberately smaller
/// than `ShortcutConfig`; capture shortcuts only need a key combo.
struct CaptureShortcut: Codable, Equatable {
    var keyCode: CGKeyCode
    var modifiersRaw: UInt64

    init(keyCode: CGKeyCode = 0, modifiers: CGEventFlags = []) {
        self.keyCode = keyCode
        self.modifiersRaw = modifiers.rawValue
    }

    var modifiers: CGEventFlags {
        get { CGEventFlags(rawValue: modifiersRaw) }
        set { modifiersRaw = newValue.rawValue }
    }

    var isUnset: Bool { keyCode == 0 }

    var displayString: String {
        KeyComboFormatter.format(keyCode: keyCode, modifiers: modifiers)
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
    var longScreenshotShortcut = CaptureSettings.defaultShortcut(for: .longScreenshot)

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
        case .mergeImages:         keyCode = 0x2E   // M
        case .longScreenshot:      keyCode = 0x25   // L
        }
        return CaptureShortcut(keyCode: keyCode, modifiers: modifiers)
    }

    // MARK: - Codable (backward compatibility)

    /// 自定义解码：旧版本持久化的 JSON 缺少新增字段（countdownScreenshotShortcut、
    /// countdownSeconds）时回退到默认值，避免整个设置解码失败导致用户配置丢失。
    /// 已持久化的快捷键（含用户清除后的未设置 keyCode 0）原样保留，不强制回退默认。
    private enum CodingKeys: String, CodingKey {
        case screenshotEnabled, recordingEnabled
        case screenshotShortcut, countdownScreenshotShortcut, recordingShortcut
        case stopRecordingShortcut, colorPickerShortcut, pinClipboardImageShortcut
        case mergeImagesShortcut, longScreenshotShortcut
        case countdownSeconds, recordingFormat, showRecordingHUD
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
         longScreenshotShortcut: CaptureShortcut? = nil,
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
        self.longScreenshotShortcut = longScreenshotShortcut ?? Self.defaultShortcut(for: .longScreenshot)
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
        longScreenshotShortcut = Self.shortcut(from: c, key: .longScreenshotShortcut, fallback: .longScreenshot)
        countdownSeconds = try c.decodeIfPresent(Int.self, forKey: .countdownSeconds) ?? 3
        recordingFormat = try c.decodeIfPresent(CaptureRecordingFormat.self, forKey: .recordingFormat) ?? .mp4
        showRecordingHUD = try c.decodeIfPresent(Bool.self, forKey: .showRecordingHUD) ?? true
    }

    /// 解码快捷键：字段缺失时回退到默认值；已持久化的值（含未设置 keyCode 0）
    /// 原样保留，保证用户清除快捷键后重启不丢失。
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
            longScreenshotShortcut
        ]
    }

    /// Returns the action whose shortcut matches, or nil.
    func action(for keyCode: CGKeyCode, modifiers: CGEventFlags) -> CaptureHotkeyAction? {
        for action in CaptureHotkeyAction.allCases {
            let shortcut = shortcut(for: action)
            // 未设置的快捷键（keyCode 0）不参与匹配，避免与普通按键（如 A 键）冲突。
            guard !shortcut.isUnset else { continue }
            if shortcut.keyCode == keyCode && shortcut.modifiers == modifiers {
                return action
            }
        }
        return nil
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
        case .longScreenshot: return longScreenshotShortcut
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
        case .longScreenshot: longScreenshotShortcut = shortcut
        }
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
    case longScreenshot

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .screenshot: return "截图"
        case .countdownScreenshot: return "倒计时截图"
        case .recording: return "开始录屏"
        case .stopRecording: return "停止录屏"
        case .colorPicker: return "取色器"
        case .pinClipboardImage: return "钉住剪贴板图片"
        case .mergeImages: return "图片合并"
        case .longScreenshot: return "长截图"
        }
    }
}
