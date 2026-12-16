import AppKit
import ApplicationServices
import os
import SwiftUI

/// 拖动窗口到屏幕边缘时的吸附与预览。
///
/// 移植 Loop `WindowDragManager` + `PreviewController` 的简化版：
/// - 仅在「窗口布局总开关 + 拖拽吸附」同时开启时安装全局鼠标监听（关闭即零开销）。
/// - 拖动开始时用 `AXUIElementCopyElementAtPosition` 解析被拖动的窗口。
/// - 拖动过程中按边缘分区解析目标动作，并显示目标区域预览浮层。
/// - 松开鼠标时把解析出的动作应用到该窗口（复用 `WindowLayoutManager` 的
///   写入 / 回读校验 / 最小尺寸锚点修正逻辑）。
@MainActor
final class WindowDragSnapController {
    static let shared = WindowDragSnapController()
    private static let logger = Logger(subsystem: "com.easymactool", category: "WindowDragSnap")

    private init() {}

    private var dragMonitor: Any?
    private var upMonitor: Any?

    // AX reads run serially. Only the main actor owns drag state, and a
    // response for a previous mouse-down can never revive a finished session.
    nonisolated private struct Probe: @unchecked Sendable {
        let window: AXUIElement
        let start: CGPoint
        let windowID: CGWindowID?
    }
    private let probeQueue = DispatchQueue(label: "EasyMacTool.snap-probe", qos: .userInitiated)
    private var probe: Probe?
    private var generation = 0
    private var pending = false
    private var rejected = false
    private var moved = false
    private var latest: CGPoint?
    private var activeScreen: NSScreen?
    private var resolvedAction: WindowLayoutAction?

    private var panel: SnapPreviewPanel?
    private var hostingView: NSHostingView<SnapPreviewView>?
    private let previewModel = SnapPreviewModel()

    var isRunning: Bool { dragMonitor != nil }

    // MARK: - Lifecycle

