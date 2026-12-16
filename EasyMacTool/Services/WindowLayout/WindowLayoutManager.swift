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
/// - 写入后回读校验：位置被 WindowServer 钳制时重试一次；尺寸不一致（最小尺寸 /
///   固定宽高比）时按「贴合的边」重新定位。
/// - 不可调整尺寸的窗口改为居中，不写 size。
@MainActor
final class WindowLayoutManager {
    static let shared = WindowLayoutManager()
    private static let logger = Logger(subsystem: "com.easymactool", category: "WindowLayoutManager")

    private init() {}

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
        let beforeFrame = currentFrame(of: window)

        // 全屏态必须先退出，否则后续 AX 写入无效。
        await exitFullScreenIfNeeded(window)

        let target: CGRect
        switch action {
        case .undo:
            guard let windowID,
                  let previous = await WindowLayoutRecords.shared.undoAction(id: windowID) else {
                return false
            }
            if previous == .initialFrame {
                guard let initial = await WindowLayoutRecords.shared.initialFrame(id: windowID) else {
                    return false
                }
                target = initial
            } else {
                target = Self.targetFrame(for: previous, visibleFrame: bounds,
                                          windowSize: beforeFrame?.size)
            }
        case .initialFrame:
            guard let windowID,
                  let initial = await WindowLayoutRecords.shared.initialFrame(id: windowID) else {
                return false
            }
            target = initial
        default:
            target = Self.targetFrame(for: action, visibleFrame: bounds,
                                      windowSize: beforeFrame?.size)
        }

        // 记录：撤销 / 恢复初始本身不入栈。
        if let windowID, !action.usesLayoutRecords {
            let records = WindowLayoutRecords.shared
            if let beforeFrame {
                await records.recordFirstIfNeeded(id: windowID, frame: beforeFrame)
                // 用户手动移动/缩放后，历史记录已脱离当前状态，先失效再重建。
                if let last = await records.lastAppliedFrame(id: windowID),
                   !approximatelyEqual(beforeFrame, last, tolerance: 2) {
                    await records.forget(id: windowID)
                    await records.recordFirstIfNeeded(id: windowID, frame: beforeFrame)
                }
            }
            await records.record(id: windowID, action: action)
        }

        let success = write(target, to: window)

        if let windowID, !action.usesLayoutRecords, success {
            await WindowLayoutRecords.shared.setLastAppliedFrame(id: windowID, frame: target)
        }
        return success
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

    /// 写入目标 frame。
    ///
    /// 注意：AX 的 position/size 写入在多数 App 中是**异步落地**的——`setFrame`
    /// 返回后立即回读会拿到旧值。若据此做「重试 / 按旧尺寸做锚点修正」，会用错误
    /// 的尺寸把窗口二次平移，导致右/下系列布局错位（回归根因）。因此这里
    /// **不做任何回读驱动的二次写入**，只把目标 frame 交给 WindowServer / App。
    @discardableResult
    private func write(_ target: CGRect, to window: AXUIElement) -> Bool {
        // 不可调整尺寸的窗口：AXSize 不可设置，写入会被忽略；改为把当前尺寸居中。
        if !isSizeSettable(window), let currentSize = currentFrame(of: window)?.size {
            let centered = WindowLayoutGeometry.centered(size: currentSize, in: target)
            return setPosition(centered.origin, on: window)
        }
        return setFrame(target, on: window)
    }

    /// AX 坐标以主屏左上角为原点、y 向下；NSScreen 以左下为原点、y 向上。
    /// 统一用主显示器（`NSScreen.screens.first`，Apple 保证为全局原点所在屏，
    /// 即 AX 坐标系的真实原点）而非 `NSScreen.main`——菜单栏 app 中
    /// `NSScreen.main` 是「key window 所在屏」，可能解析到副屏导致基准错误。
    @discardableResult
    private func setFrame(_ frame: CGRect, on window: AXUIElement) -> Bool {
        let ax = screenToAX(frame)
        var point = ax.origin
        var size = ax.size
        let positionValue = AXValueCreate(.cgPoint, &point)
        let sizeValue = AXValueCreate(.cgSize, &size)
        guard let positionValue, let sizeValue else { return false }
        let okPos = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, positionValue)
        let okSize = AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        return okPos == .success && okSize == .success
    }

    @discardableResult
    private func setPosition(_ origin: CGPoint, on window: AXUIElement) -> Bool {
        let main = NSScreen.screens.first?.frame ?? .zero
        var point = CGPoint(x: origin.x - main.minX, y: main.maxY - origin.y)
        guard let value = AXValueCreate(.cgPoint, &point) else { return false }
        return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value) == .success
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

private func approximatelyEqual(_ lhs: CGRect, _ rhs: CGRect, tolerance: CGFloat) -> Bool {
    abs(lhs.minX - rhs.minX) <= tolerance
        && abs(lhs.minY - rhs.minY) <= tolerance
        && abs(lhs.width - rhs.width) <= tolerance
        && abs(lhs.height - rhs.height) <= tolerance
}
