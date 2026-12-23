import AppKit
import Combine
import SwiftUI

/// Owns the `OverlayPanel` and drives its contents (window list, selection).
/// `AppCoordinator` calls into this to present/dismiss the switcher.
@MainActor
final class OverlayPanelController: ObservableObject {
    @Published var items: [WindowItem] = []
    private var allItems: [WindowItem] = []
    // didSet 统一触发 notifySelectionChanged，避免直接赋值绕过 live stream 切换。
    // next()/prev()/removeItem() 中不再显式调用 notifySelectionChanged()。
    @Published var selectedIndex: Int = 0 {
        didSet { notifySelectionChanged() }
    }
    @Published var previewSize: AppSettings.PreviewSize = .small
    @Published var mouseHoverSelects = false
    @Published var switcherStyle: AppSettings.SwitcherStyle = .thumbnails
    /// 缩略图状态角标总开关（Space 编号 / 隐藏 / 全屏 / 最小化）。
    @Published var showStatusBadges = true
    /// 标题省略位置。
    @Published var titleTruncation: AppSettings.SwitcherTitleTruncation = .end
    /// 是否显示大预览面板（悬停/选中窗口时跟随）。
    @Published var previewEnabled = false
    /// Which screen the panel appears on (set per presentation from
    /// AppSettings.displayTarget).
    private var displayTarget: AppSettings.DisplayTarget = .active

    private let panel = OverlayPanel()
    private var hostingController: NSHostingController<SwitcherOverlayView>?
    /// 大预览面板：仅承载图片，`ignoresMouseEvents` 避免吞掉切换器附近的点击。
    private let previewPanel: SwitcherPreviewPanel = {
        let panel = SwitcherPreviewPanel()
        panel.ignoresMouseEvents = true
        return panel
    }()
    private var previewHosting: NSHostingController<SwitcherPreviewView>?
    // 点击面板外部关闭切换器——否则切换器会常驻遮挡其他窗口。
    private var globalMonitor: Any?
    /// 切换器打开时检测 AX 权限是否被撤销。AX 失效后 CGEventTap 被系统禁用，
    /// 键盘事件不再到达 handleKeyDown，用户按 Esc 无效。此定时器在 AX 失效时
    /// 自动调用 onDismiss 关闭切换器，避免键盘卡死。
    private var axWatchTimer: Timer?

    init() {
        // 注册 panel 到 HotkeyManager，使 isSwitcherOpen 计算属性能直接
        // 反映 panel.isVisible，消除手动同步导致的状态不一致。
        HotkeyManager.shared.setSwitcherPanel(panel)
    }

    /// Set by `AppCoordinator` so clicks can activate the target window.
    var onActivateItem: ((WindowItem) -> Void)?
    var onWindowAction: ((WindowItem, WindowControlAction) -> Void)?
    /// Set by `AppCoordinator` so selection changes trigger live stream switch.
    var onSelectChanged: ((WindowItem?) -> Void)?
    /// 点击面板外部时由 AppCoordinator 执行完整关闭流程（停 capture、清
    /// activeShortcut）。不能只调 dismiss——会漏掉 AppCoordinator 的清理。
    var onDismiss: ((String) -> Void)?
    private var presentedAt: TimeInterval?
    private var retriedPresentation = false

    static func shouldDismiss(click: TimeInterval, presentedAt: TimeInterval?,
                              location: CGPoint, frame: CGRect) -> Bool {
        guard let presentedAt, click >= presentedAt else { return false }
        return !frame.contains(location)
    }

    var selectedItem: WindowItem? {
        guard items.indices.contains(selectedIndex) else { return nil }
        return items[selectedIndex]
    }

    /// True if the overlay panel is currently on screen.
    var isPresented: Bool { panel.isVisible }

