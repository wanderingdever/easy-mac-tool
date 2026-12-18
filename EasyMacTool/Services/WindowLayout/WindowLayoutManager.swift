import AppKit
import ApplicationServices
import os

/// Applies window layout actions (halves / thirds / quarters / full screen /
/// centering / undo) to a target window via the Accessibility API. Requires the
/// Accessibility permission to read/write another app's window position and size.
///
/// 稳健性设计（对照 Loop `WindowEngine` / `Window`）：
/// - 目标窗口过滤：拒绝 sheet、最小化窗口与系统进程，聚焦窗口不合格时回退到
///   该 App 面积最大的标准窗口。
/// - macOS 全屏态先退出，再写入目标 frame（否则 AX 写入静默失败）。
/// - 写入后回读校验：等待异步写入稳定后最多重试一次。
/// - 不可调整尺寸的窗口改为居中，不写 size。
@MainActor
final class WindowLayoutManager {
    static let shared = WindowLayoutManager()
    private static let logger = Logger(subsystem: "com.easymactool", category: "WindowLayoutManager")

    private init() {}
    private var records = WindowLayoutRecords()
    private var revisions: [CGWindowID: UUID] = [:]

    func forget(id: CGWindowID) {
        revisions[id] = nil
        records.forget(id: id)
    }

    /// 不参与窗口布局的系统进程 bundleID（对应 Loop `Window.invalidBundleIDs` 的简化）。
    private static let excludedBundleIDs: Set<String> = [
        "com.apple.dock",
        "com.apple.WindowManager",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.systemuiserver"
    ]

    /// 需要拒绝的窗口 subrole（sheet 是弹窗/对话框，排布它没有意义）。
    private static let rejectedSubroles: Set<String> = ["AXSheet"]

    /// macOS 全屏态属性（`kAXFullScreenAttribute` 在当前 SDK 未导出，用字面量）。
    private static let fullScreenAttribute = "AXFullScreen" as CFString

    // MARK: - Entry points

    /// Applies a layout action to the current frontmost window.
    /// - Parameters:
    ///   - action: the layout to apply.
    ///   - overrideScreen: when non-nil, tile on this screen instead of the
    ///     frontmost window's screen (used by the radial menu, which follows
    ///     the mouse).
    /// - Returns: true on success; false when the window/AX access failed or
    ///   the Accessibility permission is missing.
    @discardableResult
    func apply(_ action: WindowLayoutAction, screen overrideScreen: NSScreen? = nil) async -> Bool {
        guard AccessibilityChecker.isTrusted else { return false }
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        if let bundleID = app.bundleIdentifier, Self.excludedBundleIDs.contains(bundleID) {
            return false
        }
        let pid = app.processIdentifier
        guard pid > 0 else { return false }
        let axApp = AXUIElementCreateApplication(pid)
        guard let window = resolvedTargetWindow(of: axApp) else { return false }
        guard let screen = overrideScreen ?? screen(for: window) ?? NSScreen.main else { return false }
        return await apply(action, to: window, screen: screen)
    }

    /// Applies a layout action to an explicitly given window. Used by the radial
    /// menu's frontmost path and by drag-to-edge snapping (which targets the
    /// dragged window rather than the frontmost one).
    @discardableResult
    func apply(_ action: WindowLayoutAction, to window: AXUIElement, screen: NSScreen) async -> Bool {
        guard AccessibilityChecker.isTrusted else { return false }
        let bounds = screen.visibleFrame
        let windowID = AXWindowBridge.windowID(of: window)
        let revision = UUID()
        if let windowID { revisions[windowID] = revision }
        defer {
            if let windowID, revisions[windowID] == revision { revisions[windowID] = nil }
        }
        func current() -> Bool {
            !Task.isCancelled && (windowID.map { revisions[$0] == revision } ?? true)
        }

        let saved = windowID.flatMap { records.destination(for: action, id: $0) }
        guard !action.usesLayoutRecords || saved != nil else { return false }
        await exitFullScreenIfNeeded(window)
        guard current(), !isFullScreen(window), let before = currentFrame(of: window) else { return false }
        let target = saved ?? Self.targetFrame(for: action, visibleFrame: bounds, windowSize: before.size)
        let resizable = isSizeSettable(window)
        let requested = resizable ? target : WindowLayoutGeometry.centered(size: before.size, in: target)
        guard write(requested, before: before, resize: resizable, to: window) else { return false }

        // AX writes may settle later. Never use a stale initial size to move
        // the window again, or let a delayed retry override a newer layout.
        var actual = currentFrame(of: window)
        if actual.map({ !approximatelyEqual($0, requested, tolerance: 2) }) ?? true {
            try? await Task.sleep(for: .milliseconds(75))
            guard current(), let settled = currentFrame(of: window) else { return false }
            actual = settled
            if resizable && !approximatelyEqual(settled, requested, tolerance: 2) {
                guard write(requested, before: settled, resize: true, to: window) else { return false }
                try? await Task.sleep(for: .milliseconds(65))
                guard current() else { return false }
                actual = currentFrame(of: window)
            }
        }
        guard let actual else { return false }
        if approximatelyEqual(actual, before, tolerance: 1),
           !approximatelyEqual(actual, requested, tolerance: 2) { return false }
        if let windowID {
            records.commit(id: windowID, action: action, before: before, after: actual)
        }
        return true
    }

