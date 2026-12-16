import AppKit
import CoreGraphics
import Foundation

/// 按窗口（`CGWindowID`）记录初始 frame 与布局动作栈，供「撤销上一步 /
/// 恢复初始尺寸」使用。对应 Loop `WindowRecords` 的简化版。
///
/// 动作栈头插：`actions[0]` 为最近一次应用的动作，栈底固定为 `.initialFrame`
/// （代表窗口未被本项目排布前的状态）。`undo` 移除栈顶并返回新的栈顶动作，
/// 因此「一路撤销」最终会回到 `.initialFrame`。
actor WindowLayoutRecords {
    static let shared = WindowLayoutRecords()
    private init() {}

    private struct Record {
        let initialFrame: CGRect
        var actions: [WindowLayoutAction]
        /// 上一次由本模块写入的目标 frame，用于识别「用户手动移动/缩放」。
        var lastAppliedFrame: CGRect?
    }

    private var records: [CGWindowID: Record] = [:]

    /// 上限保护：窗口关闭后条目不会自动消失，超过上限时整体清空（这些记录
    /// 只服务于「后悔药」，丢失的代价可接受，且能避免长期运行下的无界增长）。
    private static let maximumTrackedWindows = 64

    /// 首次排布某窗口时记录其原始 frame。已存在则保持不变。
    func recordFirstIfNeeded(id: CGWindowID, frame: CGRect) {
        guard records[id] == nil else { return }
        if records.count >= Self.maximumTrackedWindows {
            records.removeAll()
        }
        records[id] = Record(initialFrame: frame, actions: [.initialFrame], lastAppliedFrame: nil)
    }

    /// 上一次写入的目标 frame（nil = 尚未由本模块排布过）。
    func lastAppliedFrame(id: CGWindowID) -> CGRect? {
        records[id]?.lastAppliedFrame
    }

    /// 记录本次写入的目标 frame。
    func setLastAppliedFrame(id: CGWindowID, frame: CGRect) {
        records[id]?.lastAppliedFrame = frame
    }

    /// 记录一次已应用的布局动作（头插）。`undo` / `initialFrame` 自身不入栈。
    func record(id: CGWindowID, action: WindowLayoutAction) {
        guard !action.usesLayoutRecords else { return }
        records[id]?.actions.insert(action, at: 0)
    }

    /// 是否还能继续撤销。
    func canUndo(id: CGWindowID) -> Bool {
        (records[id]?.actions.count ?? 0) >= 2
    }

    /// 撤销一步：移除栈顶动作，返回应当重新应用的动作（可能是 `.initialFrame`）。
    func undoAction(id: CGWindowID) -> WindowLayoutAction? {
        guard var record = records[id], record.actions.count >= 2 else { return nil }
        record.actions.removeFirst()
        records[id] = record
        return record.actions.first
    }

    /// 窗口首次被排布前的原始 frame。
    func initialFrame(id: CGWindowID) -> CGRect? {
        records[id]?.initialFrame
    }

    /// 清除记录（用户手动移动/缩放窗口后调用，避免撤销到陈旧状态）。
    func forget(id: CGWindowID) {
        records.removeValue(forKey: id)
    }
}

/// 取 `AXUIElement` 对应 `CGWindowID` 的私有符号桥接。
/// `_AXUIElementGetWindow` 未公开但长期稳定；本 App 未启用沙箱，可直接使用。
@_silgen_name("_AXUIElementGetWindow")
nonisolated private func _AXUIElementGetWindow(_ element: AXUIElement,
                                               _ windowID: inout CGWindowID) -> AXError

nonisolated enum AXWindowBridge {
    /// `AXUIElement` → `CGWindowID`（WindowServer 窗口号）。取不到时返回 `nil`。
    static func windowID(of element: AXUIElement) -> CGWindowID? {
        var id: CGWindowID = 0
        guard _AXUIElementGetWindow(element, &id) == .success, id != 0 else { return nil }
        return id
    }
}
