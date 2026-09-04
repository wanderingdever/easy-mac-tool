import AppKit

enum CaptureOverlayMode {
    case screenshot
    case recording
    case scroll
}

enum CaptureOverlayResult {
    case image(NSImage)
    case region(rect: NSRect, screen: NSScreen)
    /// 长截图滚动结果（复刻 LongScreenShot 单遮罩流程后产出）。
    case longResult(image: NSImage, screen: NSScreen)
}

/// Owns the screenshot selection overlay. Presents one borderless panel per
/// screen, waits for a region or window selection, captures it, and reports
/// the image through the completion handler.
@MainActor
final class CaptureOverlayController: NSObject, SelectionViewDelegate {
    private var panels: [NSPanel] = []
    private var selectionViews: [SelectionView] = []
    private var keyMonitor: Any?
    /// P1-18: local monitor 只有 app 激活时才收到事件；LSUIElement app 未激活时
    /// 键盘事件派发给前台 app。global monitor 兜底 Esc。
    private var escGlobalMonitor: Any?
    /// P1-18: 右键取消路径（本地 + 全局，与截图 overlay 行为一致）。
    private var rightMouseLocalMonitor: Any?
    private var rightMouseGlobalMonitor: Any?
    private var isPresented = false
    private let windowDetector = WindowDetector()
    private let mode: CaptureOverlayMode
    private let completion: (CaptureOverlayResult?) -> Void

    // MARK: - 滚动抓取会话
    // 复刻 LongScreenShot：同一遮罩内"选完即开抓"，状态/预览承载于被排除浮层；
    // 任意键结束（Esc/右键取消）后直接交付结果给调用方（进编辑器标注）。

    private var isScrollSessionActive = false
    private var sessionCapturer: ScrollCapturer?
    private var sessionHintWindow: ScrollCaptureHintWindow?
    private var sessionPreviewWindow: ScrollPreviewWindow?
    private var sessionKeyMonitor: Any?
    private var sessionRightMonitor: Any?
    private var sessionScreen: NSScreen?
    private var sessionScreenRect: NSRect = .zero
    private var sessionActivePanel: NSPanel?
    private var sessionTargetView: SelectionView?

    init(mode: CaptureOverlayMode = .screenshot,
         completion: @escaping (CaptureOverlayResult?) -> Void) {
        self.mode = mode
        self.completion = completion
    }

