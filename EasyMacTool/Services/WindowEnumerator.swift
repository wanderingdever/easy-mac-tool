import AppKit
import ApplicationServices
import os
import ScreenCaptureKit

/// Snapshots the current set of windows via ScreenCaptureKit + AX, applying a
/// shortcut's filter settings (minimizedWindows / hiddenWindows / spacesToShow).
///
/// 窗口获取策略（按 说明.md 架构）：
/// - visible 窗口：从 SCShareableContent 获取（有 SCWindow，可捕获预览）
/// - minimized 窗口：完全通过 AX 获取（SCShareableContent/CGWindowList 不返回 minimized 窗口）
/// - hidden 窗口：完全通过 AX 获取（SCShareableContent 可能不返回 hidden app 的窗口）
/// - closed/released 窗口：不获取（AX 中已不可达）
///
/// AX 是离屏窗口的唯一数据源。SCShareableContent 仅用于 visible 窗口（需要 SCWindow
/// 来启动 SCStream 捕获预览）。
@MainActor
final class WindowEnumerator {
    private static let excludedBundleIDs: Set<String> = [
        // 系统 UI 守护进程
        "com.apple.dock",
        "com.apple.WindowServer",
        "com.apple.controlcenter",
        "com.apple.systemuiserver",
        // 系统服务 agent(.accessory,路径在 /System/ 下)。路径过滤(isCandidate
        // 中的 /System/ + .accessory 判定)已覆盖,此处显式列出作为双重保险
        // + 文档化,避免路径判断因边缘情况失效时漏网。
        // 这些 agent 在 showHidden=true 时会通过 AX 枚举出隐藏窗口,污染切换器列表。
        "com.apple.UserNotificationCenter",
        "com.apple.Spotlight",
        "com.apple.universalaccess",
        "com.apple.loginwindow",
    ]

    /// AX 预取的最大 app 数量（按 MRU 排序取前 N）。
    /// 运行 80+ app 时对全部候选发起 isAppHidden + axWindowStates 是数百次跨进程
    /// IPC，是 Cmd+Tab 呼出延迟的主要来源。MRU 排名靠后的 app（>30）用户极少
    /// 通过切换器切到，其离屏窗口（minimized/hidden）不预取——用户开启
    /// showMin/showHid 是为看到最近用过的 app 的离屏窗口，而非全部历史 app。
    /// 这些 app 的 visible 窗口仍由 SCShareableContent 正常枚举，仅离屏窗口缺失。
    private static let maxAXPrefetchCount = 30

    /// static：AX 辅助方法改为 static 后可在 Task.detached 后台线程批量
    /// 调用，无需捕获 @MainActor 隔离的 self（Sendable 安全）。
    nonisolated private static let logger = Logger(subsystem: "com.easymactool", category: "WindowEnumerator")

    /// AX 获取的窗口信息。windowID 可为 nil（某些 app 不支持 AXWindowID 属性）。
    struct AXWindowInfo: Sendable {
        let windowID: CGWindowID?
        let title: String
        let frame: CGRect
        /// Position in the app's `kAXWindowsAttribute` list. Used to derive a
        /// stable fallback ID when the app does not expose AXWindowID.
        let windowIndex: Int
    }

    /// AX 窗口状态：信息 + 是否最小化 + 是否全屏。
    struct AXWindowState: Sendable {
        let info: AXWindowInfo
        let isMinimized: Bool
        /// `kAXFullScreenAttribute`（`"AXFullScreen"`）读取结果。
        let isFullscreen: Bool
    }

    /// 单个 app 的 AX 预取结果（后台线程批量获取，主线程消费）。
    /// states 为空可能表示"无需 AX"（开关未开/权限缺失）或"无离屏窗口"。
    private struct AXAppSnapshot: Sendable {
        let isHidden: Bool
        let states: [AXWindowState]
    }

    func snapshot(
        filter: ShortcutConfig,
        preferredScreenFrame: CGRect? = nil,
        refreshFrontmost: Bool = true
    ) async -> [WindowItem] {
        let interval = InteractionTrace.begin("WindowSnapshot")
        defer { InteractionTrace.end("WindowSnapshot", interval) }
        // 1. 检查 AX 权限——如果没有授权，AX 调用全部静默失败，
        //    minimized/hidden 窗口将完全无法检测。
        let axTrusted = AXIsProcessTrusted()
        Self.logger.debug("snapshot: axTrusted=\(axTrusted), minimized=\(filter.minimizedWindows.rawValue, privacy: .public) hidden=\(filter.hiddenWindows.rawValue, privacy: .public)")
        if !axTrusted {
            Self.logger.error("AX not trusted! minimized/hidden windows will not be detected. Grant Accessibility permission.")
        }

        // Workspace/AX activation notifications are asynchronous and can be
        // coalesced when the user clicks another app immediately after a
        // software-driven switch. Refresh the frontmost window before the
        // initial snapshot; live refreshes keep using the already-seeded MRU
        // to avoid repeated AX IPC while the switcher is open.
        if refreshFrontmost {
            await AppUsageTracker.shared.refreshFrontmostWindow()
        }

        // 2. SCShareableContent 用于获取窗口（需要 SCWindow 来捕获预览）。
        //    spacesToShow == .visible（默认）：仅当前桌面（Space）可见窗口，
        //    剔除其他桌面上的窗口——收紧默认过滤，避免切快捷键时出现
        //    「不在当前桌面」的窗口。
        //    spacesToShow == .all / .nonVisible：需先取回全部 Space 的窗口，
        //    再由空间过滤区分（方案 1.5(c)）——.all 让切换器能列出并切到
        //    其他桌面（类 Windows Alt+Tab「跨桌面」语义），.nonVisible 则
        //    只保留非当前桌面窗口。激活他桌窗口时 macOS 会自动切换 Space。
        //    离屏（minimized/hidden）窗口仍由 AX 获取，SCShareableContent 不返回它们。
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(
                true,
                // `.visible` 只要当前 Space 的在屏窗口；`.all` / `.nonVisible`
                // 需先取回全部 Space 的窗口，再由空间过滤区分（方案 1.5(c)）。
                onScreenWindowsOnly: filter.spacesToShow == .visible
            )
        } catch {
            Self.logger.error("SCShareableContent failed: \(error.localizedDescription, privacy: .public)")
            return []
        }

