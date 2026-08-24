import AppKit
import ApplicationServices

/// Drives a constant-speed automatic scroll over a screen region by posting
/// synthetic scroll-wheel events, so long-screenshot capture no longer needs
/// the user to scroll by hand. Uniform steps mean evenly-spaced frames, which
/// the stitcher can align far more reliably than uneven manual scrolling.
///
/// The loop posts one fixed scroll step, waits for the screen to settle, asks
/// the caller to capture a frame, and repeats. When several consecutive frames
/// report no new content, the page has bottomed out and the loop finishes.
nonisolated final class AutoScroller: @unchecked Sendable {
    /// What a single capture step revealed, reported back by the caller.
    enum StepResult {
        /// The step revealed fresh content — keep scrolling.
        case progressed
        /// No new content this step (duplicate / tiny delta).
        case stalled
        /// Capturing must stop now (e.g. the frame budget is exhausted).
        case finished
    }

    /// Auto-scroll posts events into other apps, which requires the process to
    /// be trusted for Accessibility. Without it, posting silently no-ops.
    static var isPermitted: Bool { AXIsProcessTrusted() }

    /// Asks the system to surface the Accessibility permission prompt for
    /// EasyMacTool. Returns the current trust state.
    @discardableResult
    static func requestPermission() -> Bool {
        // Literal value of `kAXTrustedCheckOptionPrompt` — used directly to
        // avoid the constant's Unmanaged/CFString typing churn across SDKs.
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    private let location: CGPoint           // global CG coords (top-left origin)
    private let blockingRect: CGRect        // global CG coords; manual input here is dropped
    private let stepPixels: Int
    private let settleDelay: TimeInterval
    private let stallThreshold: Int
    private let queue = DispatchQueue(label: "EasyMacTool.auto-scroll", qos: .userInitiated)
    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private let onKeyPressed: (() -> Void)?

    /// Stamped onto EasyMacTool's synthetic scroll events so the input-blocking
    /// tap can tell them apart from the user's real trackpad / wheel input
    /// and let only EasyMacTool's own events through.
    private static let syntheticTag: Int64 = 0x6361_7063_0001  // "capc" + marker

    private nonisolated(unsafe) var eventTap: CFMachPort?
    private nonisolated(unsafe) var runLoopSource: CFRunLoopSource?

    private let lock = NSLock()
    private var cancelledFlag = false

    private var cancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelledFlag
    }

    /// - Parameters:
    ///   - centerPoint: where to aim the scroll events, in global CG coords.
    ///   - blockingRect: the capture region (global CG coords); the user's own
    ///     mouse input over this region is dropped while auto-scroll runs.
    ///   - stepPixels: how far to scroll per step (also the overlap hint).
    ///   - settleDelay: pause after each step so the screen finishes redrawing.
    ///   - stallThreshold: consecutive no-progress steps that mean "page end".
    init(
        centerPoint: CGPoint,
        blockingRect: CGRect,
        stepPixels: Int,
        settleDelay: TimeInterval = 0.12,
        stallThreshold: Int = 4,
        onKeyPressed: (() -> Void)? = nil
    ) {
        self.location = centerPoint
        self.blockingRect = blockingRect
        self.stepPixels = max(20, stepPixels)
        self.settleDelay = settleDelay
        self.stallThreshold = stallThreshold
        self.onKeyPressed = onKeyPressed
    }

    /// Begins the scroll loop on a background queue.
    /// - Parameters:
    ///   - captureStep: invoked off the main thread after each scroll step;
    ///     should capture a frame and report what it revealed.
    ///   - onFinished: invoked on the main queue once the page has bottomed
    ///     out (not called if `stop()` cancels the loop first).
    func start(
        captureStep: @escaping @Sendable () -> StepResult,
        onFinished: @escaping @MainActor @Sendable () -> Void
    ) {
        installInputBlocker()
        queue.async { [weak self] in
            self?.runLoop(captureStep: captureStep, onFinished: onFinished)
        }
    }

    /// Cancels the loop. The loop exits at its next checkpoint (within roughly
    /// `settleDelay`); `onFinished` will not fire afterwards.
    func stop() {
        lock.lock()
        cancelledFlag = true
        lock.unlock()
        removeInputBlockerOnMain()
    }

    private func runLoop(
        captureStep: @escaping () -> StepResult,
        onFinished: @escaping @MainActor @Sendable () -> Void
    ) {
        var stallCount = 0

        while true {
            if cancelled { return }
            postScrollStep()
            Thread.sleep(forTimeInterval: settleDelay)
            if cancelled { return }

            switch captureStep() {
            case .progressed:
                stallCount = 0
            case .stalled:
                stallCount += 1
            case .finished:
                stallCount = stallThreshold
            }

            if stallCount >= stallThreshold {
                // 关键修复：先拆除 input blocker（event tap），再回调
                // onFinished。否则当 onFinished 的 guard 失败（编辑器已
                // 释放或 isScrollCapturing 已翻转）时，stop() 永不被调用
                // → tap 残留主 runloop → 回调 takeUnretainedValue 访问已
                // 释放实例致崩溃；残留 tap 还吞掉全系统 keyDown
                // （handleTappedEvent 的 .keyDown 分支 return nil），用户
                // 键盘全局失灵只能强制登出。onFinished 此后仅负责 UI 收尾，
                // 不再承担 tap 生命周期管理。
                removeInputBlockerOnMain()
                if !cancelled {
                    Task { @MainActor in onFinished() }
                }
                return
            }
        }
    }

    private func postScrollStep() {
        // Negative wheel1 scrolls the page content downward, revealing content
        // further down — the direction long-screenshot stitching expects.
        guard let event = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .pixel,
            wheelCount: 1,
            wheel1: Int32(-stepPixels),
            wheel2: 0,
            wheel3: 0
        ) else {
            return
        }

        // Stamp the event so the input-blocking tap recognises it as EasyMacTool's
        // own scroll and lets it through (untagged scroll over the region is
        // the user's, and gets dropped).
        event.setIntegerValueField(.eventSourceUserData, value: Self.syntheticTag)
        event.location = location
        event.post(tap: .cghidEventTap)
    }

    // MARK: - Manual Input Blocking

    /// Installs a session-level event tap that drops the user's own mouse
    /// events while the pointer is inside the capture region, so manual
    /// scrolling or clicking can't disturb the page mid-capture. Any key press
    /// finishes the capture and is swallowed so it does not affect the page.
    /// EasyMacTool's own synthetic scroll carries `syntheticTag` and is always let
    /// through.
    private func installInputBlocker() {
        let types: [CGEventType] = [
            .keyDown,
            .scrollWheel,
            .leftMouseDown, .leftMouseUp, .leftMouseDragged,
            .rightMouseDown, .rightMouseUp, .rightMouseDragged,
            .otherMouseDown, .otherMouseUp, .otherMouseDragged
        ]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let scroller = Unmanaged<AutoScroller>.fromOpaque(refcon).takeUnretainedValue()
                return scroller.handleTappedEvent(type: type, event: event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            // No tap (shouldn't happen — Accessibility is already granted).
            // Auto-scroll still works; the user just isn't blocked.
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        runLoopSource = source
    }

    /// Decides each tapped event's fate. Runs on the main run loop.
    private func handleTappedEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let passthrough = Unmanaged.passUnretained(event)

        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return passthrough

        case .scrollWheel:
            // EasyMacTool's synthetic auto-scroll is tagged — it must pass, or the
            // page never moves. Untagged scroll over the region is the user's.
            if event.getIntegerValueField(.eventSourceUserData) == Self.syntheticTag {
                return passthrough
            }
            return blockingRect.contains(event.location) ? nil : passthrough

        case .keyDown:
            // P1-23(1): 原无差别吞掉全系统 keyDown——事件 tap 是会话级的，
            // 用户在其他 app 打字也被吞并意外终止捕获。仅当按键时指针位于
            // 捕获区域内（键盘事件的 location 即当前光标位置）才视为
            // "用户想结束捕获"：吞掉并结束；区域外的按键属于其他会话，放行。
            guard blockingRect.contains(event.location) else {
                return passthrough
            }

            lock.lock()
            let wasCancelled = cancelledFlag
            cancelledFlag = true
            lock.unlock()

            if !wasCancelled {
                let onKeyPressed = onKeyPressed
                DispatchQueue.main.async {
                    onKeyPressed?()
                }
            }
            return nil

        default:
            // Mouse clicks / drags: EasyMacTool posts no synthetic ones, so anything
            // inside the capture region is the user's — drop it.
            return blockingRect.contains(event.location) ? nil : passthrough
        }
    }

    private func removeInputBlockerOnMain() {
        if Thread.isMainThread {
            removeInputBlocker()
        } else {
            DispatchQueue.main.sync { [weak self] in
                self?.removeInputBlocker()
            }
        }
    }

    private func removeInputBlocker() {
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        if let eventTap {
            CFMachPortInvalidate(eventTap)
        }
        eventTap = nil
        runLoopSource = nil
    }

    deinit {
        // 防御性兜底：正常路径下 runLoop 自然结束或 stop() 已通过
        // removeInputBlockerOnMain 拆过 tap；此处仅覆盖异常早释放场景。
        // P2: CFMachPort/CFRunLoop API 非线程安全且 tap 挂在主 runloop，
        // 原实现 tap 的 disable/invalidate 在 deinit 线程（可能为任意
        // 线程）同步调用属跨线程 invalidate。清理整体派发主线程执行；
        // 闭包只捕获 CF 对象值（不捕获 self），invalidate 返回后 tap
        // 回调不再触发，无悬垂风险。
        let tap = eventTap
        let source = runLoopSource
        guard tap != nil || source != nil else { return }
        DispatchQueue.main.async {
            if let tap {
                CGEvent.tapEnable(tap: tap, enable: false)
                CFMachPortInvalidate(tap)
            }
            if let source {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
        }
    }
}