    func present() {
        guard !isPresented else { return }
        isPresented = true

        for screen in NSScreen.screens {
            let panel = NSPanel(
                contentRect: screen.frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = false
            panel.acceptsMouseMovedEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.isReleasedWhenClosed = false
            // 截图/长截图 UI 浮层不进入任何屏幕采集（防被拼进长截图帧）。
            panel.sharingType = .none

            let selectionView = SelectionView(frame: screen.frame)
            selectionView.delegate = self
            selectionView.windowDetector = windowDetector
            panel.contentView = selectionView
            panel.orderFrontRegardless()

            panels.append(panel)
            selectionViews.append(selectionView)
        }

        let primary = NSScreen.screens.first?.frame
        let area = (primary?.width ?? 0) * (primary?.height ?? 0)
        if case .success(let windows) = WindowDetector.snapshot(primaryScreenArea: area) {
            windowDetector.apply(windows)
        }
        selectionViews.forEach { $0.refreshHoverAtCurrentMouseLocation() }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.cancel()
                return nil
            }
            return event
        }
        // LSUIElement + nonactivatingPanel：本 app 未激活时键盘事件派发给
        // 前台 app，local monitor 收不到 Esc。global monitor 兜底。
        escGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.cancel()
            }
        }
        // 右键取消路径（本地 + 全局，与截图 overlay 行为一致）。
        rightMouseLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) { [weak self] _ in
            self?.cancel()
            return nil
        }
        rightMouseGlobalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .rightMouseDown) { [weak self] _ in
            self?.cancel()
        }
        // Activate so NSCursor APIs and cursor rects take effect（参照
        // OverlayWindowController 同款理由：LSUIElement 后台 app 的光标变更
        // 未激活时被 WindowServer 忽略）。结束时调用方经 completion(nil) →
        // frontmost?.activate 归还焦点。
        NSApp.activate(ignoringOtherApps: true)
    }

    func cancel() {
        guard isPresented else { return }
        if isScrollSessionActive {
            cancelScrollSession()
            return
        }
        removeGeneralMonitors()
        tearDown()
        completion(nil)
    }

    func selectionDidStart(reason: SelectionStartReason) {}

    func selectionDidComplete(
        rect: NSRect,
        inView view: NSView,
        isWindowSelection: Bool,
        windowID: CGWindowID?
    ) {
        guard let screen = view.window?.screen else {
            cancel()
            return
        }
        // view 局部坐标 → 全局 NSScreen 坐标 → CG 全局坐标（主屏左上原点）。
        // 原实现 x 未加 screen origin、y 相对本屏顶部，副屏整体错位（潜伏 bug）。
        let screenRect = view.window?.convertToScreen(view.convert(rect, to: nil)) ?? rect
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let cgRect = CGRect(
            x: screenRect.minX,
            y: primaryHeight - screenRect.maxY,
            width: screenRect.width,
            height: screenRect.height
        )

        // EAS-long-flow：长截图复刻 LongScreenShot —— 同一遮罩内选完即开抓，
        // 不再 tearDown 后另开"编辑器全屏浮层"（两次换窗是历史编排差异来源）。
        if mode == .scroll {
            beginScrollCaptureSession(
                localRect: rect,
                screenRect: screenRect,
                screen: screen,
                completedIn: view
            )
            return
        }

        tearDown()
        switch mode {
        case .screenshot:
            if isWindowSelection, let windowID {
                Task { @MainActor in
                    let image = try? await ScreenCapturer.captureWindowAsync(
                        windowID: windowID,
                        pointSize: nil
                    )
                    // P2: 捕获失败不再静默吞掉（原直接 completion(nil)，
                    // 用户点选窗口后无任何反馈）。
                    if image == nil {
                        ToastWindow.show(
                            message: L10n.windowCaptureFailed,
                            on: screen,
                            duration: 3.0
                        )
                    }
                    self.completion(image.map { .image($0) })
                }
            } else {
                Task { @MainActor in
                    let image = await ScreenCapturer.captureRegion(rect: cgRect, screen: screen)
                    if image == nil {
                        ToastWindow.show(
                            message: L10n.windowCaptureFailed,
                            on: screen,
                            duration: 3.0
                        )
                    }
                    self.completion(image.map { .image($0) })
                }
            }
        case .recording:
            completion(.region(rect: rect, screen: screen))
        case .scroll:
            break
        }
    }

    private func beginScrollCaptureSession(
        localRect: NSRect,
        screenRect: NSRect,
        screen: NSScreen,
        completedIn view: NSView
    ) {
        isScrollSessionActive = true
        sessionScreen = screen
        sessionScreenRect = screenRect
        sessionTargetView = view as? SelectionView

        // 只保留选区所在屏的面板，其余关闭（避免多屏互相干扰）。
        if let index = selectionViews.firstIndex(where: { $0 === view }) {
            let keepPanel = panels[index]
            sessionActivePanel = keepPanel
            for panel in panels where panel !== keepPanel {
                panel.orderOut(nil)
            }
            panels = [keepPanel]
            selectionViews = [selectionViews[index]]
        }

        // 锁定选区、窗口点击穿透到下方页面（滚动由用户操作目标应用）。
        sessionActivePanel?.ignoresMouseEvents = true
        if let target = sessionTargetView {
            target.selectionLocked = true
            target.selectionInteractionEnabled = false
            target.needsDisplay = true
        }

        // 反馈浮层均 sharingType = .none，绝不被采集（复刻 LongScreenShot：
        // 状态/预览都画在被排除窗口内，不进帧）。
        let hint = ScrollCaptureHintWindow(text: L10n.scrollCaptureManualHint)
        hint.present(in: screenRect)
        sessionHintWindow = hint
        let preview = ScrollPreviewWindow()
        sessionPreviewWindow = preview

        // 抓帧几何与 CaptureEditorController 旧路径完全一致（同款换算）。
        let captureRect = CGRect(
            x: localRect.minX,
            y: screen.frame.maxY - localRect.maxY,
            width: localRect.width,
            height: localRect.height
        )
        var excludedWindowNumbers: [CGWindowID] = []
        if let panel = sessionActivePanel {
            excludedWindowNumbers.append(CGWindowID(panel.windowNumber))
        }
        if hint.windowNumber > 0 {
            excludedWindowNumbers.append(CGWindowID(hint.windowNumber))
        }

        let capturer = ScrollCapturer(
            rect: captureRect,
            screen: screen,
            excludingWindowNumbers: excludedWindowNumbers,
            preSnapshot: nil
        )
        capturer.onPreviewUpdated = { [weak self] image in
            guard let self, self.isScrollSessionActive else { return }
            self.sessionPreviewWindow?.updatePreview(image, anchorRect: screenRect, on: screen)
        }
        capturer.onStatusMessage = { [weak self] message, isError in
            guard let self, self.isScrollSessionActive, !message.isEmpty else { return }
            _ = isError
            self.sessionHintWindow?.update(text: message, in: screenRect)
        }
        sessionCapturer = capturer

        installSessionKeyMonitor()
        NSApp.deactivate()
        Task { await capturer.start() }
    }

    private func installSessionKeyMonitor() {
        removeGeneralMonitors()
        removeSessionKeyMonitor()
        // 任意键结束滚动（用户既定交互）；Esc 取消；右键取消。
        sessionKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return }
            if event.keyCode == 53 {
                self.cancelScrollSession()
            } else {
                self.finishScrollSession()
            }
        }
        sessionRightMonitor = NSEvent.addGlobalMonitorForEvents(matching: .rightMouseDown) { [weak self] _ in
            self?.cancelScrollSession()
        }
    }

    private func removeSessionKeyMonitor() {
        if let sessionKeyMonitor {
            NSEvent.removeMonitor(sessionKeyMonitor)
            self.sessionKeyMonitor = nil
        }
        if let sessionRightMonitor {
            NSEvent.removeMonitor(sessionRightMonitor)
            self.sessionRightMonitor = nil
        }
    }

    private func finishScrollSession() {
        guard isScrollSessionActive else { return }
        removeSessionKeyMonitor()
        let capturer = sessionCapturer
        sessionCapturer = nil
        guard let capturer else {
            endScrollSession(with: nil)
            return
        }
        capturer.stopAndStitch { [weak self] image in
            self?.endScrollSession(with: image)
        }
    }

    private func cancelScrollSession() {
        guard isScrollSessionActive else { return }
        removeSessionKeyMonitor()
        let capturer = sessionCapturer
        sessionCapturer = nil
        capturer?.onPreviewUpdated = nil
        capturer?.onStatusMessage = nil
        guard let capturer else {
            endScrollSession(with: nil)
            return
        }
        capturer.stopAndStitch { [weak self] _ in
            self?.endScrollSession(with: nil)
        }
    }

    /// 会话收尾：无论成功/取消都拆除浮层，成功则把完整拼接图交付调用方
    /// （由调用方决定"完成后直接进编辑器标注"）。
    private func endScrollSession(with image: NSImage?) {
        guard isScrollSessionActive else { return }
        isScrollSessionActive = false
        removeSessionKeyMonitor()
        sessionHintWindow?.dismiss()
        sessionHintWindow = nil
        sessionPreviewWindow?.dismiss()
        sessionPreviewWindow = nil
        sessionCapturer?.onPreviewUpdated = nil
        sessionCapturer?.onStatusMessage = nil
        sessionCapturer = nil
        sessionTargetView = nil
        sessionActivePanel = nil
        let screen = sessionScreen
        sessionScreen = nil
        tearDown()
        if let image, let screen {
            completion(.longResult(image: image, screen: screen))
        } else {
            completion(nil)
        }
    }

    private func removeGeneralMonitors() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
        if let escGlobalMonitor {
            NSEvent.removeMonitor(escGlobalMonitor)
            self.escGlobalMonitor = nil
        }
        if let rightMouseLocalMonitor {
            NSEvent.removeMonitor(rightMouseLocalMonitor)
            self.rightMouseLocalMonitor = nil
        }
        if let rightMouseGlobalMonitor {
            NSEvent.removeMonitor(rightMouseGlobalMonitor)
            self.rightMouseGlobalMonitor = nil
        }
    }

    private func tearDown() {
        removeGeneralMonitors()
        removeSessionKeyMonitor()
        sessionHintWindow?.dismiss()
        sessionHintWindow = nil
        sessionPreviewWindow?.dismiss()
        sessionPreviewWindow = nil
        sessionCapturer?.onPreviewUpdated = nil
        sessionCapturer?.onStatusMessage = nil
        sessionCapturer = nil
        sessionTargetView = nil
        sessionActivePanel = nil
        sessionScreen = nil
        isScrollSessionActive = false
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
        selectionViews.removeAll()
        isPresented = false
    }
}