        // Group visible windows by app PID.
        var visibleWindowsByApp: [pid_t: [SCWindow]] = [:]
        for window in content.windows {
            guard let app = window.owningApplication else { continue }
            visibleWindowsByApp[app.processID, default: []].append(window)
        }
        Self.logger.debug("SCShareableContent visible windows: \(content.windows.count)")

        // 一次 CGWindowList 查询同时构建 layerMap（windowID→层级，过滤弹出层与
        // 系统 UI）与 onscreenWindowIDs（C2 分类兜底用）。合并原来两次
        // .optionOnScreenOnly + .optionAll 调用，减少跨进程 IPC。
        // 保留层级 [0, 8]（normal/floating/modalPanel——含设置类面板），
        // 排除 ≥19 的 utility/dock/menubar/status/popup 层。
        // P1-31: CGWindowList 与 SkyLight 私有 XPC 均为同步 IPC，窗口多时
        // 主线程 2-3 次 WindowServer 往返。移后台与 AX 预取同批（值类型返回）。
        let windowIDs = content.windows.map(\.windowID)
        let (layerMap, onscreenWindowIDs, frontToBack, visibleSpaceIDs, orderedSpaces, windowSpaceIDs) = await Task.detached(priority: .userInitiated) {
            let (layerMap, onscreenIDs, frontToBack) = Self.windowLayerAndOnscreenMaps()
            let visibleSpaceIDs = SkyLightSpaces.visibleSpaceIDs()
            let orderedSpaces = SkyLightSpaces.orderedSpaceIDs()
            let windowSpaceIDs = SkyLightSpaces.spaceIDs(forWindowIDs: windowIDs)
            return (layerMap, onscreenIDs, frontToBack, visibleSpaceIDs, orderedSpaces, windowSpaceIDs)
        }.value
        Self.logger.debug("windowLayerMap: \(layerMap.count) entries, onscreen: \(onscreenWindowIDs.count)")

        // SkyLight 可用时读取精确的当前 Space 与每窗口 Space 成员关系。
        var spaceMap: [CGWindowID: Set<UInt64>] = [:]
        for (index, window) in content.windows.enumerated() {
            spaceMap[window.windowID] = index < windowSpaceIDs.count
                ? windowSpaceIDs[index]
                : []
        }

        // Space ID → 用户可见序号（1 起），供 `按空间` 排序与 Space 角标使用。
        func spaceNumber(for ids: Set<UInt64>) -> Int? {
            guard !orderedSpaces.isEmpty, !ids.isEmpty else { return nil }
            for (index, spaceID) in orderedSpaces.enumerated() where ids.contains(spaceID) {
                return index + 1
            }
            return nil
        }

        /// 全屏判定：frame 与某块屏幕完全一致（沿用改动前的启发式）。
        func isFullscreenFrame(_ frame: CGRect) -> Bool {
            NSScreen.screens.contains { $0.frame == frame }
        }

        /// 可见窗口是否位于当前可见 Space。`nil` = 空间未知（见方案 D5）。
        func currentSpaceState(for window: SCWindow) -> Bool? {
            if !visibleSpaceIDs.isEmpty,
               let windowSpaces = spaceMap[window.windowID],
               !windowSpaces.isEmpty {
                return !windowSpaces.isDisjoint(with: visibleSpaceIDs)
            } else if onscreenWindowIDs.contains(window.windowID) {
                return true
            }
            return nil
        }

        // 光标下判定（对齐 AltTab `appsToShow == .underCursor/.appUnderCursor`）：
        // - `mouseAppKitPoint`：NSEvent.mouseLocation 为 AppKit 屏幕坐标（左下原点），
        //   与 SCWindow.frame 同系，用于「光标下窗口」的 frame 包含判定。
        // - `mouseQuartzPoint`：CGWindowList 的 bounds 为 Quartz 坐标（主屏左上原点、
        //   y 向下），翻转后用于 `pidUnderCursor`。
        let mouseAppKitPoint: CGPoint? = {
            guard filter.appsToShow == .underCursor else { return nil }
            return NSEvent.mouseLocation
        }()
        let mouseQuartzPoint: CGPoint? = {
            guard filter.appsToShow == .appUnderCursor else { return nil }
            let location = NSEvent.mouseLocation
            let mainMaxY = NSScreen.screens.first?.frame.maxY ?? 0
            return CGPoint(x: location.x, y: mainMaxY - location.y)
        }()
        let pidUnderCursor = mouseQuartzPoint.flatMap {
            WindowOrderResolver.pidUnderCursor($0, frontToBack: frontToBack)
        }

