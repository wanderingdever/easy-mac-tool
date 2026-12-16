import AppKit
import ApplicationServices
import os

/// Pure matching policy for selecting an AX window from an app's window list.
/// Kept separate from AX calls so the ambiguous-frame rules are unit-testable.
struct AXWindowMatchCandidate {
    let id: CGWindowID?
    let title: String
    let frame: CGRect
}

nonisolated enum AXWindowMatchResolver {
    /// A real WindowServer ID is unambiguous; prefer it whenever present.
    static func exactIndex(in candidates: [AXWindowMatchCandidate], targetID: CGWindowID) -> Int? {
        candidates.firstIndex { $0.id == targetID }
    }

    /// Frame-based fallback for apps that do not expose AXWindowID (Chrome,
    /// Chromium, and some Electron apps). A single frame match is accepted even
    /// when titles differ: SC window titles and AX titles frequently disagree
    /// (Chrome reports the tab title through SC, but "title - Google Chrome"
    /// through AX). With multiple same-frame candidates, titles are used to
    /// disambiguate via exact match or containment (the SC tab title is a
    /// substring of Chrome's AX title). Ambiguity is never guessed.
    static func frameFallbackIndex(
        in candidates: [AXWindowMatchCandidate],
        targetFrame: CGRect,
        targetTitle: String,
        tolerance: CGFloat = 2
    ) -> Int? {
        let frameMatches = candidates.indices.filter { index in
            let candidate = candidates[index]
            guard !candidate.frame.isNull, !targetFrame.isNull else { return false }
            return abs(candidate.frame.origin.x - targetFrame.origin.x) < tolerance
                && abs(candidate.frame.origin.y - targetFrame.origin.y) < tolerance
                && abs(candidate.frame.size.width - targetFrame.size.width) < tolerance
                && abs(candidate.frame.size.height - targetFrame.size.height) < tolerance
        }
        guard !frameMatches.isEmpty else { return nil }
        if frameMatches.count == 1 { return frameMatches[0] }

        let titleMatches = frameMatches.filter { index in
            let title = candidates[index].title
            return titlesAgree(title, targetTitle)
        }
        return titleMatches.count == 1 ? titleMatches[0] : nil
    }

    private static func titlesAgree(_ candidateTitle: String, _ targetTitle: String) -> Bool {
        if candidateTitle.isEmpty || targetTitle.isEmpty || candidateTitle == targetTitle {
            return true
        }
        let a = candidateTitle.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let b = targetTitle.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return a.contains(b) || b.contains(a)
    }
}

/// Brings a specific window (not just its app) to the front via the Accessibility
/// API, and supports closing / minimizing a window via its AX toolbar buttons.
///
/// P1-32: 所有 AX IPC（窗口枚举、属性读取/写入、按钮 press）移到后台线程
/// 执行——AXUIElement 系列调用线程安全（Apple 文档明确），而 Chrome 等
/// 20+ 窗口 app 一次 findAXWindow 要做 60+ 次 IPC 往返（每窗口读
/// AXWindowID/title/position/size），原先在主线程同步执行造成切换器
/// 提交瞬间的可感知卡顿。主线程只保留 NSRunningApplication 操作
/// （activate/unhide，AppKit 隔离要求）。
@MainActor
final class WindowActivator {
    private var pendingActivation: Task<Void, Never>?
    private var pendingHiddenActivation: Task<Void, Never>?
    private var pendingFocusActivation: Task<Void, Never>?
    private nonisolated(unsafe) static let logger = Logger(subsystem: "com.easymactool", category: "WindowActivator")

    // MARK: - P1-32 backgrounding plumbing

