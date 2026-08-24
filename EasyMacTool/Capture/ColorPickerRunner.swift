import AppKit

final class ColorPickerRunner {
    static let shared = ColorPickerRunner()

    private var activeColorSampler: NSColorSampler?
    /// P2: cancel() 主动结束时待触发的完成回调。原实现只注入 ESC 期望
    /// 系统取色 UI 自行结束——ESC 被其他事件监听消费或注入失败时
    /// onFinished 永不回调，调用方状态永久悬挂。
    private var pendingFinishOnCancel: (() -> Void)?

    var isActive: Bool { activeColorSampler != nil }

    private init() {}

    func cancel() {
        guard activeColorSampler != nil else { return }
        activeColorSampler = nil
        let finish = pendingFinishOnCancel
        pendingFinishOnCancel = nil
        Self.postEscapeKeyEvent()
        finish?()
    }

    @discardableResult
    func run(
        on screen: NSScreen? = nil,
        onPicked: ((NSColor, String) -> Void)? = nil,
        onFinished: (() -> Void)? = nil
    ) -> Bool {
        guard activeColorSampler == nil else { return false }

        let sampler = NSColorSampler()
        activeColorSampler = sampler
        pendingFinishOnCancel = onFinished
        sampler.show { [weak self, weak sampler] picked in
            guard let self, self.activeColorSampler === sampler else { return }
            self.activeColorSampler = nil
            self.pendingFinishOnCancel = nil
            guard let picked else {
                onFinished?()
                return
            }

            let result = Self.pickResult(from: picked)
            ClipboardManager.copyColorToClipboard(hex: result.hex)

            // P1-27: HistoryManager 是空壳 stub（addColor 为 no-op）。
            // 上次取色记忆与历史缓存开关解耦，无条件记住。
            Defaults.lastPickedColorHex = result.hex

            onPicked?(result.color, result.hex)
            ToastWindow.show(message: L10n.colorCopied(result.hex), on: screen ?? Self.currentScreen())
            onFinished?()
        }
        return true
    }

    nonisolated private static func pickResult(from color: NSColor) -> (color: NSColor, hex: String) {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        let r = Int(round(max(0, min(1, rgb.redComponent)) * 255))
        let g = Int(round(max(0, min(1, rgb.greenComponent)) * 255))
        let b = Int(round(max(0, min(1, rgb.blueComponent)) * 255))
        let swatchColor = NSColor(
            srgbRed: CGFloat(r) / 255.0,
            green: CGFloat(g) / 255.0,
            blue: CGFloat(b) / 255.0,
            alpha: 1.0
        )
        return (swatchColor, String(format: "#%02X%02X%02X", r, g, b))
    }

    nonisolated private static func currentScreen() -> NSScreen? {
        let point = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main
    }

    private static func postEscapeKeyEvent() {
        let source = CGEventSource(stateID: .hidSystemState)
        let escapeKeyCode = CGKeyCode(53)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: escapeKeyCode, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: escapeKeyCode, keyDown: false)
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }
}
