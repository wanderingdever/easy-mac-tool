import AppKit
import ApplicationServices
import CoreGraphics
@preconcurrency import ScreenCaptureKit
import os

/// 长截图捕获器 —— 事件驱动抓帧方案。
///
/// 不再持续录屏：用 CGEventTap（.defaultTap，AX 权限）监听全局
/// `scrollWheel`（滚轮/触控板）与 `leftMouseDragged`（滚动条拖动）事件，
/// 滚动发生且位于选区时置"待抓帧"标志；后台 `captureLoop`（80ms 周期）
/// 检测到标志后用 `SCScreenshotManager` 抓取选区单帧，做**像素位移检测**
/// 并拼接进累积位图。不滚动 → 不抓帧 → 零持续资源占用。
///
/// 位移以抓帧内容实测为准（帧间像素匹配），不依赖滚动事件 delta；
/// 回滚/动画中间帧无可靠匹配时跳过（宁缺毋滥），stitched 单向单调。
///
/// sticky header（固定顶栏）通过像素冻结检测（帧间同位置顶部行相同）识别，
/// 位移检测与拼接都从 header 之下开始，避免顶栏重复拼接。
///
/// 对外接口：init(rect:screen:excludingWindowNumbers:) / onPreviewUpdated /
/// start() / stopAndStitch(completion:)。项目默认 MainActor 隔离，事件回调
/// 与帧处理在后台执行，类必须显式 nonisolated。
nonisolated final class ScrollCapturer: NSObject, @unchecked Sendable {
    nonisolated private static let logger = Logger(subsystem: "com.easymactool", category: "ScrollCapturer")

    var onPreviewUpdated: ((NSImage) -> Void)?
    /// 事件 tap 创建失败（缺辅助功能权限）时回调一次，用于 UI 提示。
    /// 回退为定时器轮询抓帧，期间用户授权后自动恢复事件驱动。
    var onAccessibilityUnavailable: (() -> Void)?

    private let captureRect: CGRect
    private let screen: NSScreen
    private let excludedWindowNumbers: [CGWindowID]

    // MARK: 拼接状态（仅 frameQueue 访问）

    private var stitched: BitmapData?
    private var stitchedHeight = 0
    private var previewBitmap: BitmapData?
    private var previewHeight = 0
    /// 预览位图对累积位图的行采样步长（1/N 行），减小预览生成开销。
    private let previewStride = 2
    /// 预览位图字节熔断上限（800MB）。超过后停止 preview 增长，stitched 仍继续累积完整图。
    /// 参考 MEMORY_ANALYSIS_REPORT_2026-08-24.md：3000×60000×4 ≈ 720MB，800MB 留余量。
    private let previewByteCap = 800 * 1024 * 1024
    /// 预览是否已达字节熔断上限。置 true 后 appendPreview 直接返回，不再 grow/写入。
    private var previewCapped = false
    private var pointWidth: CGFloat = 0
    private var pixelScale: CGFloat = 2
    private var frameWidth = 0
    private var frameHeight = 0
    private var hasFrame = false

    // 上一帧缓存（位移检测 + sticky header 检测）
    /// 上一帧顶部区域 [topStart .. topStart+maxShift+verify) 的拷贝（RGBA）。
    /// 滚动 D 行后 current[x] == previous[D+x]，位移检测用 previous 顶部区域
    /// 匹配 current 顶部；新内容在 current 底部。
    private var prevTop: [UInt8] = []
    private var prevTopRows = 0

    // sticky header
    private var stickyHeaderPx = 0
    private var stickySamples: [Int] = []
    private var stickyCommitted = false

    private var lastPreviewTime: TimeInterval = 0

    // 检测参数
    private let captureInterval: TimeInterval = 0.08  // captureLoop tick 间隔（秒），滚动时最高 ~12.5fps
    private let maxShift = 600      // 帧间位移上限（px）：事件驱动帧间隔大，需覆盖快速/惯性滚动
    private let verifyRows = 48     // 位移检测比较行数：加大验证窗口显著降低自相似误匹配
    private let minNewRows = 8      // 最少新内容行
    private let diffThreshold = 10  // 匹配阈值（平均 RGB diff）
    private let maxCaptureRetry = 1 // 匹配失败（可能动画中间帧）后最多重试次数

    // MARK: 事件监听与抓帧（事件驱动）

    /// 事件 tap 与 captureLoop / frameQueue 之间共享的"待抓帧"标志。
    private let eventLock = NSLock()
    private var pendingCapture = false
    private var retryCount = 0
    /// 事件 tap 不可用时的轮询回退模式：每个周期强制抓一帧，
    /// 静止帧由 isStaticFrame / 去重逻辑自然丢弃。
    private var pollFallback = false
    private var lastTapRetryUptime: TimeInterval = 0

    private nonisolated(unsafe) var eventTap: CFMachPort?
    private nonisolated(unsafe) var tapRunLoop: CFRunLoop?
    private nonisolated(unsafe) var tapThread: Thread?
    private nonisolated(unsafe) var captureTask: Task<Void, Never>?
    /// 复用首帧获取的 SCShareableContent，避免每帧重新枚举窗口。
    private nonisolated(unsafe) var cachedContent: SCShareableContent?

    private let activeLock = NSLock()
    private var isActive = false

    /// tap 回调经静态弱引用访问 capturer，避免 userInfo 野指针。
    private static nonisolated(unsafe) weak var activeCapturer: ScrollCapturer?

    /// 帧处理与 finalize 串行执行，避免并发访问拼接状态。
    private let frameQueue = DispatchQueue(label: "EasyMacTool.scroll-frames", qos: .userInitiated)

    init(rect: CGRect, screen: NSScreen, excludingWindowNumbers: [CGWindowID] = []) {
        self.captureRect = rect
        self.screen = screen
        self.excludedWindowNumbers = excludingWindowNumbers
        super.init()
    }

    // MARK: - 生命周期

    /// 异步启动：事件 tap + 首帧 + captureLoop。
    func start() async {
        activeLock.withLock { isActive = true }
        Self.activeCapturer = self
        startEventTap()
        // 首帧：初始化累积位图 + 预览
        await captureFrame()
        if eventTap == nil {
            // 无辅助功能权限：tap 创建失败，无法感知滚动事件。
            // 回退为轮询抓帧保证功能可用；提示用户授权，授权后自动恢复事件驱动。
            Self.logger.error("event tap unavailable — falling back to timer polling")
            eventLock.withLock { pollFallback = true }
            Self.promptAccessibilityPermission()
            onAccessibilityUnavailable?()
        }
        startCaptureLoop()
    }

    func stopAndStitch(completion: @escaping @MainActor @Sendable (NSImage?) -> Void) {
        activeLock.withLock { isActive = false }
        Self.activeCapturer = nil
        stopEventTap()
        captureTask?.cancel()
        captureTask = nil
        cachedContent = nil
        // 必须强持有 self：EditWindowController 在 stopScrollCapture 返回后
        // 会释放其对 capturer 的引用；若此处用 weak，capturer 会在 finalize
        // 闭包执行前 deinit，导致 finalizeImage 返回 nil（"结束无长图"）。
        // 闭包 → capturer → frameQueue 无循环引用。
        frameQueue.async { [self] in
            let image = self.finalizeImage()
            Task { @MainActor in
                completion(image)
            }
        }
    }

    deinit {
        stopEventTap()
        captureTask?.cancel()
        cachedContent = nil
    }

    // MARK: - 事件监听

    @discardableResult
    private func startEventTap() -> Bool {
        guard eventTap == nil else { return true }
        let mask = CGEventMask(1 << CGEventType.scrollWheel.rawValue)
            | CGEventMask(1 << CGEventType.leftMouseDragged.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, _, event, _ in
                ScrollCapturer.activeCapturer?.handleEvent(event: event)
                return Unmanaged.passUnretained(event)
            },
            userInfo: nil
        ) else {
            Self.logger.error("event tap create failed — needs Accessibility permission")
            return false
        }
        eventTap = tap
        // tap 通过局部捕获传入线程（旧写法在闭包里再读 self?.eventTap，
        // 与 stop 路径存在竞态）。
        let thread = Thread { [weak self, tap] in
            let runLoop = CFRunLoopGetCurrent()
            self?.tapRunLoop = runLoop
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(runLoop, source, .commonModes)
            CFRunLoopRun()
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
        }
        thread.name = "EasyMacTool.scroll-event-tap"
        tapThread = thread
        thread.start()
        return true
    }

    static func promptAccessibilityPermission() {
        // kAXTrustedCheckOptionPrompt 是全局 var，Swift 6 并发检查下不可直接
        // 引用；用字面量 key 与 AccessibilityChecker.request 保持一致。
        let options: CFDictionary = [
            "AXTrustedCheckOptionPrompt" as CFString: kCFBooleanTrue
        ] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private func stopEventTap() {
        if let runLoop = tapRunLoop {
            CFRunLoopStop(runLoop)
            tapRunLoop = nil
        }
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            eventTap = nil
        }
        tapThread = nil
    }

    /// tap 线程回调：观察滚轮/滚动条拖动事件，命中选区则置"待抓帧"标志。
    private func handleEvent(event: CGEvent) {
        guard activeLock.withLock({ isActive }) else { return }
        let location = event.location
        let shouldCapture: Bool
        switch event.type {
        case .scrollWheel:
            shouldCapture = selectionContainsQuartz(location)
        case .leftMouseDragged:
            shouldCapture = scrollbarRegionContainsQuartz(location)
        default:
            shouldCapture = false
        }
        if shouldCapture {
            eventLock.withLock { pendingCapture = true }
        }
    }

    /// 选区在全局 Quartz 坐标（主屏左上原点、Y 向下，即 CGEvent.location 空间）中的矩形。
    /// captureRect 是 AppKit 全局坐标（主屏左下原点、Y 向上）；X 两空间同向，
    /// Y 必须绕【主屏】高度翻转。旧实现用目标屏自身 frame.maxY 做翻转，在副屏位于
    /// 主屏上/下方的排布下会整体偏移一个屏高，导致事件永远命中不了选区。
    private func selectionQuartzRect() -> CGRect? {
        guard let primaryScreen = NSScreen.screens.first else { return nil }
        let primaryHeight = primaryScreen.frame.height
        return CGRect(
            x: captureRect.minX,
            y: primaryHeight - captureRect.maxY,
            width: captureRect.width,
            height: captureRect.height
        )
    }

    private func selectionContainsQuartz(_ point: CGPoint) -> Bool {
        guard let rect = selectionQuartzRect() else { return false }
        return rect.insetBy(dx: -40, dy: -40).contains(point)
    }

    /// 选区右缘滚动条拖动区（x ∈ [maxX-24, maxX]，y 全选区 + 缓冲）。
    private func scrollbarRegionContainsQuartz(_ point: CGPoint) -> Bool {
        guard let rect = selectionQuartzRect() else { return false }
        let bar = CGRect(x: rect.maxX - 24, y: rect.minY - 20, width: 24, height: rect.height + 40)
        return bar.contains(point)
    }

    // MARK: - 抓帧（captureLoop）

    private func startCaptureLoop() {
        guard captureTask == nil else { return }
        captureTask = Task.detached(priority: .userInitiated) { [self] in
            while !Task.isCancelled {
                // 回退模式下每个周期都要求抓帧；同时节流重试创建事件 tap，
                // 用户中途授权后自动切回事件驱动（滚动不到时不产生重复帧）。
                var sleepInterval = captureInterval
                if eventLock.withLock({ pollFallback }) {
                    reattemptTapCreationIfFallback()
                    eventLock.withLock {
                        pendingCapture = true
                        pollFallback = (eventTap == nil)
                        if !pollFallback { pendingCapture = false }
                        sleepInterval = 0.15
                    }
                }
                let shouldCapture = eventLock.withLock { () -> Bool in
                    guard pendingCapture else { return false }
                    pendingCapture = false
                    return true
                }
                if shouldCapture {
                    await self.captureFrame()
                }
                try? await Task.sleep(nanoseconds: UInt64(sleepInterval * 1_000_000_000))
            }
        }
    }

    /// 回退模式期间每 2s 重试一次 tap 创建；成功即退出回退。
    /// （start() 已确认过失败，此处只需轻量重试。）
    private func reattemptTapCreationIfFallback() {
        let now = ProcessInfo.processInfo.systemUptime
        eventLock.withLock {
            guard now - lastTapRetryUptime >= 2.0 else { return }
            lastTapRetryUptime = now
        }
        _ = startEventTap()
    }

    /// 抓取选区单帧（排除 hint 窗）→ 帧处理。处理结果决定是否重试。
    private func captureFrame() async {
        guard activeLock.withLock({ isActive }) else { return }
        do {
            let content: SCShareableContent
            if let cachedContent {
                content = cachedContent
            } else {
                content = try await SCShareableContent.current
                cachedContent = content
            }
            guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                  let display = content.displays.first(where: { $0.displayID == displayID }) else {
                Self.logger.error("display not found in shareable content")
                return
            }

            let excluded = excludedWindowNumbers.compactMap { id in
                content.windows.first(where: { $0.windowID == id })
            }
            let filter = SCContentFilter(display: display, excludingWindows: excluded)

            let scale = max(screen.backingScaleFactor, 1)
            let displayBounds = CGDisplayBounds(display.displayID)
            let localRect = CGRect(
                x: captureRect.origin.x - displayBounds.origin.x,
                y: captureRect.origin.y - displayBounds.origin.y,
                width: captureRect.width,
                height: captureRect.height
            )

            let config = SCStreamConfiguration()
            config.sourceRect = localRect
            config.width = max(Int(ceil(captureRect.width * scale)), 1)
            config.height = max(Int(ceil(captureRect.height * scale)), 1)
            config.showsCursor = false
            config.capturesAudio = false
            if #available(macOS 14.0, *) {
                config.colorSpaceName = CGColorSpace.sRGB
            }

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            frameQueue.async { [weak self] in
                guard let self else { return }
                let consumed = self.handleFrame(cgImage: image)
                self.eventLock.withLock {
                    if consumed {
                        self.retryCount = 0
                    } else if self.retryCount < self.maxCaptureRetry {
                        self.retryCount += 1
                        self.pendingCapture = true  // 可能为动画中间帧，下个 tick 重试一次
                    } else {
                        self.retryCount = 0
                    }
                }
            }
        } catch {
            Self.logger.error("capture failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - 帧处理（frameQueue 串行）

    /// CGImage → RGBA（R,G,B,A, premultipliedLast, 大端）字节帧。
    private struct RGBAFrame {
        let data: [UInt8]
        let width: Int
        let height: Int
        let bytesPerRow: Int
    }

    private func convertToRGBA(_ image: CGImage) -> RGBAFrame? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }
        let bytesPerRow = width * 4
        var data = [UInt8](repeating: 0, count: height * bytesPerRow)
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        guard let context = CGContext(
            data: &data,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return RGBAFrame(data: data, width: width, height: height, bytesPerRow: bytesPerRow)
    }

    private func handleFrame(cgImage: CGImage) -> Bool {
        guard let frame = convertToRGBA(cgImage) else { return true }
        return frame.data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return true }
            return handleFrame(base: base, width: frame.width, height: frame.height, bytesPerRow: frame.bytesPerRow)
        }
    }

    /// 返回 false 表示位移匹配失败（可能为动画中间帧），由 captureLoop 决定重试。
    private func handleFrame(base: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int) -> Bool {
        guard hasFrame else {
            firstFrame(base: base, width: width, height: height, bytesPerRow: bytesPerRow)
            hasFrame = true
            return true
        }
        guard width == frameWidth, height == frameHeight else { return true }

        if !stickyCommitted {
            // 提交 sticky header 的帧立即用新 header 拼接会与旧 prevTop
            // （topStart=0）错位，误拼 H 行已存在内容（预览重复块）。
            // 提交帧只刷新 prevTop，下一帧起才用新 header 拼接。
            if detectStickyHeader(base: base, width: width, height: height, bytesPerRow: bytesPerRow) {
                updatePrevBuffers(base: base, width: width, height: height, bytesPerRow: bytesPerRow)
                return true
            }
        }

        // 静止检测：current 顶部与上一帧顶部几乎相同 → 页面没滚动。
        if isStaticFrame(base: base, width: width, height: height, bytesPerRow: bytesPerRow) {
            Self.logger.info("skip static frame")
            updatePrevBuffers(base: base, width: width, height: height, bytesPerRow: bytesPerRow)
            return true
        }

        var consumed = true
        if let d = findShift(base: base, width: width, height: height, bytesPerRow: bytesPerRow) {
            guard d > 0 else {
                Self.logger.info("skip zero-shift d=0")
                updatePrevBuffers(base: base, width: width, height: height, bytesPerRow: bytesPerRow)
                return true
            }
            appendRows(base: base, width: width, height: height, bytesPerRow: bytesPerRow,
                       sourceStart: height - d, rowCount: d)
            Self.logger.info("append d=\(d, privacy: .public) total=\(self.stitchedHeight, privacy: .public)")
        } else {
            Self.logger.info("skip no-shift")
            consumed = false
        }
        updatePrevBuffers(base: base, width: width, height: height, bytesPerRow: bytesPerRow)
        return consumed
    }

    /// current 内容区顶部与上一帧顶部区域同位置相同 → 页面未滚动。
    private func isStaticFrame(base: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int) -> Bool {
        let header = stickyHeaderPx
        guard header + verifyRows <= height else { return false }
        guard prevTop.count >= prevTopRows * bytesPerRow, prevTopRows >= verifyRows else { return false }
        let cols = sampledColumns(width: width, count: 16)
        guard !cols.isEmpty else { return false }
        var diff = 0
        for r in 0..<verifyRows {
            let cur = base + (header + r) * bytesPerRow
            let prevRowOffset = r * bytesPerRow
            for c in cols {
                let o = c * 4
                diff += abs(Int(cur[o + 0]) - Int(prevTop[prevRowOffset + o + 0]))
                     + abs(Int(cur[o + 1]) - Int(prevTop[prevRowOffset + o + 1]))
                     + abs(Int(cur[o + 2]) - Int(prevTop[prevRowOffset + o + 2]))
            }
        }
        return diff / (verifyRows * cols.count) < 3
    }

    /// 首帧：初始化累积位图 + 预览位图，拷贝全帧。
    private func firstFrame(base: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int) {
        frameWidth = width
        frameHeight = height
        pointWidth = captureRect.width
        pixelScale = CGFloat(height) / max(captureRect.height, 1)

        guard let stitched = createBitmap(width: width, capacity: height * 10),
              let preview = createBitmap(width: width, capacity: (height * 10) / previewStride) else {
            return
        }
        self.stitched = stitched
        self.previewBitmap = preview

        appendRows(base: base, width: width, height: height, bytesPerRow: bytesPerRow,
                   sourceStart: 0, rowCount: height)
        updatePrevBuffers(base: base, width: width, height: height, bytesPerRow: bytesPerRow)
        emitPreview()
    }

    /// 像素位移检测：滚动 D 行后 current[x] == previous[D+x]（内容上移 D）。
    /// current 内容区顶部 [header..header+verify) 与上一帧顶部区域的
    /// [d..d+verify) 匹配，d = D。返回 d；无匹配/匹配模糊返回 nil。
    private func findShift(base: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int) -> Int? {
        let header = stickyHeaderPx
        guard header + verifyRows <= height else { return nil }
        guard prevTop.count >= prevTopRows * bytesPerRow, prevTopRows > 0 else { return nil }

        let cols = sampledColumns(width: width, count: 24)
        guard !cols.isEmpty else { return nil }

        var bestD = -1
        var bestDiff = Int.max
        var secondBest = Int.max
        let comparisons = verifyRows * cols.count
        for d in 0...maxShift {
            guard d + verifyRows <= prevTopRows else { continue }
            var diff = 0
            for r in 0..<verifyRows {
                let cur = base + (header + r) * bytesPerRow
                let prevRowOffset = (d + r) * bytesPerRow
                for c in cols {
                    let o = c * 4
                    diff += abs(Int(cur[o + 0]) - Int(prevTop[prevRowOffset + o + 0]))
                         + abs(Int(cur[o + 1]) - Int(prevTop[prevRowOffset + o + 1]))
                         + abs(Int(cur[o + 2]) - Int(prevTop[prevRowOffset + o + 2]))
                }
            }
            let avg = diff / comparisons
            if avg < bestDiff {
                secondBest = bestDiff
                bestDiff = avg
                bestD = d
            } else if avg < secondBest {
                secondBest = avg
            }
        }
        // 唯一性：最优必须显著优于次优（页面自相似导致多候选接近时拒绝本帧，
        // 避免误选 d 造成接缝错位/重复）；低纹理内容等有纹理时再拼接。
        guard bestD >= 0, bestDiff < diffThreshold, bestDiff * 2 < secondBest else { return nil }
        return bestD
    }

    /// sticky header 像素冻结检测：比较当前帧与上一帧同位置顶部行，
    /// 连续相同行数即 header 高度；取两次采样稳定值后提交。
    /// 返回 true 表示本帧**刚提交** header（调用方应跳过本帧拼接）。
    private func detectStickyHeader(base: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int) -> Bool {
        guard prevTop.count >= prevTopRows * bytesPerRow, prevTopRows > 0, height >= prevTopRows else { return false }
        let cols = sampledColumns(width: width, count: 16)
        guard !cols.isEmpty else { return false }

        // 只扫描前 100 行：prevTopRows 较大时避免把整段静止内容误判为 header。
        let scanRows = min(prevTopRows, 100)
        var frozen = 0
        for r in 0..<scanRows {
            let cur = base + r * bytesPerRow
            let prevRowOffset = r * bytesPerRow
            var diff = 0
            for c in cols {
                let o = c * 4
                diff += abs(Int(cur[o + 0]) - Int(prevTop[prevRowOffset + o + 0]))
                     + abs(Int(cur[o + 1]) - Int(prevTop[prevRowOffset + o + 1]))
                     + abs(Int(cur[o + 2]) - Int(prevTop[prevRowOffset + o + 2]))
            }
            if diff / max(cols.count, 1) > 8 { break }
            frozen += 1
        }

        stickySamples.append(frozen)
        guard stickySamples.count >= 2 else { return false }
        let a = stickySamples[0]
        let b = stickySamples[1]
        var justCommitted = false
        if abs(a - b) <= 5, a >= 10, a <= height * 6 / 10 {
            stickyHeaderPx = min(a, b)
            justCommitted = true
            Self.logger.info("sticky header = \(self.stickyHeaderPx, privacy: .public)")
        }
        stickyCommitted = true
        return justCommitted
    }

    /// 将 current 的 [sourceStart, sourceStart+rowCount) 行（RGBA）追加到
    /// 累积位图，并同步采样进预览位图。开头做接缝防重复校验。
    private func appendRows(base: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int,
                            sourceStart: Int, rowCount: Int) {
        guard rowCount > 0, self.stitched != nil else { return }

        // 防重复：待拼行与 stitched 尾部几乎相同 → 拒绝（防止 d 误判把旧行重拼，
        // 接缝出现重复块/横线）。
        if stitchedHeight >= rowCount {
            let checkRows = min(rowCount, 32)
            let cols = sampledColumns(width: width, count: 16)
            var diff = 0
            for r in 0..<checkRows {
                let src = base + (sourceStart + r) * bytesPerRow
                let dst = stitched!.data + (stitchedHeight - rowCount + r) * stitched!.bytesPerRow
                for c in cols {
                    let o = c * 4
                    diff += abs(Int(src[o + 0]) - Int(dst[o + 0]))
                         + abs(Int(src[o + 1]) - Int(dst[o + 1]))
                         + abs(Int(src[o + 2]) - Int(dst[o + 2]))
                }
            }
            if diff / (checkRows * max(cols.count, 1)) < 3 {
                Self.logger.info("skip duplicate append")
                return
            }
        }

        if stitchedHeight + rowCount > stitched!.height {
            growStitched(needed: stitchedHeight + rowCount)
        }
        guard let stitched else { return }
        let dst = stitched.data
        let dstBytesPerRow = stitched.bytesPerRow
        let rowBytes = min(width * 4, bytesPerRow)
        for r in 0..<rowCount {
            let srcRow = base + (sourceStart + r) * bytesPerRow
            let dstRow = dst + (stitchedHeight + r) * dstBytesPerRow
            memcpy(dstRow, srcRow, rowBytes)
        }
        let oldHeight = stitchedHeight
        stitchedHeight += rowCount
        appendPreview(from: stitched, startRow: oldHeight, count: rowCount)
        maybeEmitPreview()
    }

    private func appendPreview(from s: BitmapData, startRow: Int, count: Int) {
        guard let previewBitmap else { return }
        // 字节熔断：预览位图超过上限后停止增长（stitched 仍继续累积完整图）。
        // 把隐式越界转成显式提示，避免长时间运行下 CG image 区域无限堆积。
        if previewCapped { return }
        let rowsToAdd = (startRow..<startRow + count).filter { $0 % previewStride == 0 }.count
        guard rowsToAdd > 0 else { return }
        if previewHeight + rowsToAdd > previewBitmap.height {
            let newCapacity = previewHeight + rowsToAdd + s.height * 5 / previewStride
            let projectedBytes = newCapacity * previewBitmap.bytesPerRow
            if projectedBytes > previewByteCap {
                Self.logger.warning("preview byte cap reached: projected=\(projectedBytes) cap=\(self.previewByteCap); freezing preview, stitched continues")
                previewCapped = true
                return
            }
            guard let grown = createBitmap(width: s.width,
                                           capacity: newCapacity) else { return }
            copyRows(from: previewBitmap, sourceStartRow: 0, rowCount: previewHeight, to: grown, destinationStartRow: 0)
            self.previewBitmap = grown
        }
        // P0 修复：必须引用 grow 之后的 self.previewBitmap（新的大容量位图），
        // 而非函数入口 guard let 绑定的局部常量（旧的小容量位图）。
        // 旧写法在 grow 分支触发后仍写旧位图，previewHeight 已越过其容量，
        // 导致 memcpy 越过末尾 → SIGSEGV（见 CRASH_LOG_REVIEW_2026-09-02.md 第二节）。
        guard let target = self.previewBitmap else { return }
        for row in startRow..<startRow + count where row % previewStride == 0 {
            copyRows(from: s, sourceStartRow: row, rowCount: 1, to: target, destinationStartRow: previewHeight)
            previewHeight += 1
        }
    }

    private func growStitched(needed: Int) {
        guard let stitched, needed > stitched.height else { return }
        guard let grown = createBitmap(width: stitched.width, capacity: needed + frameHeight * 5) else { return }
        copyRows(from: stitched, sourceStartRow: 0, rowCount: stitchedHeight, to: grown, destinationStartRow: 0)
        self.stitched = grown
    }

    private func updatePrevBuffers(base: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int) {
        // 缓存当前帧顶部区域 [topStart .. topStart + maxShift + verify)，供下一帧位移检测。
        let topStart = stickyCommitted ? min(stickyHeaderPx, height - 1) : 0
        let T = maxShift + verifyRows
        let topRows = min(T, height - topStart)
        let topBytes = topRows * bytesPerRow
        if prevTop.count < topBytes {
            prevTop = [UInt8](repeating: 0, count: topBytes)
        }
        prevTop.withUnsafeMutableBytes { dst in
            _ = memcpy(dst.baseAddress!, base + topStart * bytesPerRow, topBytes)
        }
        prevTopRows = topRows
    }

    // MARK: - 预览 / 输出

    private func maybeEmitPreview() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastPreviewTime > 0.1 else { return }
        lastPreviewTime = now
        emitPreview()
    }

    private func emitPreview() {
        guard let previewBitmap, previewHeight > 0 else { return }
        let totalHeightPoints = CGFloat(stitchedHeight) / pixelScale
        guard let image = previewBitmap.makeImage(
            pointSize: NSSize(width: pointWidth, height: totalHeightPoints),
            pixelHeight: previewHeight
        ) else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onPreviewUpdated?(image)
        }
    }

    private func finalizeImage() -> NSImage? {
        guard let stitched, stitchedHeight > 0 else { return nil }
        let totalHeightPoints = CGFloat(stitchedHeight) / pixelScale
        return stitched.makeImage(
            pointSize: NSSize(width: pointWidth, height: totalHeightPoints),
            pixelHeight: stitchedHeight
        )
    }

    // MARK: - 图像工具

    /// 创建 RGBA（premultipliedLast）位图缓冲，容量 capacity 行。
    private func createBitmap(width: Int, capacity: Int) -> BitmapData? {
        guard capacity > 0,
              let rep = NSBitmapImageRep(
                  bitmapDataPlanes: nil,
                  pixelsWide: width,
                  pixelsHigh: capacity,
                  bitsPerSample: 8,
                  samplesPerPixel: 4,
                  hasAlpha: true,
                  isPlanar: false,
                  colorSpaceName: .deviceRGB,
                  bitmapFormat: [],
                  bytesPerRow: 0,
                  bitsPerPixel: 32
              ),
              rep.bitmapData != nil else {
            return nil
        }
        let format = ImageFormat(
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return BitmapData(rep: rep, format: format)
    }

    /// 采样列：避开左右边缘（右侧滚动条区域），列分布居中。
    private func sampledColumns(width: Int, count: Int) -> [Int] {
        guard width > 0, count > 0 else { return [] }

        let inset = min(max(4, width / 12), max(4, width / 4))
        let lowerBound = min(width - 1, inset)
        let upperBound = max(lowerBound, width - inset - 1)
        let span = max(1, upperBound - lowerBound + 1)

        var result: [Int] = []
        result.reserveCapacity(count)

        for index in 0..<count {
            let column = lowerBound + min(span - 1, span * (index * 2 + 1) / max(1, count * 2))
            if result.last != column {
                result.append(column)
            }
        }

        return result
    }

    private func copyRows(from source: BitmapData, sourceStartRow: Int, rowCount: Int,
                          to destination: BitmapData, destinationStartRow: Int) {
        guard rowCount > 0 else { return }

        let bytesPerRow = min(source.width * source.bytesPerPixelValue, min(source.bytesPerRow, destination.bytesPerRow))

        // 边界硬断言：把任何越界转成可控的日志+早返回，而非 SIGSEGV。
        // 本次崩溃根因（appendPreview 写旧位图越界）即此类 memcpy 越界的实例，
        // 加断言后同类 bug 会留下明确日志而非神秘段错误。
        // 行偏移以各自 bytesPerRow 为步长，故等价于行号上界检查。
        let sourceEndRow = sourceStartRow + rowCount
        let destinationEndRow = destinationStartRow + rowCount
        if sourceEndRow > source.height {
            Self.logger.error("copyRows source overflow: sourceStartRow=\(sourceStartRow) rowCount=\(rowCount) source.height=\(source.height); skipping copy")
            return
        }
        if destinationEndRow > destination.height {
            Self.logger.error("copyRows destination overflow: destinationStartRow=\(destinationStartRow) rowCount=\(rowCount) destination.height=\(destination.height); skipping copy")
            return
        }

        for rowOffset in 0..<rowCount {
            let sourceOffset = (sourceStartRow + rowOffset) * source.bytesPerRow
            let destinationOffset = (destinationStartRow + rowOffset) * destination.bytesPerRow
            memcpy(
                destination.data.advanced(by: destinationOffset),
                source.data.advanced(by: sourceOffset),
                bytesPerRow
            )
        }
    }

    private struct ImageFormat {
        let bitsPerComponent: Int
        let bitsPerPixel: Int
        let bitmapInfo: CGBitmapInfo
        let colorSpace: CGColorSpace
    }

    private final class BitmapData {
        let rep: NSBitmapImageRep
        let data: UnsafeMutablePointer<UInt8>
        let bytesPerRow: Int
        let width: Int
        let height: Int
        let imageFormat: ImageFormat
        private let bytesPerPixel: Int

        init?(rep: NSBitmapImageRep, format: ImageFormat) {
            guard let data = rep.bitmapData else { return nil }
            self.rep = rep
            self.data = data
            self.bytesPerRow = rep.bytesPerRow
            self.width = rep.pixelsWide
            self.height = rep.pixelsHigh
            self.imageFormat = format
            self.bytesPerPixel = max(1, rep.bitsPerPixel / 8)
        }

        func makeImage(pointSize: NSSize, pixelHeight: Int) -> NSImage? {
            guard let cgImage = makeCGImage(pixelHeight: pixelHeight) else { return nil }
            return NSImage(cgImage: cgImage, size: pointSize)
        }

        /// Builds a CGImage covering the top `pixelHeight` rows of this bitmap.
        func makeCGImage(pixelHeight: Int) -> CGImage? {
            guard pixelHeight > 0, pixelHeight <= height else { return nil }

            let byteCount = pixelHeight * bytesPerRow
            let buffer = UnsafeBufferPointer(start: data, count: byteCount)
            let imageData = Data(buffer: buffer)

            guard let provider = CGDataProvider(data: imageData as CFData) else { return nil }
            return CGImage(
                width: width,
                height: pixelHeight,
                bitsPerComponent: imageFormat.bitsPerComponent,
                bitsPerPixel: imageFormat.bitsPerPixel,
                bytesPerRow: bytesPerRow,
                space: imageFormat.colorSpace,
                bitmapInfo: imageFormat.bitmapInfo,
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
            )
        }

        var bytesPerPixelValue: Int { bytesPerPixel }
        /// 位图后端存储总字节数（height * bytesPerRow），供 copyRows 边界断言使用。
        var totalBytes: Int { height * bytesPerRow }
    }
}
