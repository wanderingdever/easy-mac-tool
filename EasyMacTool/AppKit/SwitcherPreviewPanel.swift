import AppKit

/// 大预览容器面板：仅承载图片，不接收任何鼠标事件（`ignoresMouseEvents`），
/// 避免吞掉切换器附近的点击。继承 `OverlayPanel` 以复用浮动层级、
/// 跨 Space、非激活面板等配置。
final class SwitcherPreviewPanel: OverlayPanel {
    /// 大预览不需要成为 key window，避免抢走切换器面板的键盘焦点。
    override var canBecomeKey: Bool { false }
}