        // 当前焦点 windowID（window 级）：用于精确标记 active 窗口。
        let focusedWindowID = AppUsageTracker.shared.focusedWindowID

        var items: [WindowItem] = []
        // 已添加的 windowID 集合，用于 AX 补充获取时去重
        var addedWindowIDs: Set<CGWindowID> = []
        /// 被 `.atEnd` 呈现方式降级（排到末尾）的条目 id。
        var demotedIDs: Set<CGWindowID> = []
        let runningApps = NSWorkspace.shared.runningApplications
        // 候选 app 过滤规则与主循环一致，供 AX 预取与主循环共用。
        func isCandidate(_ app: NSRunningApplication) -> Bool {
            let bundleID = app.bundleIdentifier ?? ""
            // 不再排除本应用自身窗口：本应用的「设置」窗口是普通 level-0
            // 窗口，用户希望能切换到它；而剪贴板/切换器/菜单栏等 OverlayPanel
            // 的窗口层级为 .statusBar(25)，会在后面的 layer 过滤（仅保留
            // [0,8]）中被排除，不会混入列表。
            //
            // activationPolicy：.regular（普通 app）与 .accessory（菜单栏 agent
            // app，如各类菜单栏工具——含本应用）都纳入，Mission Control 同样显示
            // accessory app 的窗口（典型场景：菜单栏 app 的设置窗）。
            // 只排除 .prohibited（纯后台守护进程，无 UI）。
            // accessory app 的 status item / 下拉浮层窗口层级很高（≥24），
            // 会在后面的 layer 过滤中被排除，不会混入列表。
            guard app.activationPolicy != .prohibited, !bundleID.isEmpty else { return false }
            if Self.excludedBundleIDs.contains(bundleID) { return false }
            // 用户自定义排除名单（每个快捷键独立配置，方案 1.5(a)）。
            if filter.excludedBundleIDs.contains(bundleID) { return false }
            // 系统服务进程过滤:位于 /System/ 路径下且 activationPolicy == .accessory
            // 的进程是系统 agent(UserNotificationCenter/Spotlight/universalAccessAuthW 等)。
            // 它们的窗口是系统 UI,不应出现在切换器中——showHidden=true 时尤其会通过
            // AX 枚举出隐藏窗口污染列表。
            // .regular 的系统 app(Finder/System Settings/Activity Monitor)保留——
            // 它们是用户可交互的 GUI app。第三方菜单栏 app(.accessory 但不在 /System/ 下,
            // 含本应用)也保留。
            if app.activationPolicy == .accessory,
               let url = app.bundleURL ?? app.executableURL,
               url.path.hasPrefix("/System/") {
                return false
            }
            return true
        }
        let candidateApps = runningApps.filter(isCandidate)

        // 预取候选 app 的 AX 数据（后台线程）。
        // AXUIElementCopyAttributeValue 是同步跨进程 IPC，每个 app 需数次调用。
        // 之前在主线程循环内逐 app 调用，运行 app 较多（或某 app AX 响应慢）
        // 时阻塞主线程，Cmd+Tab 呼出可感知卡顿。现在用 Task.detached 一次性
        // 批量获取（AX API 允许非主线程调用），主线程只做 WindowItem 构建。
        let showMin = filter.minimizedWindows != .hide
        let showHid = filter.hiddenWindows != .hide
        // AX 预取仅在需要离屏窗口时执行：默认 showMin=false && showHid=false 时
        // 完全跳过，避免对全部候选 app 发起 isAppHidden/axWindowStates 的跨进程
        // IPC（80+ app 时数百次调用，是 Cmd+Tab 呼出延迟的主要来源）。
        // 开关开启时仅预取 MRU 前 N 个 app（见 maxAXPrefetchCount）——
        // 用户极少通过切换器切到 30 名开外的 app，其离屏窗口不预取可显著
        // 减少跨进程 IPC（80+ app 时从数百次降至 ~60 次）。这些 app 的
        // visible 窗口仍由 SCShareableContent 正常枚举，仅离屏窗口缺失。
        //
        // 注：全屏标记与状态角标**不**额外触发预取——可见窗口的全屏状态由
        // frame 启发式（frame == 屏幕 frame）覆盖，无需 AX；仅在已因其它原因
        // 预取时顺带读取 AXFullScreen（+1 属性/窗口），避免为角标引入每次
        // Cmd+Tab 的额外 IPC（方案 R1）。
        let axSnapshots: [pid_t: AXAppSnapshot]
        if axTrusted && (showMin || showHid) {
            // 用 AppUsageTracker 的 app 级 rank 排序候选 pid，取前 maxAXPrefetchCount。
            // rank(of:) 返回 Int.max 表示无 MRU 记录（从未激活过的 app），排在末尾。
            let tracker = AppUsageTracker.shared
            let sortedPids = candidateApps
                .map(\.processIdentifier)
                .sorted { tracker.rank(of: $0) < tracker.rank(of: $1) }
            let prefetchPids = Array(sortedPids.prefix(Self.maxAXPrefetchCount))
            axSnapshots = await Task.detached(priority: .userInitiated) {
                var map: [pid_t: AXAppSnapshot] = [:]
                for pid in prefetchPids {
                    // showHid=false 时无需 isAppHidden：主循环中 hidden 相关分支
                    //（C2 兜底、C1 占位、.hidden 状态）均被 filter.hiddenWindows != .hide 守卫，
                    // axHidden=false 不影响结果。
                    let hidden = showHid ? Self.isAppHidden(pid) : false
                    var states: [AXWindowState] = []
                    // 与原主循环的 needAX 判断一致：显示最小化 或（显示隐藏且 app 已隐藏）。
                    if showMin || (showHid && hidden) {
                        states = Self.axWindowStates(for: pid)
                    }
                    map[pid] = AXAppSnapshot(isHidden: hidden, states: states)
                }
                return map
            }.value
        } else {
            axSnapshots = [:]
        }

