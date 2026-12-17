import AppKit

/// Lightweight non-activating toast surface used across the capture layer.
///
/// History: this file was a no-op shim ("Full toast UI will be copied together
/// with the overlay controller") while every call site already depended on
/// `ToastWindow.show/dismiss` for success/failure feedback — meaning all user
/// hints were silently dropped. This is the minimal viable implementation:
/// a single reused non-activating `NSPanel` with a HUD-style blurred container
/// that auto-dismisses after `duration`, never steals focus, and opts out of
/// being captured by its own screenshot pipeline via `sharingType = .readOnly`
/// + `captureExcludedWindowNumbers`.
///
/// Isolation model: `nonisolated` (matching the original shim) so all 47+
/// call sites compile unchanged regardless of their own actor context. State
/// is `nonisolated(unsafe)` and accessed only on the main thread (every caller
/// is main-thread, verified in the review); the excluded-window cache is
/// additionally lock-protected because `captureExcludedWindowNumbers` is read
/// from `ScreenCapturer`'s nonisolated capture path.
nonisolated enum ToastWindow {
    private nonisolated(unsafe) static var panel: NSPanel?
    private nonisolated(unsafe) static var dismissWorkItem: DispatchWorkItem?

    /// Window numbers toast panels expose so `ScreenCapturer` can exclude them
    /// from region/window captures (otherwise a toast shown during a capture
    /// would be baked into the frame). Returns `[]` when no panel is visible.
    /// Lock-protected: read off the main thread by the capture pipeline.
    private nonisolated(unsafe) static var excludedNumbersCache: [CGWindowID] = []
    private nonisolated static let cacheLock = NSLock()

    static var captureExcludedWindowNumbers: [CGWindowID] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return excludedNumbersCache
    }

    /// Hides and tears down the current toast immediately. Safe to call when
    /// nothing is shown (no-op). Cancels any pending auto-dismiss timer.
    static func dismiss() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        panel?.orderOut(nil)
        panel = nil
        cacheLock.lock()
        excludedNumbersCache = []
        cacheLock.unlock()
    }

    /// Shows a toast. A subsequent `show` replaces any toast currently on
    /// screen (single-toast policy) and restarts the dismiss timer. An empty
    /// message or non-positive duration is treated as `dismiss()`.
    static func show(
        message: String = "",
        on screen: NSScreen? = nil,
        centerAnchor: NSPoint? = nil,
        duration: TimeInterval = 2
    ) {
        // Replace any currently visible toast first.
        dismiss()

        guard !message.isEmpty, duration > 0 else { return }

        let targetScreen = screen
            ?? screenContaining(centerAnchor)
            ?? NSApp.keyWindow?.screen
            ?? NSScreen.main
        guard let targetScreen else { return }

        let p = makePanel(message: message)
        panel = p
        // EAS-seam-mask: toast 是应用自己的会话内状态浮层，绝不能进入任何
        // ScreenCaptureKit 采集（此前 .readOnly 会被长截图 SCStream 拼进帧，
        // 在每处接缝重复成"遮罩"）。captureExcludedWindowNumbers 缓存保留作双保险。
        p.sharingType = .none
        positionPanel(p, on: targetScreen, centerAnchor: centerAnchor)
        p.orderFrontRegardless()

        cacheLock.lock()
        excludedNumbersCache = [CGWindowID(p.windowNumber)]
        cacheLock.unlock()

        let workItem = DispatchWorkItem {
            ToastWindow.dismiss()
        }
        dismissWorkItem = workItem
        // Lower-bound the visible duration so extremely short toasts do not
        // flash a frame and vanish before the user registers them.
        DispatchQueue.main.asyncAfter(
            deadline: .now() + max(0.15, duration),
            execute: workItem
        )
    }

    // MARK: - Layout

    private static func makePanel(message: String) -> NSPanel {
        // Fixed width keeps layout predictable; long localized strings truncate.
        // Width-adaptive sizing can be added later without changing the API.
        let width = 320
        let height = 44
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isExcludedFromWindowsMenu = true
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.isMovable = false
        panel.isMovableByWindowBackground = false

        let container = AdaptiveChromeSurfaceView(style: .floating, cornerRadius: 16, borderWidth: 1)
        container.frame = NSRect(x: 0, y: 0, width: width, height: height)
        let icon = NSImageView(frame: NSRect(x: 14, y: 13, width: 18, height: 18))
        icon.image = NSImage(systemSymbolName: "bolt.fill", accessibilityDescription: nil)
        icon.contentTintColor = WarmPalette.accent
        container.addSubview(icon)

        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = WarmPalette.ink
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        label.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 38),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        panel.contentView = container
        return panel
    }

    private static func positionPanel(
        _ panel: NSPanel,
        on screen: NSScreen,
        centerAnchor: NSPoint?
    ) {
        let vf = screen.visibleFrame
        let size = panel.frame.size
        var origin: NSPoint
        if let centerAnchor {
            // centerAnchor is in the global screen coordinate space (same as
            // NSScreen.visibleFrame), produced by NSView.convertToScreen. It
            // identifies where the toast's center should sit.
            origin = NSPoint(
                x: centerAnchor.x - size.width / 2,
                y: centerAnchor.y - size.height / 2
            )
        } else {
            // Default: centered horizontally, near the bottom with a margin.
            origin = NSPoint(
                x: vf.midX - size.width / 2,
                y: vf.minY + 60
            )
        }
        // Clamp into the target screen's visible frame so edge toasts never
        // land off-screen or bleed onto a neighbour display.
        origin.x = max(vf.minX, min(origin.x, vf.maxX - size.width))
        origin.y = max(vf.minY, min(origin.y, vf.maxY - size.height))
        panel.setFrameOrigin(origin)
    }

    /// Returns the screen whose frame contains `anchor`, so a toast anchored
    /// to a selection on an auxiliary display lands on that display even when
    /// no explicit `screen` was passed.
    private static func screenContaining(_ anchor: NSPoint?) -> NSScreen? {
        guard let anchor else { return nil }
        return NSScreen.screens.first { $0.frame.contains(anchor) }
    }
}
