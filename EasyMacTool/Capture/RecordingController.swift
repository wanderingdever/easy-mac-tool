import AppKit
import Foundation
import os
import UniformTypeIdentifiers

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

    func start(rect: NSRect, screen: NSScreen) {
        guard !isRecording else {
            // P2: 原静默 return——重复触发录屏入口时无任何反馈。录屏中
            // 不弹 toast（会被录进画面），以提示音 + 日志告知。
            Self.logger.warning("start ignored: recording already active")
            NSSound.beep()
            return
        }
        // 功能触发时按需请求权限（方案 D1）：录屏需要屏幕录制；开启了
        // 「录制麦克风」还需要麦克风（麦克风不参与启动时的基线检查）。
        var needed: [AccessibilityChecker.PermissionKind] = []
        if !AccessibilityChecker.isScreenRecordingTrusted { needed.append(.screenRecording) }
        if Defaults.recordingMicrophoneEnabled, !AccessibilityChecker.isMicrophoneTrusted {
            needed.append(.microphone)
        }
        guard needed.isEmpty else {
            _ = AccessibilityChecker.request(needed)
            ToastWindow.show(message: "录屏需要授权：\(needed.map(\.displayName).joined(separator: "、"))", duration: 3)
            return
        }
        isRecording = true
        HotkeyManager.shared.syncRouteMirror()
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
                HotkeyManager.shared.syncRouteMirror()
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

    private func finalizeRecording(at sourceURL: URL) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let baseName = "录制 \(formatter.string(from: Date()))"
        let directory = Defaults.recordingSaveDirectory
        let destination = directory.appendingPathComponent("\(baseName).mp4")

        switch Defaults.recordingSavePreference {
        case .manual:
            presentSavePanel(for: sourceURL, suggestedDestination: destination, discardOnCancel: true)
        case .mp4:
            saveMP4(sourceURL, to: destination)
        case .gif:
            Task {
                do {
                    let saved = try await RecordingExporter.exportGIF(
                        from: sourceURL, to: directory.appendingPathComponent("\(baseName).gif")
                    )
                    SaveDestination.removeSource(sourceURL, afterSavingTo: saved)
                    revealIfNeeded(saved)
                } catch {
                    Self.logger.error("GIF 导出失败，回退 MP4: \(error.localizedDescription, privacy: .public)")
                    ToastWindow.show(message: L10n.recordingGIFExportFailed, duration: 3)
                    saveMP4(sourceURL, to: destination)
                }
            }
        }
    }

    private func saveMP4(_ sourceURL: URL, to destination: URL, replacing: Bool = false) {
        Task {
            do {
                let saved = try await Task.detached(priority: .userInitiated) {
                    try SaveDestination.save(to: destination, replacing: replacing) { staged in
                        try FileManager.default.copyItem(at: sourceURL, to: staged)
                    }
                }.value
                SaveDestination.removeSource(sourceURL, afterSavingTo: saved)
                revealIfNeeded(saved)
            } catch {
                presentSaveFailure(error, sourceURL: sourceURL, destination: destination)
            }
        }
    }

    private func revealIfNeeded(_ url: URL) {
        if Defaults.autoRevealSavedFiles {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    private func presentSaveFailure(_ error: Error, sourceURL: URL, destination: URL) {
        NSApp.activate()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "录屏保存失败"
        alert.informativeText = "\(error.localizedDescription)\n\n原始录屏已保留在：\n\(sourceURL.path)"
        alert.addButton(withTitle: "重新选择保存位置")
        alert.addButton(withTitle: "在 Finder 中显示")
        alert.addButton(withTitle: "关闭")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            presentSavePanel(for: sourceURL, suggestedDestination: destination, discardOnCancel: false)
        case .alertSecondButtonReturn:
            NSWorkspace.shared.activateFileViewerSelecting([sourceURL])
        default:
            break
        }
    }

    private func presentSavePanel(for sourceURL: URL, suggestedDestination: URL, discardOnCancel: Bool) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedDestination.lastPathComponent
        panel.directoryURL = suggestedDestination.deletingLastPathComponent()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.canCreateDirectories = true
        panel.begin { [weak self] response in
            if response == .OK, let url = panel.url {
                self?.saveMP4(sourceURL, to: url, replacing: true)
            } else if discardOnCancel {
                try? FileManager.default.removeItem(at: sourceURL)
            }
        }
    }
}
