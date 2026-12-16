import AppKit
import os

/// Routes capture shortcuts and owns the screenshot overlay. Recording,
/// color picker, pin and merge will be added on top of this coordinator.
@MainActor
final class CaptureCoordinator {
    static let shared = CaptureCoordinator()
    private static let logger = Logger(subsystem: "com.easymactool", category: "CaptureCoordinator")

    private var overlayController: OverlayWindowController?
    private var editorController: CaptureEditorController?
    private var countdownActive = false

    /// P1-13: 任何捕获表面（截图遮罩/编辑器）激活时，拒绝弹出新的捕获表面。
    private var isAnyCaptureSurfaceActive: Bool {
        overlayController != nil || editorController != nil
    }

    /// 是否有任意捕获相关表面处于激活态（截图遮罩 / 编辑器 / 倒计时 / 录屏）。
    /// 供窗口拖拽吸附等全局鼠标交互做互斥，避免截图、录屏期间误触发吸附。
    static var isCaptureSurfaceActive: Bool { shared.hasActiveCaptureSurface }

    private var hasActiveCaptureSurface: Bool {
        isAnyCaptureSurfaceActive || countdownActive || RecordingController.shared.isActive
    }

    private init() {}

    func handle(_ action: CaptureHotkeyAction) {
        // 功能触发时按需请求权限（方案 D1）：采集类动作缺屏幕录制权限时
        // 不继续走采集（否则只会拿到黑帧/失败），而是请求权限并打开系统设置。
        if action.requiresScreenRecording,
           AccessibilityChecker.missingPermissions.contains(.screenRecording) {
            _ = AccessibilityChecker.request([.screenRecording])
            ToastWindow.show(message: "需要屏幕录制权限，已为你打开系统设置", duration: 3)
            return
        }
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
        case .presetArea:
            presentPresetAreaScreenshot()
        case .recording:
            presentRecording()
        case .stopRecording:
            RecordingController.shared.stop()
        }
    }

    func presentScreenshot() {
        guard !isAnyCaptureSurfaceActive else { return }
        let frontmost = NSWorkspace.shared.frontmostApplication
        let controller = OverlayWindowController(
            postCaptureAction: .edit,
            triggerContext: CaptureTriggerContext(source: .programmatic),
            // 与参考实现 startCapture 一致：总传 onRecordingSelection，使编辑器
            // 内「长截图」「录屏」按钮可用（isLiveScreenCaptureSession == true）。
            onRecordingSelection: { [weak self] rect, screen in
                self?.startRecordingAfterCountdown(rect: rect, screen: screen)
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
        guard !isAnyCaptureSurfaceActive, !countdownActive else { return }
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

    /// 固定尺寸预设区域截图：遮罩出现后立即在光标处放一个配置尺寸的选区，
    /// 只能整体拖动、单击/松开即完成（沿用普通截图 → 编辑器的完整链路）。
    private func presentPresetAreaScreenshot() {
        guard !isAnyCaptureSurfaceActive else { return }
        let capture = AppSettings.shared.captureSettings
        let size = NSSize(
            width: max(50, capture.presetAreaWidth),
            height: max(50, capture.presetAreaHeight)
        )
        let frontmost = NSWorkspace.shared.frontmostApplication
        let controller = OverlayWindowController(
            postCaptureAction: .edit,
            fixedSizeAreaSize: size,
            triggerContext: CaptureTriggerContext(source: .programmatic),
            onRecordingSelection: { [weak self] rect, screen in
                self?.startRecordingAfterCountdown(rect: rect, screen: screen)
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

    private func presentRecording() {
        guard !isAnyCaptureSurfaceActive, !RecordingController.shared.isActive else { return }
        let frontmost = NSWorkspace.shared.frontmostApplication
        let controller = OverlayWindowController(
            postCaptureAction: .record,
            triggerContext: CaptureTriggerContext(source: .programmatic),
            onRecordingSelection: { [weak self] rect, screen in
                self?.startRecordingAfterCountdown(rect: rect, screen: screen)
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

    // MARK: - Recording

    /// 触发录屏：按设置先显示倒计时，结束后再真正开始录制（Esc 可取消）。
    private func startRecordingAfterCountdown(rect: NSRect, screen: NSScreen) {
        let seconds = Defaults.recordingCountdownSeconds
        guard seconds > 0 else {
            RecordingController.shared.start(rect: rect, screen: screen)
            return
        }
        CountdownWindow.start(
            seconds: seconds,
            onFinish: {
                RecordingController.shared.start(rect: rect, screen: screen)
            },
            onCancel: {}
        )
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
        guard !isAnyCaptureSurfaceActive,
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
