import CoreGraphics
import Foundation

/// A window layout action the user can apply to the frontmost window.
///
/// 比例类动作统一由 `multiplyValues` 描述（对 `visibleFrame` 的比例矩形），
/// 布局计算改为数据驱动（见 `WindowLayoutManager.targetFrame`）。
/// `center` / `undo` / `initialFrame` 需要窗口当前尺寸或历史记录，`multiplyValues`
/// 返回 `nil`，由 Manager 单独处理。
nonisolated enum WindowLayoutAction: String, Codable, CaseIterable, Identifiable {
    // MARK: 半屏
    case leftHalf
    case rightHalf
    case topHalf
    case bottomHalf
    /// 水平中间半屏（左右各留 1/4）。
    case horizontalCenterHalf
    /// 垂直中间半屏（上下各留 1/4）。
    case verticalCenterHalf

    // MARK: 四角
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight

    // MARK: 三分（水平）
    case leftThird
    case leftTwoThirds
    case horizontalCenterThird
    case rightTwoThirds
    case rightThird

    // MARK: 三分（垂直）
    case topThird
    case topTwoThirds
    case verticalCenterThird
    case bottomTwoThirds
    case bottomThird

    // MARK: 四分
    case firstFourth
    case secondFourth
    case thirdFourth
    case fourthFourth
    case leftThreeFourths
    case rightThreeFourths

    // MARK: 其他
    case fullScreen
    case almostMaximize
    /// 保持当前窗口尺寸居中。
    case center
    /// 撤销上一步布局，回到上一个动作。
    case undo
    /// 恢复到该窗口首次被排布前的原始尺寸与位置。
    case initialFrame

    var id: String { rawValue }

    /// 动作分组（设置页分节展示用）。
    enum Category: String, CaseIterable, Identifiable {
        case halves, thirds, fourths, general

        var id: String { rawValue }

        var title: String {
            switch self {
            case .halves: return "半屏"
            case .thirds: return "三分屏"
            case .fourths: return "四分屏与四角"
            case .general: return "通用"
            }
        }
    }

    var category: Category {
        switch self {
        case .leftHalf, .rightHalf, .topHalf, .bottomHalf,
             .horizontalCenterHalf, .verticalCenterHalf:
            return .halves
        case .leftThird, .leftTwoThirds, .horizontalCenterThird, .rightTwoThirds, .rightThird,
             .topThird, .topTwoThirds, .verticalCenterThird, .bottomTwoThirds, .bottomThird:
            return .thirds
        case .topLeft, .topRight, .bottomLeft, .bottomRight,
             .firstFourth, .secondFourth, .thirdFourth, .fourthFourth,
             .leftThreeFourths, .rightThreeFourths:
            return .fourths
        case .fullScreen, .almostMaximize, .center, .undo, .initialFrame:
            return .general
        }
    }

    var displayName: String {
        switch self {
        case .leftHalf: return "左半屏"
        case .rightHalf: return "右半屏"
        case .topHalf: return "上半屏"
        case .bottomHalf: return "下半屏"
        case .horizontalCenterHalf: return "中间半屏（水平）"
        case .verticalCenterHalf: return "中间半屏（垂直）"
        case .topLeft: return "左上角"
        case .topRight: return "右上角"
        case .bottomLeft: return "左下角"
        case .bottomRight: return "右下角"
        case .leftThird: return "左 1/3"
        case .leftTwoThirds: return "左 2/3"
        case .horizontalCenterThird: return "中 1/3（垂直条）"
        case .rightTwoThirds: return "右 2/3"
        case .rightThird: return "右 1/3"
        case .topThird: return "上 1/3"
        case .topTwoThirds: return "上 2/3"
        case .verticalCenterThird: return "中 1/3（水平条）"
        case .bottomTwoThirds: return "下 2/3"
        case .bottomThird: return "下 1/3"
        case .firstFourth: return "左 1/4"
        case .secondFourth: return "左中 1/4"
        case .thirdFourth: return "右中 1/4"
        case .fourthFourth: return "右 1/4"
        case .leftThreeFourths: return "左 3/4"
        case .rightThreeFourths: return "右 3/4"
        case .fullScreen: return "全屏"
        case .almostMaximize: return "几乎最大化"
        case .center: return "居中"
        case .undo: return "撤销上一步"
        case .initialFrame: return "恢复初始尺寸"
        }
    }

    var systemImage: String {
        switch self {
        case .leftHalf: return "rectangle.lefthalf.filled"
        case .rightHalf: return "rectangle.righthalf.filled"
        case .topHalf: return "rectangle.tophalf.filled"
        case .bottomHalf: return "rectangle.bottomhalf.filled"
        case .horizontalCenterHalf: return "rectangle.split.3x1"
        case .verticalCenterHalf: return "rectangle.split.1x3"
        case .topLeft: return "square.topleft.arrow.triangle.swap"
        case .topRight: return "square.topright.arrow.triangle.swap"
        case .bottomLeft: return "arrowtriangle.down.left.square"
        case .bottomRight: return "arrowtriangle.down.right.square"
        case .leftThird, .leftTwoThirds, .horizontalCenterThird,
             .rightTwoThirds, .rightThird:
            return "rectangle.split.3x1"
        case .topThird, .topTwoThirds, .verticalCenterThird,
             .bottomTwoThirds, .bottomThird:
            return "rectangle.split.1x3"
        case .firstFourth, .secondFourth, .thirdFourth, .fourthFourth,
             .leftThreeFourths, .rightThreeFourths:
            return "rectangle.split.2x2"
        case .fullScreen: return "rectangle.fill"
        case .almostMaximize: return "rectangle.inset.filled"
        case .center: return "rectangle.center.inset.filled"
        case .undo: return "arrow.uturn.backward"
        case .initialFrame: return "arrow.counterclockwise"
        }
    }

    /// 对 `visibleFrame` 的比例矩形（minX/minY/width/height ∈ [0,1]）。
    ///
    /// 坐标系为 NSScreen 左下原点、y 向上，因此「上」方向取较大的 y 偏移。
    /// 与 Loop 的 `WindowDirection.frameMultiplyValues` 同构，但**不做 y 翻转**。
    /// `nil` 表示该动作不能由比例矩形表达（`center` / `undo` / `initialFrame`）。
    var multiplyValues: CGRect? {
        switch self {
        // 半屏
        case .leftHalf: return CGRect(x: 0, y: 0, width: 1.0 / 2.0, height: 1)
        case .rightHalf: return CGRect(x: 1.0 / 2.0, y: 0, width: 1.0 / 2.0, height: 1)
        case .topHalf: return CGRect(x: 0, y: 1.0 / 2.0, width: 1, height: 1.0 / 2.0)
        case .bottomHalf: return CGRect(x: 0, y: 0, width: 1, height: 1.0 / 2.0)
        case .horizontalCenterHalf: return CGRect(x: 1.0 / 4.0, y: 0, width: 1.0 / 2.0, height: 1)
        case .verticalCenterHalf: return CGRect(x: 0, y: 1.0 / 4.0, width: 1, height: 1.0 / 2.0)
        // 四角
        case .topLeft: return CGRect(x: 0, y: 1.0 / 2.0, width: 1.0 / 2.0, height: 1.0 / 2.0)
        case .topRight: return CGRect(x: 1.0 / 2.0, y: 1.0 / 2.0, width: 1.0 / 2.0, height: 1.0 / 2.0)
        case .bottomLeft: return CGRect(x: 0, y: 0, width: 1.0 / 2.0, height: 1.0 / 2.0)
        case .bottomRight: return CGRect(x: 1.0 / 2.0, y: 0, width: 1.0 / 2.0, height: 1.0 / 2.0)
        // 三分（水平）
        case .leftThird: return CGRect(x: 0, y: 0, width: 1.0 / 3.0, height: 1)
        case .leftTwoThirds: return CGRect(x: 0, y: 0, width: 2.0 / 3.0, height: 1)
        case .horizontalCenterThird: return CGRect(x: 1.0 / 3.0, y: 0, width: 1.0 / 3.0, height: 1)
        case .rightTwoThirds: return CGRect(x: 1.0 / 3.0, y: 0, width: 2.0 / 3.0, height: 1)
        case .rightThird: return CGRect(x: 2.0 / 3.0, y: 0, width: 1.0 / 3.0, height: 1)
        // 三分（垂直）
        case .topThird: return CGRect(x: 0, y: 2.0 / 3.0, width: 1, height: 1.0 / 3.0)
        case .topTwoThirds: return CGRect(x: 0, y: 1.0 / 3.0, width: 1, height: 2.0 / 3.0)
        case .verticalCenterThird: return CGRect(x: 0, y: 1.0 / 3.0, width: 1, height: 1.0 / 3.0)
        case .bottomTwoThirds: return CGRect(x: 0, y: 0, width: 1, height: 2.0 / 3.0)
        case .bottomThird: return CGRect(x: 0, y: 0, width: 1, height: 1.0 / 3.0)
        // 四分
        case .firstFourth: return CGRect(x: 0, y: 0, width: 1.0 / 4.0, height: 1)
        case .secondFourth: return CGRect(x: 1.0 / 4.0, y: 0, width: 1.0 / 4.0, height: 1)
        case .thirdFourth: return CGRect(x: 2.0 / 4.0, y: 0, width: 1.0 / 4.0, height: 1)
        case .fourthFourth: return CGRect(x: 3.0 / 4.0, y: 0, width: 1.0 / 4.0, height: 1)
        case .leftThreeFourths: return CGRect(x: 0, y: 0, width: 3.0 / 4.0, height: 1)
        case .rightThreeFourths: return CGRect(x: 1.0 / 4.0, y: 0, width: 3.0 / 4.0, height: 1)
        // 其他
        case .fullScreen: return CGRect(x: 0, y: 0, width: 1, height: 1)
        case .almostMaximize: return CGRect(x: 0.01, y: 0.01, width: 0.98, height: 0.98)
        case .center, .undo, .initialFrame: return nil
        }
    }

    /// 计算目标 frame 时是否需要窗口的当前尺寸（仅「居中」需要）。
    var usesCurrentWindowSize: Bool { self == .center }

    /// 是否需要历史布局记录（撤销 / 恢复初始）。
    var usesLayoutRecords: Bool { self == .undo || self == .initialFrame }

    /// The radial-menu sector this action maps to. `nil` means the center
    /// (full screen) slot, or an action not exposed in the radial menu.
    /// 本轮径向菜单交互不变：仅原有 9 个动作参与映射，新增动作返回 `nil`。
    var radialSector: RadialSector? {
        switch self {
        case .topHalf: return .top
        case .topRight: return .topRight
        case .rightHalf: return .right
        case .bottomRight: return .bottomRight
        case .bottomHalf: return .bottom
        case .bottomLeft: return .bottomLeft
        case .leftHalf: return .left
        case .topLeft: return .topLeft
        default: return nil
        }
    }

    /// 默认无快捷键；用户可在设置中自行指定。
    static let defaultShortcuts: [LayoutShortcut] = []
}