    /// WindowItem 是 @MainActor 类（非 Sendable），不能跨隔离传递；
    /// 后台 AX 解析用此值快照（全部为值类型）。
    private nonisolated struct AXTarget: Sendable {
        let pid: pid_t
        let id: CGWindowID
        let title: String
        let frame: CGRect
        let hasRealWindowID: Bool
        let windowState: WindowState

        init(_ item: WindowItem) {
            self.pid = item.pid
            self.id = item.id
            self.title = item.title
            self.frame = item.frame
            self.hasRealWindowID = item.hasRealWindowID
            self.windowState = item.windowState
        }
    }

    /// AXUIElement 是 CF 类型（未声明 Sendable）——API 本身线程安全，
    /// 包装仅用于跨隔离传递以满足编译器检查。
    private nonisolated final class AXElementBox: @unchecked Sendable {
        let element: AXUIElement
        init(_ element: AXUIElement) { self.element = element }
    }

    /// AX 执行调度器（崩溃回归修复 2026-08-24 15:05/15:33）：
    /// `AXUIElementSetAttributeValue` 对**本进程**的窗口不走 Mach IPC
    /// 而是进程内短路——属性写入会同步执行 AppKit UI 代码
    /// （kAXMainAttribute → makeKeyAndOrderFront → NSWMWindowCoordinator）。
    /// P1-32 把 AX 调用移到后台线程后，切换器选中本 app 自己的窗口时
    /// makeKeyAndOrderFront 在后台线程执行，违反 AppKit 主线程约束，
    /// EXC_BREAKPOINT 崩溃。远程进程的窗口走跨进程 IPC（目标 app 在
    /// 自己的主线程执行 UI），后台调用安全且保留 P1-32 的卡顿收益。
    /// 因此：本进程 pid → 主线程执行；远程 pid → Task.detached 后台执行。
    private nonisolated static func runAX<T: Sendable>(
        pid: pid_t,
        _ body: @escaping @Sendable () -> T?
    ) async -> T? {
        if pid == ProcessInfo.processInfo.processIdentifier {
            return await MainActor.run { body() }
        }
        return await Task.detached(priority: .userInitiated) { body() }.value
    }