        // 对账清理 MRU 中"窗口已关闭但 app 未退出"的 stale 条目。
        // 移到 AX 预取之后：可以从 axStates 中提取离屏窗口（minimized/hidden）
        // 的 windowID 作为 protectedIDs 传给 pruneStaleWindows，避免隐藏 app 的
        // unmapped 窗口（不在 CGWindowList 中）被误清理 → MRU 排序失效。
        let offScreenWindowIDs: Set<CGWindowID> = {
            var ids = Set<CGWindowID>()
            for snapshot in axSnapshots.values {
                for state in snapshot.states {
                    if let wid = state.info.windowID {
                        ids.insert(wid)
                    }
                }
            }
            return ids
        }()
        // windowID → AXWindowState 索引：可见窗口据此读取全屏标记（方案 2.1 / D6）。
        // 未预取（app 不在 MRU 前 30）或 AX 不支持时查不到 → 退回 frame 启发式。
        var axStateByWindowID: [CGWindowID: AXWindowState] = [:]
        for snapshot in axSnapshots.values {
            for state in snapshot.states {
                if let wid = state.info.windowID, axStateByWindowID[wid] == nil {
                    axStateByWindowID[wid] = state
                }
            }
        }
        // MRU 清理也只在初始快照执行：live refresh 已 debounce 到 250ms，
        // 不必每次再触发一次全量 CGWindowList 查询。
        if refreshFrontmost {
            AppUsageTracker.shared.pruneStaleWindows(protectedIDs: offScreenWindowIDs)
        }