    func present(with items: [WindowItem],
                 previewSize: AppSettings.PreviewSize,
                 displayTarget: AppSettings.DisplayTarget,
                 mouseHoverSelects: Bool,
                 switcherStyle: AppSettings.SwitcherStyle,
                 showStatusBadges: Bool,
                 titleTruncation: AppSettings.SwitcherTitleTruncation,
                 previewEnabled: Bool) {
        let interval = InteractionTrace.begin("SwitcherPresent")
        defer { InteractionTrace.end("SwitcherPresent", interval) }
        allItems = items
        self.items = items
        self.mouseHoverSelects = mouseHoverSelects
        self.switcherStyle = switcherStyle
        self.previewSize = previewSize
        self.displayTarget = displayTarget
        self.showStatusBadges = showStatusBadges
        self.titleTruncation = titleTruncation
        self.previewEnabled = previewEnabled
        // isSwitcherOpen 现在是计算属性，直接反映 panel.isVisible，
        // 无需手动设置。orderFrontRegardless 后自动变为 true。

        // 复用 hostingController：首次 present 时创建并 attach 到 panel，
        // 后续 present 只更新 @Published 属性（items/selectedIndex 等），
        // SwitcherOverlayView 通过 controller 引用自动响应变化。
        // 避免每次 Cmd+Tab 重建 SwiftUI 视图树造成的首帧延迟。
        if hostingController == nil {
            let view = SwitcherOverlayView(
                controller: self,
                onActivate: { [weak self] index in self?.activate(at: index) },
                onSelect: { [weak self] index in self?.select(at: index) },
                onWindowAction: { [weak self] item, action in
                    self?.onWindowAction?(item, action)
                }
            )
            let hosting = NSHostingController(rootView: view)
            hosting.view.wantsLayer = true
            // 多层面设透明，彻底消除 hosting.view 默认不透明背景色：
            // - layer?.isOpaque=false 告诉 Core Graphics 此 layer 有 alpha 通道
            // - layer?.backgroundColor=nil 比设 clear 更彻底，不留任何填充色
            // NSView.isOpaque 是只读的（NSHostingController.view 是私有子类），
            // 但 layer 层面设透明已足够——AppKit 的不透明绘制由 layer 主导。
            hosting.view.layer?.isOpaque = false
            hosting.view.layer?.backgroundColor = nil
            // 圆角与 SwiftUI 背景一致（24pt），masksToBounds 裁掉圆角外的内容。
            hosting.view.layer?.cornerRadius = 24
            hosting.view.layer?.masksToBounds = true
            self.hostingController = hosting
            panel.contentViewController = hosting
        }

        positionPanel()
        retriedPresentation = false
        presentedAt = ProcessInfo.processInfo.systemUptime
        panel.orderFrontRegardless()
        // 同步 event tap 路由镜像：面板已可见，tap 线程需将该会话路由到主线程。
        HotkeyManager.shared.syncSwitcherVisibility()
        // Make the panel key so it accepts mouse clicks immediately (first click
        // works without needing to click twice).
        // 注意：不能用 NSApp.activate()——它会把 EasyMacTool 变成前台 app，
        // 原 frontmostApp 被顶下去，导致 WindowActivator 激活目标窗口时
        // AX 调用混乱、两种 releaseBehavior 模式都卡死。
        // nonactivatingPanel + makeKey() 已经能让 panel 接收点击事件。
        panel.makeKey()
        installDismissMonitor()
        startAXWatchTimer()
        updatePreviewPanel()
    }

    func dismiss() {
        presentedAt = nil
        if let monitor = globalMonitor {
            NSEvent.removeMonitor(monitor)
            globalMonitor = nil
        }
        axWatchTimer?.invalidate()
        axWatchTimer = nil
        panel.orderOut(nil)
        previewPanel.orderOut(nil)
        // isSwitcherOpen 现在是计算属性，orderOut 后自动变为 false。
        HotkeyManager.shared.syncSwitcherVisibility()
        HotkeyManager.shared.resetActiveShortcut()
        allItems = []
        items = []
        selectedIndex = 0
        // 不释放 hostingController —— 复用，下次 present 时不再重建视图树
    }

