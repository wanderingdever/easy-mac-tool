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
        let cgRect = CGRect(
            x: rect.minX,
            y: screen.frame.maxY - rect.maxY,
            width: rect.width,
            height: rect.height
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
                    self.completion(image.map { .image($0) })
                }
            } else {
                Task { @MainActor in
                    let image = await ScreenCapturer.captureRegion(rect: cgRect, screen: screen)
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
        panels.forEach { $0.orderOut(nil) }
        panels.removeAll()
        selectionViews.removeAll()
        isPresented = false
    }
}
