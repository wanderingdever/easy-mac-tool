import AppKit
import CoreGraphics
import Foundation

/// Store actual window rectangles, including the size before centering and
/// the original display. Only commit after the AX operation succeeds.
struct WindowLayoutRecords {
    private struct Record {
        var initial: CGRect
        var previous: [CGRect] = []
        var last: CGRect
    }
    private var records: [CGWindowID: Record] = [:]

    mutating func forget(id: CGWindowID) { records[id] = nil }

    func destination(for action: WindowLayoutAction, id: CGWindowID) -> CGRect? {
        switch action {
        case .undo: return records[id]?.previous.last
        case .initialFrame: return records[id]?.initial
        default: return nil
        }
    }

    mutating func commit(id: CGWindowID, action: WindowLayoutAction, before: CGRect, after: CGRect) {
        if records[id] == nil && records.count >= 64 { records.removeAll() }
        let fresh = Record(initial: before, last: before)
        var record = records[id] ?? fresh
        switch action {
        case .undo:
            _ = record.previous.popLast()
        case .initialFrame:
            record.previous.removeAll()
        default:
            if !approximatelyEqual(before, record.last, tolerance: 2) { record = fresh }
            if !approximatelyEqual(before, after, tolerance: 1) {
                record.previous.append(before)
                if record.previous.count > 64 { record.previous.removeFirst() }
            }
        }
        record.last = after
        records[id] = record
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