    func start() {
        stop()
        dragMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in
            MainActor.assumeIsolated { self?.enqueue(at: NSEvent.mouseLocation) }
        }
        upMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.moved { self.updatePreview(at: NSEvent.mouseLocation) }
                self.finishSession(commit: true)
            }
        }
    }

    func stop() {
        if let dragMonitor { NSEvent.removeMonitor(dragMonitor) }
        if let upMonitor { NSEvent.removeMonitor(upMonitor) }
        dragMonitor = nil
        upMonitor = nil
        finishSession(commit: false)
    }

    private func enqueue(at point: CGPoint) {
        guard !rejected else { return }
        latest = point
        guard !pending else { return }
        guard !CaptureCoordinator.isCaptureSurfaceActive else {
            rejected = true
            return
        }
        pending = true
        let token = generation
        if moved {
            let hz = max(60, activeScreen?.maximumFramesPerSecond ?? 60)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1 / Double(hz)) { [weak self] in
                guard let self, self.generation == token, let latest = self.latest else { return }
                self.pending = false
                self.updatePreview(at: latest)
            }
            return
        }
        let previous = probe
        let main = NSScreen.screens.first?.frame ?? .zero
        let axPoint = CGPoint(x: point.x - main.minX, y: main.maxY - point.y)
        latest = nil
        probeQueue.asyncAfter(deadline: .now() + (previous == nil ? 0 : 0.025)) { [weak self] in
            let interval = InteractionTrace.begin("SnapWindowProbe")
            let candidate = previous ?? Self.resolve(at: axPoint)
            let current = candidate.flatMap { previous == nil ? $0.start : Self.position(of: $0.window) }
            InteractionTrace.end("SnapWindowProbe", interval)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == token else { return }
                self.pending = false
                guard let candidate, let current else { self.rejected = true; return }
                self.probe = candidate
                if abs(current.x - candidate.start.x) > 2 || abs(current.y - candidate.start.y) > 2 {
                    self.moved = true
                    if let id = candidate.windowID {
                        Task { await WindowLayoutRecords.shared.forget(id: id) }
                    }
                    self.updatePreview(at: self.latest ?? point)
                } else if let next = self.latest {
                    self.enqueue(at: next)
                }
            }
        }
    }

    private func updatePreview(at location: CGPoint) {
        guard let screen = Self.screen(containing: location) ?? activeScreen else { return }
        let menuBarHeight = max(0, screen.frame.maxY - screen.visibleFrame.maxY)
        let action = WindowSnapZoneResolver.resolve(mouseLocation: location,
                                                    currentAction: resolvedAction,
                                                    screenFrame: screen.frame,
                                                    menuBarHeight: menuBarHeight)
        guard let action else {
            resolvedAction = nil
            hidePreview()
            return
        }

        guard resolvedAction != action || activeScreen !== screen else { return }
        activeScreen = screen
        resolvedAction = action
        showPreview(action: action, screen: screen)
    }

    private func finishSession(commit: Bool) {
        let action = resolvedAction
        let window = probe?.window
        let screen = activeScreen
        generation &+= 1
        pending = false
        moved = false
        rejected = false
        probe = nil
        latest = nil
        resolvedAction = nil
        activeScreen = nil
        hidePreview()

        guard commit, let action, let window, let screen else { return }
        Task { _ = await WindowLayoutManager.shared.apply(action, to: window, screen: screen) }
    }

    // MARK: - Preview

    private func showPreview(action: WindowLayoutAction, screen: NSScreen) {
        guard let panel = ensurePanel() else { return }
        let target = WindowLayoutManager.targetFrame(for: action, visibleFrame: screen.visibleFrame)
        panel.setFrame(screen.frame, display: false)
        // 目标 frame 由 NSScreen 坐标（左下原点）转成面板内局部坐标（顶左原点）。
        previewModel.rect = CGRect(x: target.minX - screen.frame.minX,
                                   y: screen.frame.maxY - target.maxY,
                                   width: target.width,
                                   height: target.height)
        previewModel.isShown = true
        panel.orderFrontRegardless()
    }

    private func hidePreview() {
        guard previewModel.isShown else { return }
        previewModel.isShown = false
        // 等淡出动画播完再 orderOut，避免面板长期停留在屏幕上。
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard let self, !self.previewModel.isShown else { return }
            self.panel?.orderOut(nil)
        }
    }

    private func ensurePanel() -> SnapPreviewPanel? {
        if let panel { return panel }
        let panel = SnapPreviewPanel()
        let hosting = NSHostingView(rootView: SnapPreviewView(model: previewModel))
        hosting.wantsLayer = true
        hosting.layer?.isOpaque = false
        hosting.layer?.backgroundColor = nil
        hosting.autoresizingMask = [.width, .height]
        panel.contentView = hosting
        self.panel = panel
        self.hostingView = hosting
        return panel
    }

    // MARK: - AX helpers

    /// 取指定屏幕坐标处最上层窗口的 AX 元素（对应 Loop `WindowUtility.windowAtPosition`
    /// 的公共 API 路径）。
    nonisolated private static func resolve(at axPoint: CGPoint) -> Probe? {
        guard AXIsProcessTrusted() else { return nil }
        let systemWide = AXUIElementCreateSystemWide()
        var elementRef: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide,
                                               Float(axPoint.x), Float(axPoint.y),
                                               &elementRef) == .success,
              let element = elementRef else { return nil }
        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &windowRef) == .success,
              let value = windowRef,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let window = unsafeDowncast(value, to: AXUIElement.self)
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success, pid != getpid(),
              let start = position(of: window) else { return nil }
        return Probe(window: window, start: start, windowID: AXWindowBridge.windowID(of: window))
    }

    nonisolated private static func position(of window: AXUIElement) -> CGPoint? {
        var position: CFTypeRef?
        var point = CGPoint.zero
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &position) == .success,
              let position, CFGetTypeID(position) == AXValueGetTypeID(),
              AXValueGetValue(position as! AXValue, .cgPoint, &point) else { return nil }
        return point
    }

    /// 光标所在屏；处于屏幕缝隙（dead zone）时按距离选最近屏，避免误落到主屏。
    private static func screen(containing point: CGPoint) -> NSScreen? {
        if let exact = NSScreen.screens.first(where: { $0.frame.contains(point) }) {
            return exact
        }
        guard !NSScreen.screens.isEmpty else { return nil }
        var best: (screen: NSScreen, distance: CGFloat)?
        for screen in NSScreen.screens {
            let rect = screen.frame
            let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
            let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
            let distance = sqrt(dx * dx + dy * dy)
            if best == nil || distance < best!.distance {
                best = (screen, distance)
            }
        }
        return best?.screen
    }
}