/// The eight directional sectors of the radial menu, ordered clockwise.
/// `nil` primary action occupies the center slot (full screen).
nonisolated enum RadialSector: Int, CaseIterable {
    case top, topRight, right, bottomRight, bottom, bottomLeft, left, topLeft

    /// The action this sector maps to.
    var action: WindowLayoutAction {
        switch self {
        case .top: return .topHalf
        case .topRight: return .topRight
        case .right: return .rightHalf
        case .bottomRight: return .bottomRight
        case .bottom: return .bottomHalf
        case .bottomLeft: return .bottomLeft
        case .left: return .leftHalf
        case .topLeft: return .topLeft
        }
    }

    /// Maps a mouse displacement angle (in degrees, 0 = pointing right,
    /// counter-clockwise positive) to the nearest of the 8 radial sectors.
    nonisolated static func sector(forAngleDegrees degrees: CGFloat) -> RadialSector {
        let normalized = degrees.truncatingRemainder(dividingBy: 360)
        let positive = normalized < 0 ? normalized + 360 : normalized
        let step: CGFloat = 45
        let idx = Int((positive + step / 2) / step) % 8
        switch idx {
        case 0: return .right
        case 1: return .topRight
        case 2: return .top
        case 3: return .topLeft
        case 4: return .left
        case 5: return .bottomLeft
        case 6: return .bottom
        default: return .bottomRight
        }
    }
}

