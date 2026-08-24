import AppKit

/// ChatGPT 式权限授权的可拖拽小浮窗：显示 EasyMacTool 应用图标，
/// 用户可把图标直接拖到系统设置（辅助功能/屏幕录制）的权限列表完成授权。
/// 点击浮窗外部或按 Esc 关闭。
final class PermissionDragPanel: NSPanel {
    private static var current: PermissionDragPanel?

    /// 缺权限时调用：打开系统设置后展示可拖拽的应用图标浮窗。
    /// 重复调用会先关闭旧浮窗再重建（单例防重入）。
    static func present() {
        if let current {
            current.closeImmediately()
        }
        let panel = PermissionDragPanel()
        Self.current = panel
        panel.showOnMouseScreen()
    }

    static func dismiss() {
        current?.closeImmediately()
    }

    // MARK: - 生命周期

    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var keyDownLocalMonitor: Any?
    private var keyDownGlobalMonitor: Any?
    private var didClose = false

    private init() {
        let side: CGFloat = 180
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: side, height: side + 30),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = false
        contentView = PermissionDragView(frame: contentLayoutRect)
        startOutsideClickMonitoring()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 显示在鼠标所在屏幕的右侧中部，避免遮挡居中的系统设置窗口。
    private func showOnMouseScreen() {
        let cursor = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        guard let screen else {
            closeImmediately()
            return
        }
        let visible = screen.visibleFrame
        let origin = NSPoint(
            x: visible.maxX - frame.width - 24,
            y: visible.midY - frame.height / 2
        )
        setFrameOrigin(origin)
        alphaValue = 0
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            self.animator().alphaValue = 1
        }
    }

    // MARK: - 关闭

    /// 点击外部 / Esc 统一关闭入口。
    private func closeFromUser() {
        guard !didClose else { return }
        didClose = true
        teardownMonitors()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            self.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self else { return }
            self.orderOut(nil)
            if PermissionDragPanel.current === self {
                PermissionDragPanel.current = nil
            }
        })
    }

    private func closeImmediately() {
        guard !didClose else { return }
        didClose = true
        teardownMonitors()
        orderOut(nil)
        if PermissionDragPanel.current === self {
            PermissionDragPanel.current = nil
        }
    }

    private func startOutsideClickMonitoring() {
        guard localMonitor == nil, globalMonitor == nil else { return }
        // 点击外部关闭。
        let mouseDownMask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mouseDownMask) { [weak self] event in
            self?.closeForOutsideClickIfNeeded(event)
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: mouseDownMask) { [weak self] event in
            self?.closeForOutsideClickIfNeeded(event)
        }
        // Esc 关闭（监听鼠标的 localMonitor 已占用，keyDown 需独立注册）。
        // P2: 仅当事件目标是本面板时才拦截——本面板 canBecomeKey=false，
        // 正常不会成为键盘事件目标；原先无差别吞掉全 app 的 Esc，会在
        // 用户于本 app 其他窗口（如设置页搜索框按 Esc 取消输入）时误关
        // 面板。面板在其他 app 前台时的 Esc 关闭由下方 globalKeyMonitor
        // 覆盖，点击外部关闭不受影响。
        let keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard event.window === self || event.windowNumber == self.windowNumber else {
                return event
            }
            if event.keyCode == 53 {
                self.closeFromUser()
                return nil
            }
            return event
        }
        let globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53 {
                self?.closeFromUser()
            }
        }
        // 用两个独立引用保存，避免覆盖 mouseDown 的 monitor。
        keyDownLocalMonitor = keyMonitor
        keyDownGlobalMonitor = globalKeyMonitor
    }

    private func closeForOutsideClickIfNeeded(_ event: NSEvent) {
        guard event.window !== self,
              event.windowNumber != windowNumber else { return }
        closeFromUser()
    }

    private func teardownMonitors() {
        if let m = localMonitor { NSEvent.removeMonitor(m); localMonitor = nil }
        if let m = globalMonitor { NSEvent.removeMonitor(m); globalMonitor = nil }
        if let m = keyDownLocalMonitor { NSEvent.removeMonitor(m); keyDownLocalMonitor = nil }
        if let m = keyDownGlobalMonitor { NSEvent.removeMonitor(m); keyDownGlobalMonitor = nil }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

// MARK: - 可拖拽内容视图

/// 显示应用图标 + 提示文字；按下拖动即把 EasyMacTool.app 的文件 URL
/// 写入拖拽 pasteboard，系统设置隐私面板接受后即可添加应用。
private final class PermissionDragView: NSView, NSDraggingSource {
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "拖到系统设置授权")
    private let hintLabel = NSTextField(labelWithString: "点击外部或按 Esc 关闭")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 16
        layer?.cornerCurve = .continuous
        layer?.backgroundColor = NSColor(white: 0.13, alpha: 0.92).cgColor
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        iconView.image = NSWorkspace.shared.icon(forFile: Bundle.main.bundleURL.path)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        titleLabel.alignment = .center
        titleLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        hintLabel.alignment = .center
        hintLabel.font = NSFont.systemFont(ofSize: 10)
        hintLabel.textColor = NSColor.white.withAlphaComponent(0.55)
        hintLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hintLabel)

        NSLayoutConstraint.activate([
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.topAnchor.constraint(equalTo: topAnchor, constant: 24),
            iconView.widthAnchor.constraint(equalToConstant: 56),
            iconView.heightAnchor.constraint(equalToConstant: 56),

            titleLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            titleLabel.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 14),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),

            hintLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            hintLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 6),
            hintLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            hintLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func mouseDown(with event: NSEvent) {
        beginAppDrag(with: event)
    }

    private func beginAppDrag(with event: NSEvent) {
        // 用 app 的 file URL 作为 pasteboard writer：系统设置隐私面板
        // （辅助功能/屏幕录制）接受 .app 文件 URL 拖拽并添加应用。
        let appURL = Bundle.main.bundleURL
        let draggingItem = NSDraggingItem(pasteboardWriter: appURL as NSURL)
        if let icon = NSWorkspace.shared.icon(forFile: appURL.path).copy() as? NSImage {
            let location = convert(event.locationInWindow, from: nil)
            let iconRect = NSRect(
                x: location.x - 28,
                y: location.y - 28,
                width: 56,
                height: 56
            )
            draggingItem.setDraggingFrame(iconRect, contents: icon)
        }
        let session = beginDraggingSession(with: [draggingItem], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}
