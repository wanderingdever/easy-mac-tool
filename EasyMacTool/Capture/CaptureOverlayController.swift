import AppKit

enum CaptureOverlayMode {
    case screenshot
    case recording
    case scroll
}

enum CaptureOverlayResult {
    case image(NSImage)
    case region(rect: NSRect, screen: NSScreen)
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
        case .recording, .scroll:
            completion(.region(rect: rect, screen: screen))
        }
    }

    private func tearDown() {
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
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
        selectionViews.removeAll()
        isPresented = false
    }
}
