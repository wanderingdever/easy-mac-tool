import CoreGraphics
import Foundation

/// 窗口布局几何计算的纯函数集合。
///
/// 全部 `nonisolated` 且无副作用，便于在后台线程与单元测试中直接调用。
/// 坐标系约定：与 `NSScreen.visibleFrame` 一致——**原点在左下、y 轴向上**，
/// 因此「top（上边）」对应 `maxY`、「bottom（下边）」对应 `minY`。
nonisolated enum WindowLayoutGeometry {
    /// 目标框贴合可用区边界的边集合（用于处理最小尺寸 / 固定宽高比窗口）。
    struct EdgeSet: OptionSet, Sendable {
        let rawValue: Int

        static let leading = EdgeSet(rawValue: 1 << 0)
        static let trailing = EdgeSet(rawValue: 1 << 1)
        /// 坐标系 y 向上，top 对应 `maxY`。
        static let top = EdgeSet(rawValue: 1 << 2)
        /// 坐标系 y 向上，bottom 对应 `minY`。
        static let bottom = EdgeSet(rawValue: 1 << 3)

        static let all: EdgeSet = [.leading, .trailing, .top, .bottom]
    }

    /// 用「可用区边界 + 比例矩形」组合出目标 frame。
    /// 对应 Loop `WindowFrameResolver.applyFrameMultiplyValues`。
    /// - Parameters:
    ///   - bounds: 可用区（`visibleFrame`）。
    ///   - multiply: 比例矩形，四个分量均在 [0,1]。
    static func frame(in bounds: CGRect, multiply m: CGRect) -> CGRect {
        CGRect(
            x: bounds.minX + bounds.width * m.minX,
            y: bounds.minY + bounds.height * m.minY,
            width: bounds.width * m.width,
            height: bounds.height * m.height
        )
    }

    /// `frame` 中与 `bounds` 对应边界贴合（默认容差 1pt）的边。
    static func edgesTouching(_ frame: CGRect, in bounds: CGRect,
                              tolerance: CGFloat = 1) -> EdgeSet {
        var edges: EdgeSet = []
        if abs(frame.minX - bounds.minX) <= tolerance { edges.insert(.leading) }
        if abs(frame.maxX - bounds.maxX) <= tolerance { edges.insert(.trailing) }
        if abs(frame.maxY - bounds.maxY) <= tolerance { edges.insert(.top) }
        if abs(frame.minY - bounds.minY) <= tolerance { edges.insert(.bottom) }
        return edges
    }

    /// 实际尺寸与请求尺寸不一致（窗口受最小尺寸或固定宽高比约束）时，
    /// 保持「贴合边」的视觉锚点，仅重新定位。
    /// 对应 Loop `WindowEngine.anchoredFrame`。
    static func anchoredFrame(for actualSize: CGSize,
                              within requested: CGRect,
                              targetEdges: EdgeSet,
                              bounds: CGRect) -> CGRect {
        var frame = CGRect(origin: requested.origin, size: actualSize)

        if targetEdges.contains(.leading), targetEdges.contains(.trailing) {
            frame.origin.x = requested.midX - actualSize.width / 2
        } else if targetEdges.contains(.leading) {
            frame.origin.x = requested.minX
        } else if targetEdges.contains(.trailing) {
            frame.origin.x = requested.maxX - actualSize.width
        } else {
            frame.origin.x = requested.midX - actualSize.width / 2
        }

        if targetEdges.contains(.top), targetEdges.contains(.bottom) {
            frame.origin.y = requested.midY - actualSize.height / 2
        } else if targetEdges.contains(.top) {
            // y 向上：保持上边贴合 = 保持 maxY 对齐。
            frame.origin.y = requested.maxY - actualSize.height
        } else if targetEdges.contains(.bottom) {
            frame.origin.y = requested.minY
        } else {
            frame.origin.y = requested.midY - actualSize.height / 2
        }

        return pushedInside(frame, bounds: bounds)
    }

    /// 把给定尺寸居中到可用区（用于不可调整尺寸的窗口）。
    static func centered(size: CGSize, in bounds: CGRect) -> CGRect {
        CGRect(
            x: bounds.midX - size.width / 2,
            y: bounds.midY - size.height / 2,
            width: size.width,
            height: size.height
        )
    }

    /// 把 frame 推回 bounds 内部（超出则贴边，不缩放）。
    static func pushedInside(_ frame: CGRect, bounds: CGRect) -> CGRect {
        var result = frame
        if result.width > bounds.width {
            result.origin.x = bounds.minX
            result.size.width = bounds.width
        }
        if result.height > bounds.height {
            result.origin.y = bounds.minY
            result.size.height = bounds.height
        }
        if result.maxX > bounds.maxX { result.origin.x = bounds.maxX - result.width }
        if result.minX < bounds.minX { result.origin.x = bounds.minX }
        if result.maxY > bounds.maxY { result.origin.y = bounds.maxY - result.height }
        if result.minY < bounds.minY { result.origin.y = bounds.minY }
        return result
    }
}