        for runningApp in candidateApps {
            let pid = runningApp.processIdentifier

            let visibleWindows = visibleWindowsByApp[pid] ?? []
            let appName = runningApp.localizedName ?? "Unknown"

            // 用 AX 判断 app 隐藏状态（比 NSRunningApplication.isHidden 更准确）。
            // AX 数据已在上面后台批量预取，此处只读结果，不做同步 IPC。
            let axHidden = axSnapshots[pid]?.isHidden ?? false
            Self.logger.debug("app \(appName, privacy: .public) pid=\(pid): visibleSCWindows=\(visibleWindows.count) axHidden=\(axHidden)")

            // Step 1: 处理 SCShareableContent 返回的 visible 窗口
            var hasVisibleItem = false
            // 过滤弹出层 UI（Edge 地址栏下拉、IME 候选框、菜单、tooltip 等）。
            // 多信号检测，任一命中即判为弹出层：
            //
            // 信号 1：kCGWindowLayer 超出 [0, 8] → 弹出层/系统 UI。
            //   macOS 窗口层级语义（CGWindowLevel.h）：
            //   layer 0  kCGNormalWindowLevel      普通文档窗口
            //   layer 3  kCGFloatingWindowLevel    浮动面板——大量设置窗/
            //            工具面板在这一层（NSPanel floatingPanel），
            //            Mission Control 会显示，必须纳入。
            //   layer 8  kCGModalPanelWindowLevel  模态面板——另一类设置窗/
            //            对话框（如部分 app 的偏好设置），Mission Control
            //            同样显示，必须纳入。
            //   layer 19+ utility/dock/menubar/status/popup：Dock(20)、
            //            菜单栏(24)、状态栏(25)、弹出菜单(101)、tooltip、
            //            IME 候选框等——Cmd+Tab/Mission Control 均不显示，排除。
            //   SCWindow.windowID 与 kCGWindowNumber 是同一个 WindowServer ID，
            //   可直接匹配，开销极低。
            //
            // 信号 2：frame 被同 app 更大窗口完全包含 → 弹出层。
            //   Edge/Chrome 地址栏下拉（omnibox popup）是主窗口的子窗口，
            //   kCGWindowLayer 为 0，但 frame 完全落在主窗口内。
            //
            // 信号 3：无标题 且与同 app 更大窗口重叠面积 ≥60% → 弹出层。
            //   覆盖"半包含"场景：窗口较矮时地址栏下拉会从窗口底边探出
            //   （完全包含判定失败）；JetBrains IDE 的补全/文档弹窗也是
            //   layer 0、无标题、与编辑器窗口部分重叠的重量级窗口。
            //   合法文档窗口几乎都有标题，误伤风险低。
            let largeWindows = visibleWindows.filter {
                $0.frame.width >= 400 && $0.frame.height >= 300
            }
            var demotedVisibleIDs: Set<CGWindowID> = []
            let validVisibleWindows = visibleWindows.filter { window in
                guard window.frame.width >= 80 && window.frame.height >= 80 else { return false }
                // 信号 1：层级超出 [0, 8]（normal/floating/modalPanel）是弹出层
                // 或系统 UI。layerMap 缺省（CGWindowList 未返回）时不按层级过滤。
                if let layer = layerMap[window.windowID], layer < 0 || layer > 8 {
                    Self.logger.debug("  filtered out by layer=\(layer, privacy: .public): title=\(window.title ?? "nil", privacy: .public)")
                    return false
                }
                // 空间判定（方案 D5）：优先用 SkyLight 的 Space 成员关系；无 Space
                // 记录时退回 CGWindowList 在屏集合；两者都无信号时视为「空间未知」
                //（nil）→ 不参与空间过滤，避免 SkyLight 失效时列表被清空。
                let isCurrentSpace = currentSpaceState(for: window)
                // 全屏判定：优先 AX `AXFullScreen`（已预取），缺失时退回 frame 启发式。
                let isFullscreenWindow = axStateByWindowID[window.windowID]?.isFullscreen
                    ?? isFullscreenFrame(window.frame)
                let decision = WindowFilterResolver.decide(
                    WindowFilterInput(isVisible: true,
                                      isMinimized: false,
                                      isHidden: false,
                                      isCurrentSpace: isCurrentSpace,
                                      isFullscreen: isFullscreenWindow),
                    minimizedWindows: filter.minimizedWindows,
                    hiddenWindows: filter.hiddenWindows,
                    fullscreenWindows: filter.fullscreenWindows,
                    spacesToShow: filter.spacesToShow
                )
                if decision == .hide {
                    Self.logger.debug("  filtered out by visibility policy: title=\(window.title ?? "nil", privacy: .public)")
                    return false
                }
                if decision == .showAtEnd {
                    demotedVisibleIDs.insert(window.windowID)
                }
                let windowArea = window.frame.width * window.frame.height
                // 比 window 更大的同 app 窗口（等大的不算，避免两个主窗口互判）
                let biggerWindows = largeWindows.filter {
                    $0.windowID != window.windowID
                        && $0.frame.width * $0.frame.height > windowArea
                }
                // 信号 2：被更大窗口完全包含
                let isContained = biggerWindows.contains { $0.frame.contains(window.frame) }
                if isContained {
                    Self.logger.debug("  filtered out as contained popup: title=\(window.title ?? "nil", privacy: .public)")
                    return false
                }
                // 信号 3：无标题 + 与更大窗口高重叠（探出边界的下拉/补全弹窗）
                let hasTitle = !(window.title?.isEmpty ?? true)
                if !hasTitle {
                    let isOverlappingPopup = biggerWindows.contains { main in
                        let overlap = main.frame.intersection(window.frame)
                        guard !overlap.isNull else { return false }
                        return (overlap.width * overlap.height) / windowArea >= 0.6
                    }
                    if isOverlappingPopup {
                        Self.logger.debug("  filtered out as untitled overlapping popup for app \(appName, privacy: .public)")
                        return false
                    }
                }
                return true
            }

            for window in validVisibleWindows {
                hasVisibleItem = true
                let title = window.title.flatMap { $0.isEmpty ? nil : $0 } ?? appName
                let windowAppName = window.owningApplication?.applicationName ?? appName
                let cachedImage = WindowPreviewCache.shared.image(for: window.windowID, pid: pid)
                let isFocusedWindow = (focusedWindowID == window.windowID)
                let windowSpaceIDs = spaceMap[window.windowID] ?? []
                items.append(WindowItem(
                    id: window.windowID,
                    pid: pid,
                    appName: windowAppName,
                    bundleIdentifier: runningApp.bundleIdentifier,
                    appIcon: runningApp.icon,
                    title: title,
                    frame: window.frame,
                    scWindow: window,
                    windowState: .visible,
                    isActiveWindow: isFocusedWindow,
                    initialImage: cachedImage,
                    spaceIDs: windowSpaceIDs,
                    spaceNumber: spaceNumber(for: windowSpaceIDs),
                    isFullscreen: axStateByWindowID[window.windowID]?.isFullscreen
                        ?? isFullscreenFrame(window.frame),
                    isOnCurrentSpace: currentSpaceState(for: window) ?? true
                ))
                addedWindowIDs.insert(window.windowID)
            }
            // `.atEnd` 降级的可见窗口登记到全局降级集合（供排序键使用）。
            demotedIDs.formUnion(demotedVisibleIDs)

            // Step 2: 通过 AX 获取离屏窗口（minimized / hidden）
            // SCShareableContent 不返回 minimized 窗口，hidden app 的窗口也可能不返回。
            // AX 是离屏窗口的唯一数据源。
            // AX 数据已在上面后台批量预取：未授权（axSnapshots 为空）或无需 AX
            // （开关未开）时 states 为空，循环自然不执行——语义与原
            // guard axTrusted / needAX 一致。
            let axStates = axSnapshots[pid]?.states ?? []
            Self.logger.debug("  axWindowStates: count=\(axStates.count)")

            for state in axStates {
                let info = state.info
                // 用 windowID 去重（如果有的话）
                if let wid = info.windowID, addedWindowIDs.contains(wid) { continue }

                // 判断窗口状态：优先按窗口自身的 isMinimized 分类，
                // 再判断 app 级 hidden。这样隐藏 app 内的最小化窗口仍归为
                // .minimized（受 minimizedWindows 控制），而非被强制归为
                // .hidden（受 hiddenWindows 控制）——用户开了"显示最小化窗口"
                // 但未开"显示隐藏窗口"时能看到隐藏 app 内的最小化窗口。
                let windowState: WindowState
                if state.isMinimized {
                    windowState = .minimized
                } else if axHidden {
                    windowState = .hidden
                } else if filter.hiddenWindows != .hide,
                          let wid = info.windowID,
                          !addedWindowIDs.contains(wid),
                          !onscreenWindowIDs.contains(wid) {
                    // C2 兜底：isAppHidden 误判（kAXHiddenAttribute 失败）时，
                    // 窗口既非 minimized 也非 hidden。若该窗口有真实 windowID、
                    // SC 未返回（不在 addedWindowIDs）且不在屏幕上
                    // （CGWindowList 无此 ID 或 onscreen == false）→ 确为离屏窗口，
                    // 归为 .hidden 而非直接跳过，保证隐藏 app 的窗口仍可显示。
                    //
                    // P2: 其他 Space 的窗口（全屏 Space 2 等）同样满足上述条件，
                    // 但语义不是 hidden——SkyLight spaceMap 显示它注册在非当前
                    // 可见 Space 时跳过，不再误标 .hidden。spaceMap 缺失
                    // （SkyLight 不可用）时维持原兜底行为。
                    if !visibleSpaceIDs.isEmpty,
                       let windowSpaces = spaceMap[wid],
                       !windowSpaces.isEmpty,
                       windowSpaces.intersection(visibleSpaceIDs).isEmpty {
                        continue
                    }
                    windowState = .hidden
                } else {
                    // AX 返回的窗口既不是 minimized 也不是 hidden——可能是 visible
                    // 但 SCShareableContent 没返回（罕见）。跳过避免重复。
                    continue
                }

                let title = info.title.isEmpty ? appName : info.title
                // 如果有 windowID 用 windowID，否则用 pid + title + windowIndex 哈希生成降级 ID
                let itemID: CGWindowID
                if let wid = info.windowID {
                    itemID = wid
                } else {
                    // 高位标记 0xF0000000：避开系统分配的真实 windowID 区段。
                    // 否则降级 ID 理论上可能与其他窗口的真实 ID 碰撞，导致
                    // WindowActivator 按 AXWindowID 精确匹配到错误窗口
                    //（close 会误关未保存文档）。配合 hasRealWindowID=false，
                    // Activator 对此类 item 跳过精确匹配、直接走 frame 兜底。
                    itemID = Self.fallbackWindowID(
                        pid: pid,
                        title: title,
                        windowIndex: info.windowIndex
                    )
                }

                // 根据呈现方式过滤。离屏窗口空间未知（isCurrentSpace: nil，不参与
                // 空间过滤，见方案 D5）；用已解析的 windowState 反推 isMinimized /
                // isHidden，保证 C2 兜底归为 .hidden 的窗口也受 hiddenWindows 控制。
                let decision = WindowFilterResolver.decide(
                    WindowFilterInput(isVisible: false,
                                      isMinimized: windowState == .minimized,
                                      isHidden: windowState == .hidden,
                                      isCurrentSpace: nil),
                    minimizedWindows: filter.minimizedWindows,
                    hiddenWindows: filter.hiddenWindows,
                    fullscreenWindows: filter.fullscreenWindows,
                    spacesToShow: filter.spacesToShow
                )
                guard decision != .hide else { continue }
                if decision == .showAtEnd { demotedIDs.insert(itemID) }

                items.append(WindowItem(
                    id: itemID,
                    pid: pid,
                    appName: appName,
                    bundleIdentifier: runningApp.bundleIdentifier,
                    appIcon: runningApp.icon,
                    title: title,
                    frame: info.frame,
                    scWindow: nil,  // 离屏窗口无 SCWindow
                    windowState: windowState,
                    isActiveWindow: false,
                    initialImage: nil,
                    hasRealWindowID: info.windowID != nil,
                    spaceIDs: [],
                    spaceNumber: nil,
                    isFullscreen: state.isFullscreen,
                    isOnCurrentSpace: true
                ))
                if let wid = info.windowID {
                    addedWindowIDs.insert(wid)
                }
                hasVisibleItem = true
            }

            // C1: 隐藏 app 但 AX 枚举不到任何窗口（kAXWindowsAttribute 失败/空，
            // 部分 app 隐藏时从 AX 树移除窗口）时，生成 app 级占位条目（显示
            // 应用图标），保证用户仍能看到该 app 并切换过去（unhide + activate）。
            // 仅当 hiddenWindows != .hide、app 确为 hidden、且该 app 无任何条目时兜底，
            // 避免与正常条目重复。
            if filter.hiddenWindows != .hide, filter.showWindowless, axHidden, !hasVisibleItem {
                var hasher = Hasher()
                hasher.combine(pid)
                let placeholderID = 0xF0000000
                    | (CGWindowID(truncatingIfNeeded: hasher.finalize()) & 0x0FFFFFFF)
                Self.logger.debug("  app-level placeholder for hidden app \(appName, privacy: .public) (no AX windows)")
                items.append(WindowItem(
                    id: placeholderID,
                    pid: pid,
                    appName: appName,
                    bundleIdentifier: runningApp.bundleIdentifier,
                    appIcon: runningApp.icon,
                    title: appName,
                    frame: .zero,
                    scWindow: nil,
                    windowState: .hidden,
                    isActiveWindow: false,
                    initialImage: nil,
                    hasRealWindowID: false
                ))
            }
        }