    /// 后台解析目标窗口；可选连带 deminimize（写 AXMinimized=false）。
    /// 返回 nil 表示未找到，调用方按原语义降级/报错。
    @discardableResult
    private nonisolated static func resolveWindow(
        _ target: AXTarget,
        deminimize: Bool = false
    ) async -> AXElementBox? {
        await runAX(pid: target.pid) {
            let axApp = AXUIElementCreateApplication(target.pid)
            guard let window = findAXWindow(axApp, matching: target) else { return nil }
            if deminimize {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            return AXElementBox(window)
        }
    }

    /// 后台解析并 focus 一次（focus 重试路径复用）。
    @discardableResult
    private nonisolated static func resolveAndFocus(_ target: AXTarget) async -> Bool {
        await runAX(pid: target.pid) {
            let axApp = AXUIElementCreateApplication(target.pid)
            guard let window = findAXWindow(axApp, matching: target) else { return false }
            focus(window: window, pid: target.pid)
            return true
        } ?? false
    }

    private nonisolated static func focusOnBackground(_ box: AXElementBox, pid: pid_t) async {
        _ = await runAX(pid: pid) {
            focus(window: box.element, pid: pid)
            return true
        }
    }

    private nonisolated static func deminimizeIfMinimized(_ box: AXElementBox, pid: pid_t) async {
        _ = await runAX(pid: pid) {
            var isMinimizedRef: CFTypeRef?
            AXUIElementCopyAttributeValue(box.element, kAXMinimizedAttribute as CFString, &isMinimizedRef)
            if (isMinimizedRef as? NSNumber)?.boolValue == true {
                AXUIElementSetAttributeValue(box.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            return true
        }
    }

    // MARK: - Activation

    /// Activates the owning app and raises the exact window matching `item.frame`.
    /// For placeholder items (no open windows), uses `NSWorkspace.openApplication`
    /// to reopen the app — this triggers `applicationShouldHandleReopen` which
    /// creates a new window for most macOS apps.
    ///
    /// 根据 windowState 先恢复可见性：
    /// - .visible：直接激活
    /// - .minimized：先 AX deminimize（AXMinimized=false）
    /// - .hidden：先 app.unhide()，再检查是否需要 deminimize（边界：app hidden + 窗口 minimized）
    ///
    /// P1-32: 方法保持同步签名（fire-and-forget）——AX 解析/写入在后台
    /// 执行，提交切换的主线程调用立即返回。所有调用方原本就忽略返回值。
    func activate(_ item: WindowItem) {
        pendingActivation?.cancel()
        pendingActivation = nil
        pendingHiddenActivation?.cancel()
        pendingHiddenActivation = nil
        pendingFocusActivation?.cancel()
        pendingFocusActivation = nil

        if item.pid == ProcessInfo.processInfo.processIdentifier {
            // Let the switcher panel resign key status before activating our own
            // settings window. Do not round-trip into our own AX server.
            pendingActivation = Task { @MainActor in
                guard !Task.isCancelled else { return }
                let windows = NSApp.windows.filter {
                    !($0 is NSPanel) && (item.hasRealWindowID || $0.canBecomeMain || $0.isMiniaturized)
                }
                let ids = windows.map { CGWindowID(truncatingIfNeeded: $0.windowNumber) }
                guard let index = Self.localWindowIndex(ids: ids, target: item.id, real: item.hasRealWindowID) else { return }
                let window = windows[index]
                if NSApp.isHidden { NSApp.unhide(nil) }
                NSApp.activate(ignoringOtherApps: true)
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
                window.attachedSheet?.makeKey()
            }
            return
        }

        let app = NSRunningApplication(processIdentifier: item.pid)
        let target = AXTarget(item)

        pendingActivation = Task { [weak self] in
            await self?.runActivation(target: target, app: app)
        }
    }

    nonisolated static func localWindowIndex(ids: [CGWindowID], target: CGWindowID, real: Bool) -> Int? {
        if real { return ids.firstIndex(of: target) }
        return ids.count == 1 ? 0 : nil
    }

    private func runActivation(target: AXTarget, app: NSRunningApplication?) async {
        switch target.windowState {
        case .visible:
            await finishActivation(target, app: app, resolvedWindow: nil)
        case .minimized:
            // 先 deminimize（后台 AX 解析 + 写 AXMinimized=false）。
            // 缓存解析到的窗口引用，app.activate 后窗口列表可能变化，
            // 二次查找可能失败；复用引用避免 deminimize 后未正确 focus。
            let box = await Self.resolveWindow(target, deminimize: true)
            await finishActivation(target, app: app, resolvedWindow: box)
        case .hidden:
            app?.unhide()
            pendingHiddenActivation = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 100_000_000)
                guard !Task.isCancelled, let self else { return }
                await self.finishActivation(
                    target,
                    app: app,
                    resolvedWindow: nil,
                    deminimizeIfMinimized: true
                )
                self.pendingHiddenActivation = nil
            }
        }
    }

    private func finishActivation(
        _ target: AXTarget,
        app: NSRunningApplication?,
        resolvedWindow: AXElementBox?,
        deminimizeIfMinimized: Bool = false
    ) async {
        guard let app, !app.isTerminated else { return }

        // A hidden-app placeholder has no real window to resolve. It is still
        // useful to unhide/activate the app, but do not pretend a window was
        // focused or run an ID-based verification loop.
        if target.frame == .zero && !target.hasRealWindowID {
            app.activate(options: [])
            return
        }

        // Resolve before app.activate. `activateAllWindows` used to let Chrome
        // restore Profile A after the app activation, racing the later AX focus
        // of Profile B. Resolve the exact AX window first and activate only the
        // app, then focus the same AX element again.
        let box: AXElementBox?
        if let resolvedWindow {
            box = resolvedWindow
            if deminimizeIfMinimized {
                await Self.deminimizeIfMinimized(resolvedWindow, pid: target.pid)
            }
        } else {
            box = await Self.resolveWindow(target)
        }

        guard let box else {
            Self.logger.error("Unable to resolve target window id=\(target.id, privacy: .public) title=\(target.title, privacy: .public)")
            return
        }
        await Self.focusOnBackground(box, pid: target.pid)
        app.activate(options: [])
        await Self.focusOnBackground(box, pid: target.pid)
        scheduleFocusRetries(target: target)
    }

    /// Returns the app's frontmost pid if it matches the target; nil otherwise.
    /// 仅当目标 app 仍是前台时才重试，避免在用户已切走的窗口上抢焦点。
    private static func frontmostPID(matching pid: pid_t) -> pid_t? {
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier == pid else { return nil }
        return pid
    }

    /// 对一个窗口做强 focus：设为 app 的 focused/main 窗口并 raise。
    /// P1-32: nonisolated——可在后台线程执行（AXUIElement 线程安全）。
    private nonisolated static func focus(window: AXUIElement, pid: pid_t) {
        let axApp = AXUIElementCreateApplication(pid)
        // Set both main and focused attributes. Some Chromium builds only
        // honor one of them when two profile windows share the same process.
        AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, window)
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
    }

