import AppKit
import CoreGraphics
@preconcurrency import ScreenCaptureKit
import os

/// 长截图捕获器 —— LongScreenShot 引擎适配层。
///
/// 内部驱动 [LongCaptureService]（SCStream 连续采集 + NSEvent 滚轮先验 +
/// FrameMatcher 帧匹配 + 延迟合成 Canvas + 状态机启发式），把其回调映射为
/// 本软件既有的长截图接口：`onPreviewUpdated` / `start()` / `stopAndStitch`。
///
/// 相比旧的事件驱动 CGEventTap 方案：不再依赖辅助功能权限，位移由帧内容
/// 实测 + 滚动弱先验，支持尾部回溯与到底锁定，滚动停止后无持续高占用。
@MainActor
final class ScrollCapturer {
    nonisolated private static let logger = Logger(subsystem: "com.easymactool", category: "LongCapture")

    var onPreviewUpdated: ((NSImage) -> Void)?
    /// 引擎状态提示（已到底/正在生成长图…），isError 表示需要用户注意。
    var onStatusMessage: ((String, Bool) -> Void)?

    private let captureRect: CGRect      // Quartz 全局坐标（Y 向上，原点主屏左下；与 CGDisplayBounds 同系）
    private let screen: NSScreen
    private let excludedWindowNumbers: [CGWindowID]
    /// 编辑器已持有的同屏全屏图（与 captureRect 同一坐标系/同一时刻），作为引擎快照。
    private let preSnapshot: CGImage?
    private var service: LongCaptureService?
    /// 首帧快照的点→像素比，用于把最终 CGImage 换算回点尺寸。
    private var pixelScale: CGFloat = 1

    init(rect: CGRect, screen: NSScreen, excludingWindowNumbers: [CGWindowID] = [], preSnapshot: CGImage? = nil) {
        self.captureRect = rect
        self.screen = screen
        self.excludedWindowNumbers = excludingWindowNumbers
        self.preSnapshot = preSnapshot
    }

    // MARK: - 生命周期

    /// 建立 snapshot → 创建引擎并启动采集。
    ///
    /// EAS-failures-visible: 与 LongScreenShot 语义对齐 —— 首帧快照必须是"当刻
    /// 全屏"且与 SCStream 帧排除一致。preSnapshot（编辑器旧图）仅在与目标屏
    /// 尺寸对齐时才复用；任何不符（跨屏/旧时刻/比例异常）都丢弃并自抓一次新鲜
    /// 全屏。所有失败路径都通过 onStatusMessage 通知 UI，不再静默 return。
    func start() async {
        guard service == nil else { return }
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            notifyFailure("无法定位长截图目标屏幕")
            return
        }
        let displayBounds = CGDisplayBounds(displayID)

        // preSnapshot 是否可复用：尺寸必须与目标屏严格对齐（同屏幕同时刻）。
        var snapshotImage: CGImage?
        var scale = max(screen.backingScaleFactor, 1)
        if let preSnapshot, displayBounds.width > 0,
           abs(CGFloat(preSnapshot.width) / displayBounds.width - scale) < 0.05,
           abs(CGFloat(preSnapshot.height) / displayBounds.height - scale) < 0.05 {
            snapshotImage = preSnapshot
            scale = max(scale, CGFloat(preSnapshot.width) / displayBounds.width)
        }
        // 复用不可用 / 无 preSnapshot：自抓当刻全屏（排除 hint/控制窗），
        // 保证首帧与 SCStream 帧出自同一排除集合。
        if snapshotImage == nil {
            snapshotImage = await captureFullDisplay(displayID: displayID)
            if let snapshotImage, displayBounds.width > 0 {
                scale = max(scale, CGFloat(snapshotImage.width) / displayBounds.width)
            }
        }
        guard let snapshotImage else {
            notifyFailure("无法抓取目标屏幕画面：请检查屏幕录制权限后重试")
            return
        }
        pixelScale = scale

        let snapshot = ScreenSnapshot(screen: screen, displayID: displayID, image: snapshotImage)
        let svc = LongCaptureService(
            snapshot: snapshot,
            selection: Self.localSelection(captureRect: captureRect, displayID: displayID),
            excludedWindowIDs: Array(excludedWindowNumbers)
        )
        svc.onPreview = { [weak self] cgImage, _ in
            guard let self, let image = self.makeNSImage(from: cgImage) else { return }
            self.onPreviewUpdated?(image)
        }
        svc.onStatus = { [weak self] message, isError in
            self?.onStatusMessage?(message, isError)
        }
        service = svc
        svc.start()
        Self.logger.info("LongCaptureService started rect=\(NSStringFromRect(self.captureRect)) scale=\(scale)")
    }

    /// 抓取目标屏当刻全屏（与 SCStream 使用同一组排除窗口）。
    private func captureFullDisplay(displayID: CGDirectDisplayID) async -> CGImage? {
        do {
            let content = try await SCShareableContent.current
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                Self.logger.error("start failed: display not found")
                return nil
            }
            let excludedWindows = content.windows.filter { excludedWindowNumbers.contains($0.windowID) }
            let filter = SCContentFilter(display: display, excludingWindows: excludedWindows)
            let config = SCStreamConfiguration()
            let scale = max(screen.backingScaleFactor, 1)
            config.width = max(Int(ceil(display.frame.width * scale)), 1)
            config.height = max(Int(ceil(display.frame.height * scale)), 1)
            config.showsCursor = false
            config.capturesAudio = false
            config.captureResolution = .best
            let image = try? await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
            if image == nil {
                Self.logger.error("start failed: snapshot capture")
            }
            return image
        } catch {
            Self.logger.error("start failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// 失败路径统一出口：写日志 + 回调 UI（isError=true）。
    private func notifyFailure(_ message: String) {
        Self.logger.error("start failed: \(message, privacy: .public)")
        onStatusMessage?(message, true)
    }

    func stopAndStitch(completion: @escaping @MainActor @Sendable (NSImage?) -> Void) {
        guard let service else {
            Task { @MainActor in completion(nil) }
            return
        }
        let scale = pixelScale
        // 强持有 self 直到 finish 回调执行完（避免提前释放导致丢图）。
        service.finish { [self] result in
            let image: NSImage?
            switch result {
            case .success(let cg):
                image = NSImage(
                    cgImage: cg,
                    size: NSSize(width: CGFloat(cg.width) / scale, height: CGFloat(cg.height) / scale)
                )
            case .failure(let error):
                Self.logger.error("finish failed: \(error.localizedDescription, privacy: .public)")
                image = nil
            }
            Task { @MainActor in
                completion(image)
            }
        }
    }

    // MARK: - 图像与坐标辅助

    private func makeNSImage(from cgImage: CGImage) -> NSImage? {
        let scale = max(pixelScale, 1)
        return NSImage(
            cgImage: cgImage,
            size: NSSize(width: CGFloat(cgImage.width) / scale, height: CGFloat(cgImage.height) / scale)
        )
    }

    /// 把 Quartz 全局选区（Y 向上，与 CGDisplayBounds 同系）转成引擎需要的
    /// "相对该屏左下角"的局部矩形。与 ScreenCapturer.crop 的 localRect 转换
    /// 完全一致，保证引擎 crop / SCStream sourceRect 落在同一区域。
    private static func localSelection(captureRect: CGRect, displayID: CGDirectDisplayID) -> CGRect {
        let bounds = CGDisplayBounds(displayID)
        return CGRect(
            x: captureRect.minX - bounds.minX,
            y: captureRect.minY - bounds.minY,
            width: captureRect.width,
            height: captureRect.height
        )
    }
}