        Self.logger.debug("snapshot total items: \(items.count)")

        // 应用范围过滤：仅活跃/非活跃，或光标下的窗口/应用（方案 1.5(b)）。
        if filter.appsToShow != .all {
            let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
            items = items.filter { item in
                switch filter.appsToShow {
                case .all: return true
                case .active: return item.pid == frontmostPID
                case .nonActive: return item.pid != frontmostPID
                case .underCursor:
                    // 仅保留光标所在的可见窗口（frame 包含光标）。
                    guard !item.isOffScreen, item.frame != .zero,
                          let point = mouseAppKitPoint else { return false }
                    return item.frame.contains(point)
                case .appUnderCursor:
                    // 仅保留光标所在窗口所属应用的窗口。
                    guard let pid = pidUnderCursor else { return false }
                    return item.pid == pid
                }
            }
        }

        // 屏幕范围过滤：仅切换器所在屏幕上的窗口。
        if filter.screensToShow == .showingSwitcher,
           let screenFrame = preferredScreenFrame {
            items = items.filter { item in
                item.frame == .zero || item.frame.intersects(screenFrame)
            }
        }

        // Sort by most-recently-focused (per-window MRU) — mirrors Windows Alt+Tab.
        // Off-screen windows always sort to the END.
        let sortKeys = items.map { item in
            WindowSortKey(
                id: item.id,
                pid: item.pid,
                isOffScreen: item.isOffScreen,
                windowRank: AppUsageTracker.shared.rank(ofWindow: item.id),
                appRank: AppUsageTracker.shared.rank(of: item.pid),
                title: item.title,
                appName: item.appName,
                isDemoted: demotedIDs.contains(item.id),
                spaceNumber: item.spaceNumber
            )
        }
        let sortedIndices = WindowOrderResolver.sortedIndices(
            sortKeys,
            order: filter.windowOrder
        )
        items = sortedIndices.map { items[$0] }