/// A user-configurable shortcut bound to a window layout action.
nonisolated struct LayoutShortcut: Codable, Identifiable, Hashable {
    let action: WindowLayoutAction
    var keyCode: CGKeyCode
    var modifiersRaw: UInt64

    var id: String { action.rawValue }

    var modifiers: CGEventFlags {
        get { CGEventFlags(rawValue: modifiersRaw) }
        set { modifiersRaw = newValue.rawValue }
    }

    var isUnset: Bool { keyCode == KeyComboFormatter.unboundKeyCode }

    var keyCombo: CaptureShortcut { CaptureShortcut(keyCode: keyCode, modifiers: modifiers) }

    private enum CodingKeys: String, CodingKey {
        case action, keyCode, modifiersRaw
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        action = try values.decode(WindowLayoutAction.self, forKey: .action)
        let storedKeyCode = try values.decode(CGKeyCode.self, forKey: .keyCode)
        modifiersRaw = try values.decode(UInt64.self, forKey: .modifiersRaw)
        keyCode = KeyComboFormatter.migratedKeyCode(storedKeyCode, modifiersRaw: modifiersRaw)
    }

    init(action: WindowLayoutAction,
         keyCode: CGKeyCode,
         modifiers: CGEventFlags) {
        self.action = action
        self.keyCode = keyCode
        self.modifiersRaw = modifiers.rawValue
    }

    var displayString: String {
        KeyComboFormatter.format(keyCode: keyCode, modifiers: modifiers)
    }
}
