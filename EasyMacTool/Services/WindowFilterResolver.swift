import Foundation

/// Pure window-visibility policy. UI and enumeration code call this instead of
/// embedding filter branches, so the behavior stays testable.
nonisolated struct WindowFilterInput: Equatable {
    let isVisible: Bool
    let isMinimized: Bool
    let isHidden: Bool
    /// 窗口是否位于当前可见 Space。
    /// `nil` = **空间未知**（既无 SkyLight Space 记录、也不在 CGWindowList 在屏集合）
    /// → 不参与空间过滤，避免 SkyLight 失效时把整个列表清空（见方案 D5）。
    let isCurrentSpace: Bool?
    /// 窗口是否为全屏（frame 与某块屏幕一致）。默认 false。
    var isFullscreen: Bool = false
}

/// 过滤结论：显示 / 隐藏 / 显示但排到末尾。
nonisolated enum WindowFilterDecision: Equatable {
    case show
    case hide
    /// 保留在列表中但排到末尾（`SwitcherShowHow.atEnd`）。
    case showAtEnd
}

nonisolated enum WindowFilterResolver {
    /// 三态呈现方式 + 空间范围 + 全屏的纯函数判定。
    ///
    /// 判定顺序与改动前的 `shouldShow` 保持一致：最小化 → 隐藏 → 可见性 →
    /// 空间 → 全屏。因此旧配置（Bool → `.show`/`.hide`、`currentSpaceOnly` →
    /// `.visible`/`.all`）的结论逐项不变。
    static func decide(
        _ input: WindowFilterInput,
        minimizedWindows: SwitcherShowHow,
        hiddenWindows: SwitcherShowHow,
        fullscreenWindows: SwitcherShowHow = .show,
        spacesToShow: SwitcherSpacesToShow = .all
    ) -> WindowFilterDecision {
        if input.isMinimized { return decision(for: minimizedWindows) }
        if input.isHidden { return decision(for: hiddenWindows) }
        guard input.isVisible else { return .hide }

        if spacesToShow != .all, let isCurrentSpace = input.isCurrentSpace {
            switch spacesToShow {
            case .visible: if !isCurrentSpace { return .hide }
            case .nonVisible: if isCurrentSpace { return .hide }
            case .all: break
            }
        }

        if input.isFullscreen { return decision(for: fullscreenWindows) }
        return .show
    }

    private static func decision(for how: SwitcherShowHow) -> WindowFilterDecision {
        switch how {
        case .show: return .show
        case .hide: return .hide
        case .atEnd: return .showAtEnd
        }
    }
}