    // MARK: - Target frame

    /// Computes the target frame for a layout action on the given screen,
    /// using that screen's visible frame (bottom-left origin, same space as
    /// AX window coordinates).
    func frame(for action: WindowLayoutAction, on screen: NSScreen,
               windowSize: CGSize? = nil) -> CGRect {
        Self.targetFrame(for: action, visibleFrame: screen.visibleFrame, windowSize: windowSize)
    }

    /// 比例类动作由 `WindowLayoutAction.multiplyValues` 数据驱动；
    /// `center` 需要窗口当前尺寸；`undo` / `initialFrame` 由调用方用记录单独处理
    /// （此处仅返回可用区占位）。
    nonisolated static func targetFrame(for action: WindowLayoutAction,
                                        visibleFrame vf: CGRect,
                                        windowSize: CGSize? = nil) -> CGRect {
        switch action {
        case .center:
            let size = windowSize ?? CGSize(width: vf.width / 2, height: vf.height / 2)
            return WindowLayoutGeometry.centered(size: size, in: vf)
        case .undo, .initialFrame:
            return vf
        default:
            guard let m = action.multiplyValues else { return vf }
            return WindowLayoutGeometry.frame(in: vf, multiply: m)
        }
    }

    // MARK: - Window resolution

    /// 聚焦窗口；当它是 sheet / 最小化窗口（不可能被排布）时，回退到该 App
    /// 面积最大的标准窗口（对应 Loop `Window` 的层级 / subrole 过滤）。
    private func resolvedTargetWindow(of axApp: AXUIElement) -> AXUIElement? {
        if let focused = attributeElement(axApp, kAXFocusedWindowAttribute as CFString),
           isLayoutEligible(focused) {
            return focused
        }
        guard let windows = attributeElements(axApp, kAXWindowsAttribute as CFString) else { return nil }
        return windows
            .filter { isLayoutEligible($0) }
            .max { (area(of: $0) ?? 0) < (area(of: $1) ?? 0) }
    }

    private func isLayoutEligible(_ window: AXUIElement) -> Bool {
        if let role = attributeString(window, kAXRoleAttribute as CFString),
           role != (kAXWindowRole as String) {
            return false
        }
        if let subrole = attributeString(window, kAXSubroleAttribute as CFString),
           Self.rejectedSubroles.contains(subrole) {
            return false
        }
        if let minimized = attributeBool(window, kAXMinimizedAttribute as CFString), minimized {
            return false
        }
        return true
    }

    private func area(of window: AXUIElement) -> CGFloat? {
        currentFrame(of: window).map { $0.width * $0.height }
    }

    /// The screen containing the window's current frame, falling back to the
    /// screen under the pointer, then the main screen.
    private func screen(for window: AXUIElement) -> NSScreen? {
        guard let nsFrame = currentFrame(of: window) else { return fallbackScreen() }
        return NSScreen.screens.first(where: { $0.frame.contains(nsFrame.center) }) ?? fallbackScreen()
    }

