import CoreGraphics
import Foundation

/// CGWindowList 中的一条在屏窗口记录。顺序即 `CGWindowListCopyWindowInfo`
/// 返回顺序（前 → 后）。
nonisolated struct OnScreenWindowRef: Equatable {
    let pid: pid_t
    let layer: Int
    let alpha: Double
    /// Quartz 全局坐标（主屏左上为原点、y 向下）。
    let bounds: CGRect
}

/// Minimal, pure ordering key for the switcher's MRU sort. Kept independent of
/// AppKit so the ordering rule can be unit-tested without a live window set.
nonisolated struct WindowSortKey: Equatable {
    let id: CGWindowID
    let pid: pid_t
    let isOffScreen: Bool
    let windowRank: Int
    let appRank: Int
    let title: String
    let appName: String
    /// 该窗口被 `SwitcherShowHow.atEnd` 降级（排到末尾）。
    var isDemoted: Bool = false
    /// 窗口所在 Space 的显示序号（1 起）。`nil` = 不可知，归入末尾组。
    var spaceNumber: Int? = nil
}

nonisolated enum WindowOrderResolver {
    /// Returns source indices in display order.
    ///
    /// 通用前置（`recentlyFocused` / `recentlyCreated` / `space`）：
    /// **非 demoted → demoted → 离屏最后**，其后各自比较。
    /// `alphabetical` 逐字保留改动前的行为（回归护栏）；因此 `.atEnd`
    /// 的降级在字母序下不生效（字母序本身已是确定性顺序）。
    static func sortedIndices(
        _ keys: [WindowSortKey],
        order: SwitcherWindowOrder = .recentlyFocused
    ) -> [Int] {
        switch order {
        case .alphabetical:
            return keys.indices.sorted { lhs, rhs in
                let a = keys[lhs]
                let b = keys[rhs]
                if a.appName != b.appName { return a.appName < b.appName }
                if a.title != b.title { return a.title < b.title }
                return a.id < b.id
            }

        case .recentlyCreated:
            // CGWindowID 由 WindowServer 单调递增分配 ⇒ 升序 ≈ 创建顺序
            //（近似实现，见方案 D3）。
            return keys.indices.sorted { lhs, rhs in
                if let d = demotionLess(keys[lhs], keys[rhs]) { return d }
                return keys[lhs].id < keys[rhs].id
            }

        case .space:
            // 先按 Space 序号分组（不可知者归入末尾组），组内保持 MRU（方案 D4）。
            return keys.indices.sorted { lhs, rhs in
                let a = keys[lhs]
                let b = keys[rhs]
                if let d = demotionLess(a, b) { return d }
                if a.spaceNumber != b.spaceNumber {
                    guard let x = a.spaceNumber else { return false }
                    guard let y = b.spaceNumber else { return true }
                    return x < y
                }
                return mruLess(a, b)
            }

        case .recentlyFocused:
            return keys.indices.sorted { lhs, rhs in
                if let d = demotionLess(keys[lhs], keys[rhs]) { return d }
                return mruLess(keys[lhs], keys[rhs])
            }
        }
    }

    /// 通用前置比较：非 demoted 在前 → 离屏最后。返回 `nil` 表示两者同级。
    private static func demotionLess(_ a: WindowSortKey, _ b: WindowSortKey) -> Bool? {
        if a.isDemoted != b.isDemoted { return !a.isDemoted }
        if a.isOffScreen != b.isOffScreen { return !a.isOffScreen }
        return nil
    }

    /// 窗口级 MRU，窗口无历史时退回 app 级 MRU（改动前的比较规则，逐字保留）。
    private static func mruLess(_ a: WindowSortKey, _ b: WindowSortKey) -> Bool {
        if a.windowRank != b.windowRank {
            if a.windowRank == Int.max { return false }
            if b.windowRank == Int.max { return true }
            return a.windowRank < b.windowRank
        }
        if a.windowRank != Int.max {
            return a.id < b.id
        }
        if a.appRank != b.appRank {
            return a.appRank < b.appRank
        }
        return a.id < b.id
    }

    /// 光标点处的**普通窗口**（layer == 0、alpha > 0、bounds 包含该点）所属 pid。
    /// 对齐 AltTab `WindowFilterResolver.pidUnderCursor`：菜单栏 / Dock / 悬浮层
    /// 都排在 layer 0 之上，且完全透明的窗口不占位。
    /// - Parameter point: Quartz 坐标（主屏左上为原点、y 向下）。
    static func pidUnderCursor(_ point: CGPoint,
                               frontToBack: [OnScreenWindowRef]) -> pid_t? {
        frontToBack.first {
            $0.layer == 0 && $0.alpha > 0 && $0.bounds.contains(point)
        }?.pid
    }
}