    /// 激活后按延迟序列重试 focus，处理异步落位窗口（全屏 / 慢应用）。
    /// 每次重试前守卫：目标 app 仍在运行、仍是前台、目标窗口仍可解析。
    /// P1-32: 重试中的 AX 解析 + focus 写入同样在后台执行。
    private func scheduleFocusRetries(target: AXTarget, delays: [TimeInterval] = [0.05, 0.12, 0.25]) {
        let pid = target.pid
        pendingFocusActivation = Task { @MainActor [weak self] in
            guard let self else { return }
            for delay in delays {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled,
                      let app = NSRunningApplication(processIdentifier: pid),
                      !app.isTerminated,
                      Self.frontmostPID(matching: pid) != nil else { return }
                guard await Self.resolveAndFocus(target) else { return }
                if Self.frontmostWindowID(pid: pid) == target.id {
                    self.pendingFocusActivation = nil
                    return
                }
            }
            // Do not silently accept Chrome's other window as success. The
            // caller has already closed the overlay, but diagnostics make the
            // failed activation visible and the next snapshot can recover MRU.
            if Self.frontmostWindowID(pid: pid) != target.id {
                Self.logger.error("Target window id=\(target.id, privacy: .public) was not frontmost after AX focus retries")
            }
            self.pendingFocusActivation = nil
        }
    }