    private func fallbackScreen() -> NSScreen? {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(pointer) })
            ?? NSScreen.screens.first
    }

    // MARK: - Full screen

    private func exitFullScreenIfNeeded(_ window: AXUIElement) async {
        guard isFullScreen(window) else { return }
        AXUIElementSetAttributeValue(window, Self.fullScreenAttribute,
                                     kCFBooleanFalse)
        // 退全屏伴随窗口动画，需短暂等待后再写入目标 frame（有次数上限，避免卡死）。
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(50))
            if !isFullScreen(window) { return }
        }
        Self.logger.warning("[WindowLayout] window did not exit full screen in time")
    }

    private func isFullScreen(_ window: AXUIElement) -> Bool {
        attributeBool(window, Self.fullScreenAttribute) ?? false
    }

    // MARK: - Writing

    // Shrink first so moving down cannot push the old full-height
    // window into the Dock. Grow after positioning on the target screen.
    private func write(_ frame: CGRect, before: CGRect, resize: Bool, to window: AXUIElement) -> Bool {
        var origin = screenToAX(frame).origin
        guard let point = AXValueCreate(.cgPoint, &origin) else { return false }
        func setSize(_ size: CGSize) -> Bool {
            var size = size
            guard let value = AXValueCreate(.cgSize, &size) else { return false }
            return AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, value) == .success
        }
        let smaller = CGSize(width: min(frame.width, before.width), height: min(frame.height, before.height))
        if resize && smaller != before.size && !setSize(smaller) { return false }
        guard AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, point) == .success else { return false }
        return !resize || frame.size == smaller || setSize(frame.size)
    }

    private func isSizeSettable(_ window: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &settable) == .success else {
            // 判定失败时按「可调整」处理，保持原有行为。
            return true
        }
        return settable.boolValue
    }

    // MARK: - Coordinates

    /// AX（左上原点、y 向下）→ NSScreen（左下原点、y 向上）。
    private func axToScreen(_ rect: CGRect) -> CGRect {
        let main = NSScreen.screens.first?.frame ?? .zero
        return CGRect(x: rect.minX + main.minX,
                      y: main.maxY - rect.maxY,
                      width: rect.width, height: rect.height)
    }

    /// NSScreen（左下原点、y 向上）→ AX（左上原点、y 向下）。
    private func screenToAX(_ rect: CGRect) -> CGRect {
        let main = NSScreen.screens.first?.frame ?? .zero
        return CGRect(x: rect.minX - main.minX,
                      y: main.maxY - rect.maxY,
                      width: rect.width, height: rect.height)
    }

    private func currentFrame(of window: AXUIElement) -> CGRect? {
        guard let pos = cgPoint(window, kAXPositionAttribute as CFString),
              let size = cgSize(window, kAXSizeAttribute as CFString) else { return nil }
        return axToScreen(CGRect(origin: pos, size: size))
    }

    // MARK: - AX attribute helpers

    private func attributeElement(_ element: AXUIElement, _ attribute: CFString) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success,
              let value = ref,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private func attributeElements(_ element: AXUIElement, _ attribute: CFString) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success,
              let value = ref,
              CFGetTypeID(value) == CFArrayGetTypeID() else { return nil }
        return value as? [AXUIElement]
    }

    private func attributeString(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success else { return nil }
        return ref as? String
    }

    private func attributeBool(_ element: AXUIElement, _ attribute: CFString) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success else { return nil }
        return ref as? Bool
    }

    private func cgPoint(_ element: AXUIElement, _ attribute: CFString) -> CGPoint? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success,
              let value = ref,
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = value as! AXValue
        var point = CGPoint.zero
        guard AXValueGetValue(axValue, .cgPoint, &point) else { return nil }
        return point
    }

    private func cgSize(_ element: AXUIElement, _ attribute: CFString) -> CGSize? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success,
              let value = ref,
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = value as! AXValue
        var size = CGSize.zero
        guard AXValueGetValue(axValue, .cgSize, &size) else { return nil }
        return size
    }
}

private extension CGRect {
    var center: CGPoint {
        CGPoint(x: midX, y: midY)
    }
}

func approximatelyEqual(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat) -> Bool {
    abs(lhs.minX - rhs.minX) <= tolerance
        && abs(lhs.minY - rhs.minY) <= tolerance
        && abs(lhs.width - rhs.width) <= tolerance
        && abs(lhs.height - rhs.height) <= tolerance
}
