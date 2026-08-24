import AppKit
import Foundation
import os

/// Owns the ported `RecordingEngine` and turns its completion into a saved
/// file in the user's configured recording directory.
@MainActor
final class RecordingController {
    static let shared = RecordingController()
    private static let logger = Logger(subsystem: "com.easymactool", category: "RecordingController")

    private let engine = RecordingEngine()
    private var isRecording = false
    private var isPaused = false
    private var hud: RecordingHUDPanel?

    private init() {}

    var isActive: Bool { isRecording }

    /// P1-21(1): 清理上次会话遗留的临时录制文件（进程被强杀/崩溃时
    /// moveItem 前的 tmp 残留）。启动时调用一次。
    static func purgeOrphanedTemporaryRecordings() {
        let tmp = FileManager.default.temporaryDirectory
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: tmp,
            includingPropertiesForKeys: nil
        ) else { return }
        for url in entries where url.lastPathComponent.hasPrefix("EasyMacTool-recording-") {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func start(rect: NSRect, screen: NSScreen) {
        guard !isRecording else {
            // P2: 原静默 return——重复触发录屏入口时无任何反馈。录屏中
            // 不弹 toast（会被录进画面），以提示音 + 日志告知。
            Self.logger.warning("start ignored: recording already active")
            NSSound.beep()
            return
        }
        isRecording = true
        isPaused = false

        if AppSettings.shared.captureSettings.showRecordingHUD {
            let hud = RecordingHUDPanel(
                onPauseToggle: { [weak self] in self?.togglePause() },
                onCancel: { [weak self] in self?.cancel() },
                onStop: { [weak self] in self?.stop() }
            )
            hud.show(on: screen)
            self.hud = hud
        }

        // 从通用设置读取音频选项（系统音频 / 麦克风 / 输入设备），
        // 否则 engine 始终按 .none 录制、设置里的开关不生效。
        let audioOptions = RecordingAudioOptions(
            systemAudio: Defaults.recordingSystemAudioEnabled,
            microphone: Defaults.recordingMicrophoneEnabled,
            microphoneDeviceUID: Defaults.recordingMicrophoneDeviceUID
        )

        engine.onProgress = { [weak self] seconds in
            Task { @MainActor [weak self] in
                self?.hud?.update(elapsedSeconds: seconds)
            }
        }
        engine.onCompletion = { [weak self] url, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isRecording = false
                self.isPaused = false
                self.hud?.dismiss()
                self.hud = nil
                if let url {
                    self.finalizeRecording(at: url)
                } else {
                    NSSound.beep()
                }
            }
        }
        // 订阅音频失败回调（此前无人订阅，麦克风权限被拒/设备拔出/系统音频
        // 配置失败时用户零感知，成片全程无声）。回调来自后台录音线程，
        // 派发主线程弹 toast（P0-7）。
        engine.onMicrophoneCaptureFailed = {
            Task { @MainActor in
                ToastWindow.show(message: "麦克风不可用，本次录制无声音", duration: 3)
            }
        }
        engine.onSystemAudioConfigurationFailed = { _ in
            Task { @MainActor in
                ToastWindow.show(message: "系统音频不可用，本次录制无声音", duration: 3)
            }
        }
        // HUD 面板需排除入镜：录制区域覆盖屏幕顶部中央时 HUD 会被录进
        // 视频（P0-6）。
        var excludedWindowNumbers: [CGWindowID] = []
        if let hud, hud.windowNumber > 0 {
            excludedWindowNumbers = [CGWindowID(hud.windowNumber)]
        }
        engine.startRecording(
            rect: rect,
            screen: screen,
            excludeWindowNumbers: excludedWindowNumbers,
            audioOptions: audioOptions
        )
    }

    func stop() {
        engine.stopRecording()
    }

    func cancel() {
        engine.cancelRecording()
    }

    private func togglePause() {
        if isPaused {
            engine.resumeRecording()
            isPaused = false
        } else {
            engine.pauseRecording()
            isPaused = true
        }
        hud?.setPaused(isPaused)
    }

    /// 按通用设置的「录制保存格式」处理录制结果：
    /// - 手动选择：弹保存面板；取消则丢弃临时文件
    /// - MP4：自动保存到录制目录
    /// - GIF：本地 engine 导出为 MP4（未接入 GIFEncoder），回退 MP4 并记录日志
    private func finalizeRecording(at sourceURL: URL) {
        switch Defaults.recordingSavePreference {
        case .manual:
            presentSavePanel(for: sourceURL)
        case .gif, .mp4:
            saveToConfiguredDirectory(sourceURL, requestedGIF: Defaults.recordingSavePreference == .gif)
        }
    }

    private func saveToConfiguredDirectory(_ sourceURL: URL, requestedGIF: Bool) {
        let directory = Defaults.recordingSaveDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = "录制 \(formatter.string(from: Date())).mp4"
        let destination = directory.appendingPathComponent(name)

        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: sourceURL, to: destination)
            if requestedGIF {
                // GIF 导出管线（RecordingExporter.exportGIF）尚未接线，静默
                // 落盘 MP4 属功能违约。短期方案：明确 toast 告知用户"GIF 暂
                // 不可用，已存 MP4"，完整 GIF 实装作为独立后续任务（P0-5）。
                Self.logger.info("GIF 导出暂不可用，已保存为 MP4: \(destination.path, privacy: .public)")
                ToastWindow.show(message: "GIF 导出暂不可用，已保存为 MP4", duration: 3)
            }
            if Defaults.autoRevealSavedFiles {
                NSWorkspace.shared.activateFileViewerSelecting([destination])
            }
        } catch {
            // P1-21(1): 落盘失败时清理临时录制文件（原残留 tmp 直至重启）。
            try? FileManager.default.removeItem(at: sourceURL)
            NSSound.beep()
        }
    }

    private func presentSavePanel(for sourceURL: URL) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let defaultName = "录制 \(formatter.string(from: Date())).mp4"

        let panel = NSSavePanel()
        panel.nameFieldStringValue = defaultName
        panel.directoryURL = Defaults.recordingSaveDirectory
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            guard let self else { return }
            if response == .OK, let url = panel.url {
                try? FileManager.default.removeItem(at: url)
                do {
                    try FileManager.default.moveItem(at: sourceURL, to: url)
                    if Defaults.autoRevealSavedFiles {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                } catch {
                    // P1-21(1): 保存失败时清理临时录制文件（原残留 tmp 直至重启）。
                    try? FileManager.default.removeItem(at: sourceURL)
                    NSSound.beep()
                }
            } else {
                // 用户取消：清理临时录制文件。
                try? FileManager.default.removeItem(at: sourceURL)
            }
        }
    }
}
