import AppKit
import os

/// Routes capture shortcuts and owns the screenshot overlay. Recording,
/// color picker, pin and merge will be added on top of this coordinator.
@MainActor
final class CaptureCoordinator {
    static let shared = CaptureCoordinator()
    private static let logger = Logger(subsystem: "com.easymactool", category: "CaptureCoordinator")

    private var overlayController: OverlayWindowController?
    private var regionOverlayController: CaptureOverlayController?
    private var editorController: CaptureEditorController?
    private var countdownActive = false

    private init() {}

    func handle(_ action: CaptureHotkeyAction) {
        switch action {
        case .screenshot:
            presentScreenshot()
        case .countdownScreenshot:
            handleCountdownTrigger()
        case .colorPicker:
            ColorPickerRunner.shared.run()
        case .pinClipboardImage:
            pinClipboardImage()
        case .mergeImages:
            presentImageMerge()
        case .longScreenshot:
            presentLongScreenshot()
        case .recording:
            presentRecording()
        case .stopRecording:
            RecordingController.shared.stop()
        }
    }

    func presentScreenshot() {
        guard overlayController == nil else { return }
        let frontmost = NSWorkspace.shared.frontmostApplication
        let controller = OverlayWindowController(
            postCaptureAction: .edit,
            triggerContext: CaptureTriggerContext(source: .programmatic),
            // 与参考实现 startCapture 一致：总传 onRecordingSelection，使编辑器
            // 内「长截图」「录屏」按钮可用（isLiveScreenCaptureSession == true）。
            onRecordingSelection: { rect, screen in
                RecordingController.shared.start(rect: rect, screen: screen)
            },
            onRequestFocusReturn: {
                frontmost?.activate(options: [])
            },
            onComplete: { [weak self] image in
                guard let self else { return }
                self.overlayController = nil
                if let image {
                    Self.copyImageToClipboard(image)
                }
            }
        )
        overlayController = controller
        controller.activate()
    }

    /// 倒计时截图：先显示大数字倒计时，自然结束后启动普通截图遮罩。
    /// 用独立 guard 避免与 presentScreenshot 的 overlayController 守卫耦合；
    /// onFinish 复用 presentScreenshot() 的完整截图流程。
    private func handleCountdownTrigger() {
        guard overlayController == nil, !countdownActive else { return }
        countdownActive = true
        CountdownWindow.start(
            seconds: AppSettings.shared.captureSettings.countdownSeconds,
            onFinish: { [weak self] in
                guard let self else { return }
                self.countdownActive = false
                self.presentScreenshot()
            },
            onCancel: { [weak self] in
                self?.countdownActive = false
            }
        )
    }

    private func presentRecording() {
        guard overlayController == nil, !RecordingController.shared.isActive else { return }
        let frontmost = NSWorkspace.shared.frontmostApplication
        let controller = OverlayWindowController(
            postCaptureAction: .record,
            triggerContext: CaptureTriggerContext(source: .programmatic),
            onRecordingSelection: { rect, screen in
                RecordingController.shared.start(rect: rect, screen: screen)
            },
            onRequestFocusReturn: {
                frontmost?.activate(options: [])
            },
            onComplete: { [weak self] _ in
                self?.overlayController = nil
            }
        )
        overlayController = controller
        controller.activate()
    }

    private func presentLongScreenshot() {
        guard regionOverlayController == nil, editorController == nil else { return }
        let frontmost = NSWorkspace.shared.frontmostApplication
        regionOverlayController = CaptureOverlayController(mode: .scroll) { [weak self] result in
            guard let self else { return }
            self.regionOverlayController = nil
            if case .region(let rect, let screen)? = result {
                // 打开选区上的实时编辑器并自动进入与工具栏一致的
                // 长截图流程（模式菜单 → 提示条/任意键停止 → 裁剪 → 结果可见）。
                self.editorController = CaptureEditorController(
                    rect: rect,
                    screen: screen,
                    autoStartScrollCapture: true
                ) { [weak self] image in
                    guard let self else { return }
                    self.editorController = nil
                    if let image {
                        Self.copyImageToClipboard(image)
                    }
                    frontmost?.activate(options: [])
                }
            } else {
                frontmost?.activate(options: [])
            }
        }
        regionOverlayController?.present()
    }

    private static func copyImageToClipboard(_ image: NSImage) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects([image])
    }

    private func pinClipboardImage() {
        _ = PinLauncher.pinClipboardImageIfAvailable()
    }

    private func presentImageMerge() {
        let frontmost = NSWorkspace.shared.frontmostApplication
        ImageMergeLauncher.shared.onContinueEditing = { [weak self] image in
            self?.openEditor(image: image, frontmost: frontmost)
        }
        ImageMergeLauncher.shared.openFromShortcutSources()
    }

    private func openEditor(image: NSImage, frontmost: NSRunningApplication?) {
        editorController = CaptureEditorController(image: image) { [weak self] finalImage in
            guard let self else { return }
            self.editorController = nil
            if let finalImage {
                Self.copyImageToClipboard(finalImage)
            }
            frontmost?.activate(options: [])
        }
    }

    func openEditorFromPin(image: NSImage, completion: @escaping () -> Void = {}) {
        // 与参考实现一致：钉图编辑走 OverlayWindowController 的 preset 流程——
        // 先回到截图选区遮罩状态（所有屏幕进入选区），再自动进入编辑器编辑该图。
        guard overlayController == nil,
              editorController == nil,
              !RecordingController.shared.isActive
        else { return }
        Self.logger.info("[PinEdit] openEditorFromPin called, image=\(String(describing: image.size))")
        let frontmost = NSWorkspace.shared.frontmostApplication
        let controller = OverlayWindowController(
            presetImage: image,
            presetSource: .pin,
            keepsEditorAcrossSpaces: Defaults.pinAcrossSpaces,
            onRequestFocusReturn: { frontmost?.activate(options: []) },
            onSuspend: nil,
            onComplete: { [weak self] finalImage in
                guard let self else { return }
                self.overlayController = nil
                if let finalImage {
                    Self.copyImageToClipboard(finalImage)
                }
                completion()
            }
        )
        overlayController = controller
        controller.activate()
        Self.logger.info("[PinEdit] overlayController activated, isOverlayPresented=\(controller.isOverlayPresented)")
    }
}