    /// Replaces the unfiltered window set after a live refresh, preserving the
    /// current selected item.
    func replaceAllItems(_ items: [WindowItem]) {
        let selectedID = selectedItem?.id
        allItems = items
        self.items = items
        if let selectedID, let index = items.firstIndex(where: { $0.id == selectedID }) {
            selectedIndex = index
        } else {
            selectedIndex = 0
        }
        // P1-30: live refresh 后窗口数可能增减，新增行使 FlowLayout 多排
        // 一行，但面板高度仍按 present 时的行数 → 新行被
        // hosting.view 的 masksToBounds 裁剪，可见不可点。重新走
        // positionPanel：行数不变时写入相同 frame 无副作用；变化时
        // 重算尺寸并保持居中。
        positionPanel()
    }

    /// 点击面板外部（鼠标按下事件发生在 panel frame 之外）时关闭切换器。
    /// 避免切换器常驻遮挡其他窗口/应用。
    private func installDismissMonitor() {
        // 幂等守卫：若已有 monitor 在监听，直接返回，避免连续 present()
        // 覆盖旧 monitor 引用导致 NSEvent monitor 永久泄漏。
        if globalMonitor != nil { return }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] event in
            // AppKit delivers global monitor callbacks on the main thread. Check
            // the original click, not the pointer position in a later session.
            MainActor.assumeIsolated {
                guard let self, self.panel.isVisible,
                      Self.shouldDismiss(click: event.timestamp, presentedAt: self.presentedAt,
                                         location: event.locationInWindow, frame: self.panel.frame) else { return }
                self.onDismiss?("点击面板外部")
            }
        }
    }

    /// 启动 AX 权限监控定时器：切换器打开期间若 AX 被撤销，CGEventTap 失效，
    /// 键盘事件不再到达 handleKeyDown，用户无法用 Esc 关闭切换器。此定时器
    /// 每 1s 检查 isTrusted，失效时通过 onDismiss 自动关闭切换器。
    /// 用 Timer + RunLoop.main.add(.common) 替代 Timer.scheduledTimer：
    /// 后者仅加入 .default 模式，NSMenu 模态会话（如右键上下文菜单）期间
    /// 不触发，导致切换器打开期间右键菜单时 AX 撤销检测停滞，键盘锁死。
    private func startAXWatchTimer() {
        axWatchTimer?.invalidate()
        let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let started = self.presentedAt else { return }
                guard AccessibilityChecker.isTrusted else {
                    self.onDismiss?("辅助功能权限失效")
                    return
                }
                guard !self.panel.isVisible else { return }
                // Explicit dismissals invalidate this timer. Recover once if
                // AppKit ordered the panel out while the session was starting.
                guard HotkeyManager.shared.mousePanelHeld, !self.retriedPresentation,
                      ProcessInfo.processInfo.systemUptime - started < 2,
                      !NSApp.isHidden, !self.items.isEmpty else {
                    self.onDismiss?("面板已被系统隐藏")
                    return
                }
                self.retriedPresentation = true
                self.panel.orderFrontRegardless()
                self.panel.makeKey()
                HotkeyManager.shared.syncSwitcherVisibility()
                if self.panel.isVisible {
                    MouseCenter.shared.reportPanel("面板被隐藏后已恢复")
                } else {
                    self.onDismiss?("系统未能显示面板")
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        axWatchTimer = t
    }

    func next() {
        guard !items.isEmpty else { return }
        if let next = SelectionResolver.nextIndex(
            current: selectedIndex,
            count: items.count,
            direction: 1
        ) {
            selectedIndex = next
        }
    }

    func prev() {
        guard !items.isEmpty else { return }
        if let previous = SelectionResolver.nextIndex(
            current: selectedIndex,
            count: items.count,
            direction: -1
        ) {
            selectedIndex = previous
        }
    }

    /// 从 items 列表移除已关闭/最小化的窗口并调整选中索引。
    /// 用于 .close/.minimize 后立即更新列表，避免用户继续 Tab 切到
    /// 已关闭的窗口（激活失败）。Windows Alt+Tab 也是立即移除。
    /// 移除后 selectedIndex 自动夹紧到有效范围；若列表变空则关闭切换器。
    func removeItem(_ item: WindowItem) {
        allItems.removeAll { $0.id == item.id }
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items.remove(at: idx)
        if items.isEmpty {
            // 所有窗口都关闭/最小化：关闭切换器
            onDismiss?("最后一个窗口已移除")
            return
        }
        if let adjusted = SelectionResolver.indexAfterRemoval(
            current: selectedIndex,
            removedIndex: idx,
            countAfterRemoval: items.count
        ) {
            selectedIndex = adjusted
        }
    }

    /// Mouse-click activation: select then commit (activate the window).
    func activate(at index: Int) {
        guard items.indices.contains(index) else { return }
        selectedIndex = index
        let item = items[index]
        onActivateItem?(item)
    }

    /// Moves keyboard selection without committing. Used by hover auto-select.
    func select(at index: Int) {
        guard items.indices.contains(index) else { return }
        selectedIndex = index
    }

    /// Notifies AppCoordinator that the selected window changed, so the live
    /// stream can switch to the newly selected window. Also refreshes the
    /// large preview panel to follow the current selection.
    private func notifySelectionChanged() {
        onSelectChanged?(selectedItem)
        updatePreviewPanel()
    }

    // MARK: - Large preview panel

    /// 把当前选中窗口的预览推给大预览面板；无选中项或功能关闭时隐藏面板。
    private func updatePreviewPanel() {
        guard previewEnabled, let item = selectedItem else {
            previewPanel.orderOut(nil)
            return
        }
        if let hosting = previewHosting {
            hosting.rootView = SwitcherPreviewView(item: item,
                                                  showStatusBadges: showStatusBadges)
        } else {
            let hosting = NSHostingController(
                rootView: SwitcherPreviewView(item: item,
                                              showStatusBadges: showStatusBadges)
            )
            hosting.view.wantsLayer = true
            hosting.view.layer?.isOpaque = false
            hosting.view.layer?.backgroundColor = nil
            hosting.view.layer?.cornerRadius = 18
            hosting.view.layer?.masksToBounds = true
            previewPanel.contentViewController = hosting
            previewHosting = hosting
        }
        positionPreviewPanel()
        previewPanel.orderFrontRegardless()
    }

    /// 大预览位置：与切换器面板同屏，放在屏幕中部偏上（切换器居中，
    /// 二者纵向错开避免遮挡），水平居中。屏幕不足以容纳时按比例缩小。
    private func positionPreviewPanel() {
        guard let screen = selectScreen() else { return }
        let screenRect = screen.visibleFrame
        let box = min(640, screenRect.width * 0.6, screenRect.height * 0.45)
        let margin: CGFloat = 48
        let origin = CGPoint(x: screenRect.midX - box / 2,
                             y: screenRect.maxY - box - margin)
        previewPanel.setFrame(NSRect(origin: origin, size: NSSize(width: box, height: box)),
                              display: true)
    }

    // MARK: - Private

    /// Selects the screen the switcher panel appears on, based on the
    /// configured `displayTarget`:
    /// - `.active`:  键盘焦点所在屏（nonactivatingPanel 场景 keyWindow 常为 nil，
    ///                fallback 到鼠标所在屏，再退到最近屏）
    /// - `.mouse`:   the screen under the current mouse cursor
    /// - `.menuBar`: the screen that contains the menu bar (primary display)
    private func selectScreen() -> NSScreen? {
        switch displayTarget {
        case .active:
            // nonactivatingPanel 场景下 NSApp.keyWindow 常为 nil，
            // fallback 到鼠标所在屏（比 NSScreen.main 更接近"活跃屏"）。
            // 鼠标在屏幕缝隙（dead zone）时，用距离最近的屏而非默认主屏——
            // 多屏副屏工作时鼠标可能在两屏交界处，默认主屏会让面板跳到错误屏。
            if let screen = NSApp.keyWindow?.screen { return screen }
            let mouseLocation = NSEvent.mouseLocation
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) {
                return screen
            }
            return nearestScreen(to: mouseLocation) ?? NSScreen.main
        case .mouse:
            let mouseLocation = NSEvent.mouseLocation
            if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) }) {
                return screen
            }
            return nearestScreen(to: mouseLocation) ?? NSScreen.main
        case .menuBar:
            // 主屏幕（含菜单栏）：Apple 文档保证 NSScreen.screens[0] 是主屏。
            return NSScreen.screens.first ?? NSScreen.main
        }
    }

    /// Resolves the screen the switcher will appear on without presenting it.
    /// Used before snapshot so the screen filter can match the same target.
    func preferredScreenFrame(for target: AppSettings.DisplayTarget) -> CGRect? {
        let saved = displayTarget
        displayTarget = target
        let frame = selectScreen()?.frame
        displayTarget = saved
        return frame
    }

    /// 鼠标在屏幕缝隙（dead zone）时，按距离选最近的屏。
    /// 计算鼠标点到每个屏 frame 最近边的距离，取最小值。
    /// 若所有屏距离相同（极罕见），返回首个。
    private func nearestScreen(to point: CGPoint) -> NSScreen? {
        guard !NSScreen.screens.isEmpty else { return nil }
        var best: (screen: NSScreen, distance: CGFloat)?
        for screen in NSScreen.screens {
            let rect = screen.frame
            // 鼠点到 rect 最近点的距离（在 rect 内则距离为 0）
            let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
            let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
            let distance = sqrt(dx * dx + dy * dy)
            if best == nil || distance < best!.distance {
                best = (screen, distance)
            }
        }
        return best?.screen
    }

    private func positionPanel() {
        guard let screen = selectScreen() else { return }
        let screenRect = screen.visibleFrame

        // 与 SwitcherOverlayView/WindowThumbnailCell 一致的布局参数。
        let interCell: CGFloat = DesignTokens.Spacing.md    // FlowLayout spacing
        let outerPadding: CGFloat = DesignTokens.Spacing.lg  // SwitcherOverlayView .padding(20)
        // 外层 padding(12) 已移除（背景直接撑满 hosting.view）。
        let panelPadding: CGFloat = 0
        let cellInnerPadding: CGFloat = 10  // WindowThumbnailCell .padding(10)
        let vStackSpacing: CGFloat = DesignTokens.Spacing.sm // VStack(spacing: 8)
        // 标题行固定为 22pt，与 WindowThumbnailCell 的 title row 一致；
        // 红绿灯按钮只做 overlay，不参与布局，避免悬停/选中时 cell 高度
        // 变化导致 FlowLayout 重排和面板抖动。
        let captionHeight: CGFloat = 22
        // Aurora v2：SwitcherOverlayView 含固定高度的 header（标题+计数）与
        // footer（键盘提示条），面板高度必须预留这两个块——其数值与
        // SwitcherOverlayView.headerBlock/footerBlock 静态常量保持一致。
        let headerBlock = SwitcherOverlayView.headerBlock
        let footerBlock = SwitcherOverlayView.footerBlock

        // 精确计算每个 cell 的实际尺寸（与 WindowThumbnailCell.thumbnailSize 一致）。
        let cells: [CGSize] = items.map { item in
            let thumb = computeThumbnailSize(for: item)
            let cellWidth = thumb.width + cellInnerPadding * 2
            let cellHeight = thumb.height + cellInnerPadding * 2 + vStackSpacing + captionHeight
            return CGSize(width: cellWidth, height: cellHeight)
        }
        guard !cells.isEmpty else { return }

        // 最大可用宽度：屏幕 92%，夹紧非负值防止异常屏幕几何。
        let maxPanelWidth = max(0, screenRect.width * 0.92)
        let maxInnerWidth = maxPanelWidth - outerPadding * 2 - panelPadding * 2

        // 两遍计算：消除 positionPanel 估算宽度与 FlowLayout 实际渲染宽度的不一致。
        //
        // 之前直接用 maxInnerWidth 估算换行，再把面板宽度收口为 contentWidth+padding。
        // 但 FlowLayout 实际拿到的可用宽度 = panelWidth-padding = contentWidth（比 maxInnerWidth 窄，
        // 且零余量）。边界项（如第 6 个 cell）在估算中落在第一行（W6 ≤ maxInnerWidth），
        // 但 FlowLayout 用 subview.sizeThatFits(.unspecified) 重新测量时可能有亚像素差异，
        // 导致 W6+ε > contentWidth → 换到第二行，而面板高度按 1 行算 → 第二行被 masksToBounds 裁掉。
        //
        // 修复：第一遍用 maxInnerWidth 估算得到 contentWidth；第二遍用 contentWidth+safetyMargin
        // 作为换行阈值（与 FlowLayout 实际可用宽度一致），重新算行数和高度。
        // safetyMargin=4 吸收亚像素差异，避免边界项被挤到下一行。

        // 第一遍：用 maxInnerWidth 估算换行，得到 contentWidth
        let rowsPass1 = computeLayoutRows(cells: cells, maxWidth: maxInnerWidth, interCell: interCell)
        let contentWidth = rowsPass1.map { $0.width }.max() ?? 0

        // 面板宽度：contentWidth + padding + safetyMargin（吸收亚像素差异）。
        // Aurora v2：header/footer 需要最小宽度才不拥挤，下限 minPanelWidth。
        let safetyMargin: CGFloat = 4
        let width = min(max(contentWidth + outerPadding * 2 + panelPadding * 2 + safetyMargin,
                            SwitcherOverlayView.minPanelWidth),
                        maxPanelWidth)
        // FlowLayout 实际可用宽度
        let actualInnerWidth = width - outerPadding * 2 - panelPadding * 2

        // 第二遍：用 actualInnerWidth 重新算行（与 FlowLayout 实际渲染一致）
        let rows = computeLayoutRows(cells: cells, maxWidth: actualInnerWidth, interCell: interCell)

        // 面板高度：按第二遍的行数计算，加上 header/footer 固定块。
        let contentHeight = rows.reduce(CGFloat.zero) { partial, row in
            partial + row.height + (partial > 0 ? interCell : 0)
        }
        let heightToFit = max(0, contentHeight + headerBlock + footerBlock + outerPadding * 2 + panelPadding * 2)
        // 硬上限：屏幕高度 95%，避免极端情况超出屏幕。
        let height = max(0, min(heightToFit, max(0, screenRect.height * 0.95)))

        let origin = CGPoint(
            x: screenRect.midX - width / 2,
            y: screenRect.midY - height / 2
        )
        let frame = NSRect(origin: origin, size: NSSize(width: width, height: height))
        panel.setFrame(frame, display: true)
    }

    /// 与 FlowLayout.computeRows 相同的换行逻辑：逐个 cell 尝试放入当前行，
    /// 超过 maxWidth 就换行。提取为独立方法避免 positionPanel 两遍计算重复代码。
    private func computeLayoutRows(cells: [CGSize], maxWidth: CGFloat, interCell: CGFloat)
        -> [(width: CGFloat, height: CGFloat, count: Int)] {
        var rows: [(width: CGFloat, height: CGFloat, count: Int)] = [(0, 0, 0)]
        for cellSize in cells {
            let currentRow = rows[rows.count - 1]
            let candidateWidth = currentRow.width
                + (currentRow.count > 0 ? interCell : 0)
                + cellSize.width
            if candidateWidth > maxWidth, currentRow.count > 0 {
                rows.append((0, 0, 0))
            }
            let rowIdx = rows.count - 1
            if rows[rowIdx].count > 0 {
                rows[rowIdx].width += interCell
            }
            rows[rowIdx].width += cellSize.width
            rows[rowIdx].height = max(rows[rowIdx].height, cellSize.height)
            rows[rowIdx].count += 1
        }
        return rows
    }

    /// 与 WindowThumbnailCell.thumbnailSize 完全一致的缩略图尺寸计算。
    /// 保证 positionPanel 估算的 cell 尺寸与实际渲染一致，避免换行不匹配。
    private func computeThumbnailSize(for item: WindowItem) -> CGSize {
        let maxWidth = previewSize.thumbnailWidth
        let maxHeight = previewSize.thumbnailHeight
        if item.frame == .zero {
            return CGSize(width: maxWidth, height: maxHeight)
        }
        let aspect = max(0.01, item.aspectRatio)
        if aspect >= maxWidth / maxHeight {
            return CGSize(width: maxWidth, height: max(1, maxWidth / aspect))
        } else {
            return CGSize(width: max(1, maxHeight * aspect), height: maxHeight)
        }
    }
}