    /// WindowServer orders entries front-to-back. Restrict to normal/floating/
    /// modal levels so Chrome menus and omnibox popups do not count as windows.
    private nonisolated static func frontmostWindowID(pid: pid_t) -> CGWindowID? {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[String: Any]] else { return nil }
        for info in list {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? Int,
                  pid_t(ownerPID) == pid,
                  let number = info[kCGWindowNumber as String] as? Int,
                  let layer = info[kCGWindowLayer as String] as? Int,
                  (0...8).contains(layer),
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let width = bounds["Width"] as? CGFloat,
                  let height = bounds["Height"] as? CGFloat,
                  width > 0, height > 0 else { continue }
            return CGWindowID(number)
        }
        return nil
    }

    // MARK: - Window actions

    /// Closes the window by pressing its AX close button.
    /// frame 兜底仅在唯一候选时生效；多个同 frame 候选且标题无法
    /// 区分时仍返回 false，避免误关近似窗口。
    /// - Returns: true 表示成功找到窗口并按下了 close 按钮；
    ///   false 表示未找到窗口或按钮未暴露。调用方应仅在 true 时从列表移除 item，
    ///   false 时保留 item 并可选提示用户（避免"列表消失但窗口仍开"的困惑）。
    /// - Note: P1-32 改为 async——AX 解析 + 按钮 press 在后台执行。
    func close(_ item: WindowItem) async -> Bool {
        await pressWindowButton(item, attribute: kAXCloseButtonAttribute as String)
    }

    /// Minimizes the window by pressing its AX minimize button.
    /// 同 close：唯一 frame 候选允许兜底，歧义时不猜测。
    /// - Returns: true 表示成功按下 minimize 按钮；false 表示未找到窗口或按钮未暴露。
    /// - Note: P1-32 改为 async——AX 解析 + 按钮 press 在后台执行。
    func minimize(_ item: WindowItem) async -> Bool {
        await pressWindowButton(item, attribute: kAXMinimizeButtonAttribute as String)
    }

    /// Toggles fullscreen using the window's AX fullscreen button.
    /// - Returns: true when the button was found and the press succeeded.
    /// - Note: P1-32 改为 async——AX 解析 + 读写 AXFullScreen 在后台执行
    ///   （本进程窗口经 runAX 调度回主线程）。
    func toggleFullscreen(_ item: WindowItem) async -> Bool {
        let target = AXTarget(item)
        return await Self.runAX(pid: target.pid) {
            let axApp = AXUIElementCreateApplication(target.pid)
            guard let window = Self.findAXWindow(axApp, matching: target, allowFrameFallback: true) else { return false }
            var fullscreenRef: CFTypeRef?
            let readResult = AXUIElementCopyAttributeValue(
                window, "AXFullScreen" as CFString, &fullscreenRef
            )
            let isFullscreen = (fullscreenRef as? NSNumber)?.boolValue ?? false
            let writeResult = AXUIElementSetAttributeValue(
                window,
                "AXFullScreen" as CFString,
                isFullscreen ? kCFBooleanFalse : kCFBooleanTrue
            )
            return readResult == .success && writeResult == .success
        } ?? false
    }

    /// 后台解析窗口并按下指定 AX 按钮。attribute 以 String 传递（CFString
    /// 未声明 Sendable，跨隔离捕获需值类型）。
    private func pressWindowButton(_ item: WindowItem, attribute: String) async -> Bool {
        let target = AXTarget(item)
        return await Self.runAX(pid: target.pid) {
            let axApp = AXUIElementCreateApplication(target.pid)
            guard let window = Self.findAXWindow(axApp, matching: target, allowFrameFallback: true) else { return false }
            return Self.pressButton(window, attribute: attribute as CFString)
        } ?? false
    }

    // MARK: - AX helpers（nonisolated：AXUIElement 线程安全，任意线程可调）

    /// 在 AX 窗口列表中查找匹配 target 的窗口。
    /// - Parameter allowFrameFallback: 无 AXWindowID 时是否允许 frame 兜底匹配。
    ///   唯一 frame 候选可安全用于 activate/close/minimize/fullscreen；
    ///   多个同 frame 候选且标题无法区分时统一返回 nil。
    private nonisolated static func findAXWindow(
        _ axApp: AXUIElement,
        matching target: AXTarget,
        allowFrameFallback: Bool = true
    ) -> AXUIElement? {
        var count: CFIndex = 0
        AXUIElementGetAttributeValueCount(axApp, kAXWindowsAttribute as CFString, &count)
        var windowsRef: CFArray?
        AXUIElementCopyAttributeValues(axApp, kAXWindowsAttribute as CFString, 0, count, &windowsRef)
        guard let axWindows = windowsRef as? [AXUIElement] else { return nil }

        // AXWindowID is the same identifier supplied by ScreenCaptureKit and
        // is therefore unambiguous even when several windows share an origin.
        // 仅对真实 windowID 做精确匹配：降级 ID（哈希生成，0xF0000000 高位
        // 标记）可能与系统分配的真实 ID 碰撞，误匹配会操作到错误窗口。
        let candidates = axWindows.map { window in
            AXWindowMatchCandidate(
                id: windowID(of: window),
                title: title(of: window),
                frame: frame(of: window) ?? .null
            )
        }
        if target.hasRealWindowID {
            if let index = AXWindowMatchResolver.exactIndex(
                in: candidates,
                targetID: target.id
            ) {
                return axWindows[index]
            }
            // Some apps (e.g. Chrome) expose a CGWindowID through
            // ScreenCaptureKit but not through AXWindowID. Exact match can
            // legitimately fail, so activation still falls back to frame+title.
        }

        // 无 AXWindowID 的窗口：仅 activate 允许 frame 兜底匹配。
        // close/minimize 传入 allowFrameFallback=false，直接返回 nil（安全 no-op）。
        guard allowFrameFallback else { return nil }

        // Frame 唯一时直接采纳，不再要求 title 一致：Chrome 的 SC title 与
        // AX title 格式不同（Bilibili 标签页 vs "标题 - Google Chrome"）。
        // 多个同 frame 候选时再用 title 缩小；仍不唯一则返回 nil 不猜测。
        if let index = AXWindowMatchResolver.frameFallbackIndex(
            in: candidates,
            targetFrame: target.frame,
            targetTitle: target.title
        ) {
            return axWindows[index]
        }
        return nil
    }

    /// 读取 AX 窗口的 title 属性，失败返回空字符串。
    private nonisolated static func title(of element: AXUIElement) -> String {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &ref) == .success,
              let title = ref as? String else { return "" }
        return title
    }

    private nonisolated static func windowID(of element: AXUIElement) -> CGWindowID? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXWindowID" as CFString, &ref) == .success,
              let number = ref as? NSNumber else { return nil }
        return CGWindowID(number.uint32Value)
    }

    /// 按下窗口的指定 AX 按钮（close / minimize）。
    /// - Returns: true 表示成功找到按钮并执行了 press；false 表示按钮未暴露
    ///   或属性查询失败。调用方据此决定是否从切换器列表移除 item：
    ///   若返回 false，窗口实际仍开着/未最小化，移除 item 会让用户困惑
    ///   （"列表消失了但窗口还在"）。
    @discardableResult
    private nonisolated static func pressButton(_ window: AXUIElement, attribute: CFString) -> Bool {
        var ref: CFTypeRef?
        // 用 CFGetTypeID 运行时类型检查 + as!：as? 对 CF 类型会被编译器拒绝，
        // 纯 as! 不做运行时类型验证，个别 app 返回非 AXUIElement 类型会崩溃。
        // CFGetTypeID 预检查后 as! 安全（类型已验证）。
        guard AXUIElementCopyAttributeValue(window, attribute, &ref) == .success,
              let value = ref,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return false }
        let button = value as! AXUIElement
        let status = AXUIElementPerformAction(button, kAXPressAction as CFString)
        if status != .success {
            logger.error("AX press action failed: attribute=\(attribute, privacy: .public) status=\(status.rawValue, privacy: .public)")
        }
        return status == .success
    }

    private nonisolated static func cgPoint(_ element: AXUIElement, _ attribute: CFString) -> CGPoint? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success,
              let value = ref,
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = value as! AXValue
        var point = CGPoint.zero
        guard AXValueGetValue(axValue, .cgPoint, &point) else { return nil }
        return point
    }

    private nonisolated static func cgSize(_ element: AXUIElement, _ attribute: CFString) -> CGSize? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success,
              let value = ref,
              CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        let axValue = value as! AXValue
        var size = CGSize.zero
        guard AXValueGetValue(axValue, .cgSize, &size) else { return nil }
        return size
    }

    private nonisolated static func frame(of element: AXUIElement) -> CGRect? {
        guard let position = cgPoint(element, kAXPositionAttribute as CFString),
              let size = cgSize(element, kAXSizeAttribute as CFString) else { return nil }
        return CGRect(origin: position, size: size)
    }
}
