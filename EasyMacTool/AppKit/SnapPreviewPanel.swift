import AppKit

/// 拖拽吸附的目标区域预览浮层。
///
/// 铺满目标屏幕、点击穿透、非焦点窗口（避免拖动过程中抢走焦点）。
/// 复用 `OverlayPanel` 的 borderless / nonactivatingPanel / 跨 Space 配置，
/// 仅调整层级与鼠标行为。
final class SnapPreviewPanel: OverlayPanel {
    override init() {
        super.init()
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        // 高于普通窗口、低于屏幕保护程序层级：不与截图遮罩/录屏 HUD 抢占。
        level = NSWindow.Level(NSWindow.Level.screenSaver.rawValue - 1)
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
