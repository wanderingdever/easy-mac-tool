import CoreGraphics
import Foundation

/// 拖动窗口到屏幕边缘时的吸附分区解析。
///
/// 移植 Loop `WindowDirection.getSnapDirection` / `processEdgeSnap` / `processTopSnap`
/// （`WindowDirection+Snapping.swift`）。
///
/// 坐标约定：`mouseLocation` 与 `screenFrame` 均按本软件惯例传入（NSScreen
/// 左下原点、y 向上）。内部先转换到 Loop 的**翻转局部坐标**（`y' = 0` 位于
/// 屏幕顶边、向下递增），再套用 Loop 的阈值公式——这样可直接复用其既有比例，
/// 避免 y 向上坐标系带来的上下方向镜像错误。
nonisolated enum WindowSnapZoneResolver {
    /// 触发吸附的屏幕边缘带宽（pt）。
    static let defaultSnapThreshold: CGFloat = 8

    /// 解析当前光标位应当吸附到的动作；`nil` 表示不吸附。
    /// - Parameters:
    ///   - mouseLocation: 鼠标位置（NSScreen 坐标，y 向上）。
    ///   - currentAction: 本次拖拽已解析出的动作（用于保持 edgeHalf 稳定）。
    ///   - screenFrame: 光标所在屏幕的完整 frame（NSScreen 坐标）。
    ///   - menuBarHeight: 该屏菜单栏高度，用于加大顶边忽略带。
    ///   - snapThreshold: 边缘带宽。
    static func resolve(mouseLocation: CGPoint,
                        currentAction: WindowLayoutAction?,
                        screenFrame: CGRect,
                        menuBarHeight: CGFloat,
                        snapThreshold: CGFloat = defaultSnapThreshold) -> WindowLayoutAction? {
        guard screenFrame.width > 0, screenFrame.height > 0 else { return nil }

        // 翻转到「屏幕顶边为 0、向下递增」的局部坐标。
        let flippedMouse = CGPoint(x: mouseLocation.x,
                                   y: screenFrame.maxY - mouseLocation.y)
        let flippedScreen = CGRect(x: screenFrame.minX, y: 0,
                                   width: screenFrame.width, height: screenFrame.height)

        // 三分只在长轴启用；接近正方（3:4 ~ 4:3）时两轴都启用。
        let aspectRatio = screenFrame.width / screenFrame.height
        let isNearSquare = aspectRatio >= 3.0 / 4.0 && aspectRatio <= 4.0 / 3.0
        let verticalSimple = !isNearSquare && screenFrame.width > screenFrame.height
        let horizontalSimple = !isNearSquare && screenFrame.height > screenFrame.width

        // 忽略带：四边各留 inset，顶边额外加大以避开菜单栏。
        let inset = snapThreshold
        let topInset = max(menuBarHeight / 2, inset)
        var ignoredFrame = flippedScreen
        ignoredFrame.origin.x += inset
        ignoredFrame.size.width -= inset * 2
        ignoredFrame.origin.y += topInset
        ignoredFrame.size.height -= inset + topInset

        if flippedMouse.x < ignoredFrame.minX {
            return edgeSnap(mouse: flippedMouse.y,
                            axisMax: flippedScreen.maxY,
                            axisLength: flippedScreen.height,
                            currentAction: currentAction,
                            zones: .left,
                            simpleMode: verticalSimple)
        }
        if flippedMouse.x > ignoredFrame.maxX {
            return edgeSnap(mouse: flippedMouse.y,
                            axisMax: flippedScreen.maxY,
                            axisLength: flippedScreen.height,
                            currentAction: currentAction,
                            zones: .right,
                            simpleMode: verticalSimple)
        }
        if flippedMouse.y < ignoredFrame.minY {
            return topSnap(flippedMouse, flippedScreen)
        }
        if flippedMouse.y > ignoredFrame.maxY {
            return edgeSnap(mouse: flippedMouse.x,
                            axisMax: flippedScreen.maxX,
                            axisLength: flippedScreen.width,
                            currentAction: currentAction,
                            zones: .bottom,
                            simpleMode: horizontalSimple)
        }
        return nil
    }

    // MARK: - Zone tables

    private struct EdgeZones {
        let nearCorner: WindowLayoutAction
        let half: WindowLayoutAction
        let third: WindowLayoutAction
        let edgeHalf: WindowLayoutAction
        let centerThird: WindowLayoutAction
        let farThird: WindowLayoutAction
        let farHalf: WindowLayoutAction
        let farCorner: WindowLayoutAction

        static let left = EdgeZones(
            nearCorner: .topLeft, half: .topHalf, third: .topThird,
            edgeHalf: .leftHalf, centerThird: .verticalCenterThird,
            farThird: .bottomThird, farHalf: .bottomHalf, farCorner: .bottomLeft)

        static let right = EdgeZones(
            nearCorner: .topRight, half: .topHalf, third: .topThird,
            edgeHalf: .rightHalf, centerThird: .verticalCenterThird,
            farThird: .bottomThird, farHalf: .bottomHalf, farCorner: .bottomRight)

        static let bottom = EdgeZones(
            nearCorner: .bottomLeft, half: .leftHalf, third: .leftThird,
            edgeHalf: .bottomHalf, centerThird: .horizontalCenterThird,
            farThird: .rightThird, farHalf: .rightHalf, farCorner: .bottomRight)
    }

    /// 沿边缘的分区判定（翻转局部坐标；`axisMax` 为该轴的最大端）。
    private static func edgeSnap(mouse: CGFloat,
                                 axisMax: CGFloat,
                                 axisLength: CGFloat,
                                 currentAction: WindowLayoutAction?,
                                 zones: EdgeZones,
                                 simpleMode: Bool) -> WindowLayoutAction {
        // ~0%-1%：近端角
        if mouse < axisMax - axisLength * 94.0 / 95.0 { return zones.nearCorner }
        // ~99%-100%：远端角
        if mouse > axisMax - axisLength * 1.0 / 95.0 { return zones.farCorner }
        // 短轴：只保留角与边缘半屏
        if simpleMode { return zones.edgeHalf }
        // ~1%-6.3%：半屏
        if mouse < axisMax - axisLength * 89.0 / 95.0 { return zones.half }
        // ~6.3%-33%：三分
        if mouse < axisMax - axisLength * 2.0 / 3.0 { return zones.third }
        // ~93.7%-99%：半屏
        if mouse > axisMax - axisLength * 6.0 / 95.0 { return zones.farHalf }
        // ~67%-93.7%：三分
        if mouse > axisMax - axisLength * 1.0 / 3.0 { return zones.farThird }

        // 中心区（简化：不做 2/3 递进循环）：
        // - 已选中本边缘的半屏 → 保持稳定；
        // - 已选中本边缘的中心三分条 → 保持；
        // - 来自本边缘的角或外区（上/下半屏、三分）→ 中心三分条；
        // - 其余（未选中，或来自别的边缘）→ 本边缘的半屏。
        if currentAction == zones.edgeHalf { return zones.edgeHalf }
        if currentAction == zones.centerThird { return zones.centerThird }
        if let currentAction {
            let outerZones: Set<WindowLayoutAction> = [
                zones.nearCorner, zones.farCorner,
                zones.half, zones.farHalf,
                zones.third, zones.farThird
            ]
            if outerZones.contains(currentAction) { return zones.centerThird }
        }
        return zones.edgeHalf
    }

    /// 顶边：左右各 20% → 上半屏，中间 60% → 最大化（Loop 为 `.maximize`，
    /// 本软件对应填满可用区的 `.fullScreen`）；极窄的两端为角。
    private static func topSnap(_ mouse: CGPoint, _ screen: CGRect) -> WindowLayoutAction {
        let maxX = screen.maxX
        let width = screen.width
        if mouse.x < maxX - width * 94.0 / 95.0 { return .topLeft }
        if mouse.x < maxX - width * 4.0 / 5.0 { return .topHalf }
        if mouse.x > maxX - width * 1.0 / 95.0 { return .topRight }
        if mouse.x > maxX - width * 1.0 / 5.0 { return .topHalf }
        return .fullScreen
    }
}