        // 每个应用仅显示主窗口：保留排序后每个应用的第一项。
        if filter.showMainWindowOnly {
            var seenPIDs = Set<pid_t>()
            items = items.filter { item in
                if seenPIDs.contains(item.pid) { return false }
                seenPIDs.insert(item.pid)
                return true
            }
        }

        // 近似 Tab 分组：同一应用的同标题窗口合并为一个条目。公开 API 下
        // 无法可靠读取 AXTabGroup，因此以 pid+title 作为分组键。
        if filter.tabGrouping == .singleWindow {
            var seenTitles = Set<String>()
            items = items.filter { item in
                let key = "\(item.pid):\(item.title)"
                if seenTitles.contains(key) { return false }
                seenTitles.insert(key)
                return true
            }
        }
        return items
    }

    // MARK: - CGWindowList helpers

    /// 一次 CGWindowList 查询同时构建 layerMap（windowID→层级）、onscreenIDs
    /// （屏幕上可见的 windowID 集合）与 frontToBack（前→后有序窗口条目，供
    /// 「光标下」判定）。合并原来两次 .optionOnScreenOnly + .optionAll 调用，
    /// 减少跨进程 IPC。
    /// 调用方保留 layer [0, 8]：0 = 普通文档窗口，3 = 浮动面板（设置/工具面板），
    /// 8 = 模态面板（设置/对话框）——与 Mission Control 可见范围一致；
    /// ≥19 为 utility/dock/menubar/status/popup 层，被过滤。
    /// P1-31: 纯 CGWindowList 解析（无实例状态），标 nonisolated static 供
    /// Task.detached 后台执行，避免同步 IPC 阻塞主线程。
    nonisolated private static func windowLayerAndOnscreenMaps() -> (
        layerMap: [CGWindowID: Int],
        onscreenIDs: Set<CGWindowID>,
        frontToBack: [OnScreenWindowRef]
    ) {
        guard let array = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return ([:], [], [])
        }
        var layerMap: [CGWindowID: Int] = [:]
        var onscreenIDs: Set<CGWindowID> = []
        var frontToBack: [OnScreenWindowRef] = []
        for info in array {
            guard let windowNumber = info[kCGWindowNumber as String] as? Int else { continue }
            let id = CGWindowID(windowNumber)
            let layer = info[kCGWindowLayer as String] as? Int
            if let layer {
                layerMap[id] = layer
            }
            let isOnscreen = (info[kCGWindowIsOnscreen as String] as? Bool) == true
            if isOnscreen {
                onscreenIDs.insert(id)
            }
            // 只把在屏窗口计入 frontToBack：CGWindowList 顺序即前→后，
            // 光标下判定只需在屏幕上真实占位的窗口。
            // bounds 为 Quartz 坐标（主屏左上原点、y 向下）的字典值。
            if isOnscreen,
               let layer,
               let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
               let bounds = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
               let pidNumber = info[kCGWindowOwnerPID as String] as? Int,
               let alpha = info[kCGWindowAlpha as String] as? Double {
                frontToBack.append(OnScreenWindowRef(
                    pid: pid_t(pidNumber),
                    layer: layer,
                    alpha: alpha,
                    bounds: bounds
                ))
            }
        }
        return (layerMap, onscreenIDs, frontToBack)
    }

    // MARK: - AX helpers

    /// 通过 AX 判断 app 是否被隐藏（Cmd+H）。
    /// kAXHiddenAttribute 是 application element 的属性，返回 Bool。
    /// AX 查询失败时回退到 NSRunningApplication.isHidden（系统级 API，
    /// 直接反映 Cmd+H 状态，不依赖 AX），避免误判导致隐藏窗口不可见。
    nonisolated private static func isAppHidden(_ pid: pid_t) -> Bool {
        let axApp = AXUIElementCreateApplication(pid)
        var hiddenRef: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(axApp,
                                                    kAXHiddenAttribute as CFString,
                                                    &hiddenRef)
        guard result == .success, let hiddenRef else {
            Self.logger.debug("isAppHidden: kAXHiddenAttribute query failed for pid=\(pid), error=\(result.rawValue), fallback to NSRunningApplication")
            return NSRunningApplication(processIdentifier: pid)?.isHidden ?? false
        }
        return (hiddenRef as? NSNumber)?.boolValue ?? false
    }

    /// 通过 AX 获取 app 的所有窗口及其 minimized 状态。
    /// 合并了原来的 minimizedWindows / allAXWindows / minimizedWindowIDs 三个方法。
    nonisolated private static func axWindowStates(for pid: pid_t) -> [AXWindowState] {
        guard let windows = axWindows(for: pid) else { return [] }
        var result: [AXWindowState] = []
        for (windowIndex, window) in windows.enumerated() {
            guard let info = axWindowInfo(for: window, windowIndex: windowIndex) else { continue }
            var minimizedRef: CFTypeRef?
            let minResult = AXUIElementCopyAttributeValue(window,
                                                           kAXMinimizedAttribute as CFString,
                                                           &minimizedRef)
            let isMinimized = (minResult == .success) && ((minimizedRef as? NSNumber)?.boolValue == true)
            if minResult != .success {
                Self.logger.debug("axWindowStates: kAXMinimizedAttribute query failed, error=\(minResult.rawValue)")
            }
            // 全屏状态：kAXFullScreenAttribute 未导出常量，用字面量 "AXFullScreen"。
            var fsRef: CFTypeRef?
            let fsResult = AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fsRef)
            let isFullscreen = (fsResult == .success) && ((fsRef as? NSNumber)?.boolValue == true)
            result.append(AXWindowState(info: info, isMinimized: isMinimized, isFullscreen: isFullscreen))
        }
        return result
    }

    /// AX kAXWindowsAttribute 返回的窗口列表（[AXUIElement]）。
    nonisolated private static func axWindows(for pid: pid_t) -> [AXUIElement]? {
        let axApp = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(axApp,
                                                    kAXWindowsAttribute as CFString,
                                                    &windowsRef)
        guard result == .success else {
            Self.logger.debug("axWindows: kAXWindowsAttribute failed for pid=\(pid), error=\(result.rawValue)")
            return nil
        }
        guard let windows = windowsRef as? [AXUIElement] else {
            Self.logger.debug("axWindows: windowsRef is not [AXUIElement] for pid=\(pid)")
            return nil
        }
        return windows
    }

    /// 从 AXUIElement 提取窗口信息（windowID / title / frame）。
    /// windowID 可为 nil（某些 app 不支持 AXWindowID 属性）。
    nonisolated private static func axWindowInfo(for window: AXUIElement, windowIndex: Int) -> AXWindowInfo? {
        // 获取 windowID（可能不被某些 app 支持）
        var idRef: CFTypeRef?
        let idResult = AXUIElementCopyAttributeValue(window, "AXWindowID" as CFString, &idRef)
        let windowID: CGWindowID? = {
            guard idResult == .success, let idNumber = idRef as? NSNumber else {
                Self.logger.debug("axWindowInfo: AXWindowID not supported (error=\(idResult.rawValue)), using hash fallback")
                return nil
            }
            return CGWindowID(idNumber.uint32Value)
        }()

        // 获取标题
        var titleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef)
        let title = (titleRef as? String) ?? ""

        // 获取 frame（position + size）
        // 用 CFGetTypeID 运行时类型检查 + as!：as? 对 CF 类型会被编译器拒绝，
        // 纯 as! 不做运行时类型验证，个别 app 返回非 AXValue 类型会崩溃。
        // CFGetTypeID 预检查后 as! 安全（类型已验证）。
        var position = CGPoint.zero
        var posRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
           let value = posRef,
           CFGetTypeID(value) == AXValueGetTypeID() {
            let axVal = value as! AXValue
            AXValueGetValue(axVal, .cgPoint, &position)
        }
        var size = CGSize.zero
        var sizeRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
           let value = sizeRef,
           CFGetTypeID(value) == AXValueGetTypeID() {
            let axVal = value as! AXValue
            AXValueGetValue(axVal, .cgSize, &size)
        }

        return AXWindowInfo(
            windowID: windowID,
            title: title,
            frame: CGRect(origin: position, size: size),
            windowIndex: windowIndex
        )
    }

    /// Stable fallback identity for windows whose app does not expose
    /// AXWindowID. Index-based so two same-title windows do not collide, and
    /// deliberately independent of mutable global ordering (`items.count`) that
    /// would change the ID between snapshots.
    nonisolated static func fallbackWindowID(pid: pid_t, title: String, windowIndex: Int) -> CGWindowID {
        var hasher = Hasher()
        hasher.combine(pid)
        hasher.combine(title)
        hasher.combine(windowIndex)
        return 0xF0000000
            | (CGWindowID(truncatingIfNeeded: hasher.finalize()) & 0x0FFFFFFF)
    }

}
