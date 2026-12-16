import AppKit
import Combine
import SwiftUI

nonisolated enum ClipboardPreviewGeometry {
    static let heightRatio: CGFloat = 0.8
    static let maximumHeight: CGFloat = 320
    static let preferredMinimumHeight: CGFloat = 160
    static let verticalShadowInset: CGFloat = 24

    static func height(containerHeight: CGFloat) -> CGFloat {
        let safeHeight = max(0, containerHeight - verticalShadowInset * 2)
        guard safeHeight >= preferredMinimumHeight else { return safeHeight }
        return min(max(containerHeight * heightRatio, preferredMinimumHeight),
                   maximumHeight,
                   safeHeight)
    }
}

/// Bottom-of-screen clipboard history panel, Paste-style. A horizontal strip
/// of preview cards. Click a card to copy/restore that clipboard entry.
///
/// Layout: pinned to the bottom of the screen, full width, height = 1/4 of the
/// screen height. Cards scroll horizontally. Esc or click-outside dismisses.
///
/// 性能优化：
/// - `controller` 改用 @ObservedObject，回调通过 controller 方法调用——
///   避免 present 时构造新闭包导致 SwiftUI diff 与重渲染。
/// - `filtered` 缓存到 @State，仅在 query/items/filter 变化时重算，
///   避免每次 body 访问都重过滤（多次访问：isEmpty / count / ForEach）。
struct ClipboardOverlayView: View {
    @ObservedObject var manager: ClipboardManager
    @ObservedObject var controller: ClipboardPanelController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    @State private var query: String = ""
    @State private var hoverID: UUID?
    @State private var activeFilter: ClipboardItem.ContentKind?
    /// 来源 App 过滤（nil = 全部），维度值取 `ClipboardItem.sourceAppBundleID`。
    @State private var activeAppBundleID: String?
    /// 日期过滤（nil = 全部）。
    @State private var activeDateRange: ClipboardDateRange?
    @State private var showFilterMenu: Bool = false
    /// 当前浏览分组（nil = 全部）。
    @State private var activeGroupID: UUID?
    @State private var showNewGroupAlert: Bool = false
    @State private var newGroupName: String = ""
    /// 「新建分组」后要归属的条目（从卡片右键菜单新建时非 nil）。
    @State private var pendingAssignItem: ClipboardItem?
    /// 右键 Tag 操作的目标分组 + 重命名弹窗状态。
    @State private var actionGroup: ClipboardGroup?
    @State private var showRenameGroupAlert: Bool = false
    /// P2: 删除分组二次确认弹窗（actionGroup 持待删分组）。
    @State private var showDeleteGroupAlert: Bool = false
    @State private var renameGroupName: String = ""

    /// 焦点管理：参考 Paste，默认焦点在卡片而非搜索框——这样用户呼出
    /// 面板后即可用 ←/→ 切换卡片、Enter 复制。需要搜索时主动点击搜索框
    /// 或按 ⌘F。Esc 在搜索态返回卡片，在卡片态关闭面板。
    @FocusState private var focusTarget: FocusTarget?

    /// 搜索框视觉展开态。默认展开（面板每次打开也重置为 true）；与键盘焦点
    /// **解耦**——展开不要求聚焦，面板打开时焦点仍留在卡片（←/→ 导航、
    /// Enter 复制不受影响）。Esc 在搜索态收回，⌘F/点击胶囊重新展开。
    @State private var searchExpanded: Bool = true

    /// 过滤菜单内容的实测高度（由 filterMenu 内部 GeometryReader 回写）。
    @State private var filterMenuContentHeight: CGFloat = 0
    /// 整个面板内容的实测高度（由 body 最外层 ZStack 的 background 回写），
    /// 用于把过滤菜单高度限制在面板可见区内。
    @State private var panelContentHeight: CGFloat = 0

    /// 过滤菜单可用最大高度：面板高度减去头部（58）、菜单锚点偏移（53）、
    /// 底部留白（12）等固定占用。实测高度未知（首帧）时回退 240。
    private var filterMenuMaxHeight: CGFloat {
        guard panelContentHeight > 0 else { return 240 }
        return max(120, panelContentHeight - 58 - 53 - 12)
    }

    /// 键盘选中索引：与 focusTarget=.cards 联动，用户可用 ←/→ 切换，
    /// 回车直接复制选中卡片。鼠标 hover 同步更新此索引，使键盘与鼠标
    /// 视觉状态一致。nil 表示无选中（仅当列表为空时）。
    @State private var selectedIndex: Int = 0

    /// 键盘方向键和离散鼠标滚轮触发的滚动目标（nil = 无需滚动）。
    /// hover 改变选中时不更新；目标变化后由 HorizontalWheelScrollView
    /// 以最小距离平滑揭示，避免 hover 与程序化滚动互相争抢。
    @State private var scrollToIndex: Int?
    /// 程序化平滑揭示期间，鼠标可能停在旧卡片上。暂时阻止 hover 回写选择，
    /// 避免它与键盘/滚轮的目标索引互相争抢。
    @State private var isProgrammaticScroll = false

    /// 预览状态：previewItem 非 nil 时弹出放大卡片。previewVisible 驱动
    /// opacity/scale 弹入动画。不改变面板高度——内容过长时由 RTFTextView 内部
    /// 上下滚动处理。
    /// 无全屏遮罩——预览悬浮在卡片上方，用阴影 + 圆角区分背景（tooltip 式）。
    /// 仅通过右键菜单「预览」或空格键触发，不再 hover 自动弹出。
    @State private var previewItem: ClipboardItem?
    @State private var previewVisible: Bool = false

    /// 面板出现动画驱动：onAppear 时切换为 true，触发 opacity + 上移动画。
    @State private var panelAppeared: Bool = false

    /// 清空全部历史前的确认弹窗。
    @State private var showClearAlert: Bool = false

    /// 搜索过滤结果缓存：query/filter/分组/数据代次均未变时复用结果，
    /// 避免 1000 条历史在每次击键时全量重扫。
    /// 引用类型缓存容器：把缓存对象放在 box 的属性中，仅 @State 持有 box。
    /// 若直接 `@State var filterCache: FilterCache?`，`filtered` 计算属性在 body
    /// 求值期间写 @State setter 会触发「Modifying state during view update」告警
    /// （滚动时 dataStamp 变化 → cache miss → 逐帧写 state）。box 只用 @State
    /// 保证视图重绘间存续，写 `/读` 对象属性不触发 @State 变更。
    @State private var filterCacheBox = FilterCacheBox()
    /// Invalidates deferred UI work from an earlier panel presentation.
    @State private var presentationGeneration = 0

    /// 过滤后的卡片列表（计算属性）。
    private var filtered: [ClipboardItem] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        if let cache = filterCacheBox.value,
           cache.query == q, cache.filter == activeFilter,
           cache.appBundleID == activeAppBundleID, cache.dateRange == activeDateRange,
           cache.groupID == activeGroupID, cache.stamp == manager.dataStamp {
            return cache.result
        }
        let result = manager.items.filter { item in
            if let gid = activeGroupID, item.groupID != gid { return false }
            if let f = activeFilter, item.contentKind != f { return false }
            if let bid = activeAppBundleID, item.sourceAppBundleID != bid { return false }
            if let range = activeDateRange, !item.matchesDateRange(range) { return false }
            guard !q.isEmpty else { return true }
            // searchableText 已预计算并缓存小写的 title + footerText。
            return item.matchesSearch(q)
        }
        // Do not pin a near-history-limit result set while the panel remains
        // open. Large, unfiltered lists are cheap to derive and expensive to retain.
        filterCacheBox.value = result.count <= 300
            ? FilterCache(query: q, filter: activeFilter,
                          appBundleID: activeAppBundleID, dateRange: activeDateRange,
                          groupID: activeGroupID,
                          stamp: manager.dataStamp, result: result)
            : nil
        return result
    }

    /// 三个维度是否任一处于激活态（驱动筛选按钮的高亮样式）。
    private var hasActiveDimensionFilters: Bool {
        activeFilter != nil || activeAppBundleID != nil || activeDateRange != nil
    }

    /// 「来源 App」分区的去重列表：按条数降序。名称优先取 LaunchServices
    /// 显示名，取不到时回退 bundleID。
    private var sourceApps: [(bundleID: String, name: String)] {
        var counts: [String: Int] = [:]
        for item in manager.items {
            guard let bid = item.sourceAppBundleID else { continue }
            counts[bid, default: 0] += 1
        }
        return counts.keys
            .sorted { (counts[$0] ?? 0) > (counts[$1] ?? 0) }
            .map { (bundleID: $0, name: Self.displayName(forAppBundleID: $0)) }
    }

    private static func displayName(forAppBundleID bundleID: String) -> String {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)?
            .deletingPathExtension().lastPathComponent ?? bundleID
    }

    private var previewIsOpen: Bool { previewItem != nil }

    var body: some View {
        // filtered 在本帧只计算一次，作为参数下传给 searchBar / cardStrip。
        // 之前 filtered 是计算属性，body 中 searchBar(count)、cardStrip
        // (isEmpty + ForEach)各独立访问，每次 body 重绘过滤闭包跑 3 遍。
        // 鼠标滚动时 hoverID 变化触发 body 重绘，导致每帧 3 倍过滤成本
        // （含 footerText 对大文本的 trimming/split）。改局部 let 下传后
        // 降至 1 倍。handleSpaceKey/handleArrow/handleEnter/clampSelection
        // 是事件处理方法，不在滚动热路径上，仍直接访问 filtered 计算属性。
        let filteredItems = filtered
        return ZStack {
            VStack(spacing: 0) {
                searchBar(filtered: filteredItems)
                // Aurora v2：渐变发丝分隔线替代生硬 Divider，两端渐隐。
                DesignTokens.Aurora.brandHorizontal
                    .opacity(0.25)
                    .frame(height: 1)
                    .mask(
                        LinearGradient(colors: [.clear, .black, .black, .clear],
                                       startPoint: .leading, endPoint: .trailing)
                    )
                    .padding(.horizontal, 20)
                // 有内容时 Spacer 把卡片条压到底部（预览模式被拉高时卡片仍贴底、
                // 预览可向上溢出）；加载/空状态时 cardStrip 自身撑满居中，无需
                // 额外 Spacer，否则两处弹性空间冲突导致布局错乱。
                if !filteredItems.isEmpty {
                    Spacer(minLength: 0)
                }
                batchFooter
                cardStrip(filtered: filteredItems)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                // Aurora v2：全浮动玻璃卡片（四边留白、圆角 20）。
                // 层序：ultraThinMaterial 底 → 极光微光 sheen → 白色发丝描边 →
                // 顶部玻璃反光高光线。阴影由 NSPanel.hasShadow 依内容 alpha 渲染。
                ZStack(alignment: .top) {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(reduceTransparency
                              ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
                              : AnyShapeStyle(.ultraThinMaterial.opacity(0.85)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .fill(reduceTransparency
                                      ? AnyShapeStyle(.clear)
                                      : AnyShapeStyle(DesignTokens.Aurora.glassSheen))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .strokeBorder(.white.opacity(0.12), lineWidth: 1)
                        )
                    // 顶部发丝高光线（玻璃上缘反光），两端渐隐。
                    DesignTokens.Aurora.glassEdgeLight
                        .frame(height: 1)
                        .mask(
                            LinearGradient(colors: [.clear, .black, .black, .clear],
                                           startPoint: .leading, endPoint: .trailing)
                        )
                        .padding(.horizontal, 24)
                        .padding(.top, 0.5)
                }
            )
            .padding(.horizontal, 10)
            .padding(.top, 6)
            // 底部贴边：面板本身锚定屏幕底缘，底部留极小间距让卡片浮起感，
            // 但基本贴边（原来 10pt 底部空隙被用户认为没贴边）。
            .padding(.bottom, 0)
            // Click anywhere outside the filter menu / preview to dismiss it.
            .contentShape(Rectangle())
            .onTapGesture {
                if showFilterMenu { showFilterMenu = false }
                if previewIsOpen { closePreview() }
            }
            // 仅对主内容禁用隐式动画（防止卡片增删/悬浮抖动）；预览浮层
            // 独立动画，不受此 transaction 影响。
            .transaction { $0.animation = nil }
            .animation(nil, value: manager.items.count)
            // 面板出现动画：opacity + 轻微上移，spring 更流畅。
            .opacity(panelAppeared ? 1 : 0)
            .offset(y: panelAppeared || reduceMotion ? 0 : 24)
            .animation(reduceMotion ? nil : .spring(response: 0.35, dampingFraction: 0.85),
                       value: panelAppeared)

            // 预览浮层：在所有内容之上，垂直居中弹入。
            if let item = previewItem {
                previewOverlay(item: item)
            }
        }
        // 实测面板内容高度，供 filterMenu 计算可用最大高度（避免菜单超出屏外）。
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { panelContentHeight = geo.size.height }
                    .onChange(of: geo.size.height) { _, height in
                        panelContentHeight = height
                    }
            }
        )
        .alert("清空全部剪切板历史？", isPresented: $showClearAlert) {
            Button("取消", role: .cancel) { }
            Button("清空", role: .destructive) { manager.clearHistory() }
        } message: {
            Text("此操作不可撤销，将删除所有 \(manager.items.count) 条记录。")
        }
        // 键盘事件监听（局部 NSEvent monitor，随视图生命周期安装/卸载）。
        // 支持 ←/→ 切换卡片、回车复制选中卡片、空格预览。当搜索框有焦点
        // 时不拦截 ←/→/Enter，让 TextField 自然处理光标移动与提交。
        // 额外处理 ⌘F（切到搜索框）、Esc（搜索态返回卡片，卡片态关闭面板）。
        .background(ClipboardKeyObserver(
            isActive: controller.isPresented,
            onArrowLeft:  { handleArrow(direction: -1) },
            onArrowRight: { handleArrow(direction: +1) },
            onEnter:      { handleEnter(modifiers: $0) },
            onSpace:      { handleSpaceKey() },
            onCmdF: {
                searchExpanded = true
                focusTarget = .search
            },
            onEsc: {
                if focusTarget == .search {
                    // 搜索态：清空查询 + 焦点回到卡片（不关闭面板），并收回搜索框。
                    query = ""
                    searchExpanded = false
                    focusTarget = .cards
                } else {
                    // 卡片态：关闭面板。
                    controller.dismiss()
                }
            },
            isModalPresentation: { controller.hasModalPresentation },
            isEditingText: { controller.isEditingAnyText || controller.hasModalPresentation },
            isPreviewingTextView: { previewIsOpen && controller.firstResponderIsTextView }
        ).frame(width: 0, height: 0))
        // 搜索/筛选变化导致列表缩短时，把 selectedIndex 拉回有效范围。
        // filtered 是计算属性，manager.items 变化时自动重算，无需手动刷新。
        .onChange(of: query) { _, _ in
            clampSelection()
        }
        .onChange(of: activeFilter) { _, _ in
            selectedIndex = 0
            hoverID = nil
            // 切筛选后列表重置为第一张（最左），滚动回起点。
            scrollToIndex = 0
        }
        .onChange(of: activeAppBundleID) { _, _ in
            selectedIndex = 0
            hoverID = nil
            scrollToIndex = 0
        }
        .onChange(of: activeDateRange) { _, _ in
            selectedIndex = 0
            hoverID = nil
            scrollToIndex = 0
        }
        .onChange(of: activeGroupID) { _, _ in
            selectedIndex = 0
            hoverID = nil
            scrollToIndex = 0
        }
        // 删除卡片后 manager.items.count 变化，selectedIndex 可能越界——clamp 回有效范围。
        .onChange(of: manager.items.count) { _, _ in
            clampSelection()
        }
        // 面板出现时默认焦点在卡片（非搜索框）。
        // 策略：ClipboardPanelController.present() 在 panel.makeKey() 后主动
        // makeFirstResponder(hosting.view)，阻止 NSPanel 默认抢设搜索框；
        // 这里在 onAppear 中显式设置 focusTarget = .cards，让 SwiftUI 的
        // .focused($focusTarget, equals: .cards) 把 firstResponder 推到卡片容器。
        // 用 DispatchQueue.main.async 确保 SwiftUI 已完成首次布局，且 panel
        // 的 makeFirstResponder 调用已落地，此时设置 focusTarget 才能正确推动。
        .onAppear {
            // 触发面板出现动画：下一 render pass 切换 panelAppeared=true，
            // 让 .animation(.spring...) 观察 opacity/offset 的变化并播放。
            presentationGeneration &+= 1
            let generation = presentationGeneration
            DispatchQueue.main.async {
                guard controller.isPresented, presentationGeneration == generation else { return }
                panelAppeared = true
                focusTarget = .cards
            }
        }
        // 面板每次重新打开（isPresented false→true）时重置视图状态：
        // 让焦点回到第一张（最新）卡片，清空搜索/筛选/预览。
        // hostingController 常驻导致 @State 在 dismiss 后仍保留，若不重置
        // 用户每次打开都会看到上次的位置/搜索词/预览状态。
        // filtered 是计算属性，自动反映 manager.items 最新状态，无需手动刷新。
        .onChange(of: controller.isPresented) { _, isPresented in
            if isPresented {
                presentationGeneration &+= 1
                let generation = presentationGeneration
                selectedIndex = 0
                hoverID = nil
                query = ""
                // 搜索框每次打开面板都回到默认展开态（不聚焦）。
                searchExpanded = true
                activeFilter = nil
                activeAppBundleID = nil
                activeDateRange = nil
                // 面板重开时清除上轮键盘滚动请求，避免残留索引在新会话里
                // 触发一次多余的居中滚动（新列表从最左开始，第一张已可见）。
                scrollToIndex = nil
                previewItem = nil
                previewVisible = false
                showFilterMenu = false
                // 修复：清空历史确认框若在面板关闭时仍弹出，重开后会残留。
                // 面板重新出现时一并重置，保证确认框不跨开关残留。
                showClearAlert = false
                focusTarget = .cards
                // 修复：onAppear 只在首次 present 触发（hostingController 常驻），
                // 必须在此处重新置 true，否则 dismiss 后 panelAppeared 永远为 false，
                // 面板内容 opacity=0、再次 present 时不可见。
                // 用 DispatchQueue.main.async 延后一拍，让 opacity/offset 先回到
                // 初值再触发 spring 动画重放（与 onAppear 写法一致）。
                DispatchQueue.main.async {
                    guard controller.isPresented,
                          presentationGeneration == generation else { return }
                    panelAppeared = true
                }
            } else {
                presentationGeneration &+= 1
                // dismiss 后重置 panelAppeared，使下次 present 时入场动画
                // （spring 滑入）能正常播放。之前不重置导致第二次打开
                // 面板时直接显示而无动画。
                panelAppeared = false
                // 面板关闭时一并关闭清空确认框：否则确认框会以独立窗口
                // 残留悬浮在屏幕上，重开面板时又重新出现。
                showClearAlert = false
                filterCacheBox.value = nil
            }
        }
        // 新建分组 alert（分组按钮或卡片右键「新建分组」触发）。
        .alert("新建分组", isPresented: $showNewGroupAlert) {
            TextField("分组名称", text: $newGroupName)
            Button("创建") {
                let gid = manager.createGroup(name: newGroupName)
                if let item = pendingAssignItem {
                    manager.assign(item, toGroup: gid)
                    pendingAssignItem = nil
                } else {
                    activeGroupID = gid
                }
            }
            Button("取消", role: .cancel) {
                pendingAssignItem = nil
            }
        } message: {
            Text("输入新分组名称")
        }
        // 管理分组：右键 Tag 触发重命名 / 删除，不再使用独立 sheet。
        .alert("重命名分组", isPresented: $showRenameGroupAlert) {
            TextField("分组名称", text: $renameGroupName)
            Button("重命名") {
                if let group = actionGroup {
                    manager.renameGroup(group.id, name: renameGroupName)
                }
                actionGroup = nil
            }
            Button("取消", role: .cancel) {
                actionGroup = nil
            }
        } message: {
            Text("输入新的分组名称")
        }
        // P2: 删除分组二次确认——删除会连同分组内全部条目一起移除且不可
        // 撤销，与清空历史同级别的破坏性操作（原先右键直接删除）。
        .alert("删除分组？", isPresented: $showDeleteGroupAlert) {
            Button("取消", role: .cancel) {
                actionGroup = nil
            }
            Button("删除", role: .destructive) {
                if let group = actionGroup {
                    manager.deleteGroup(group.id)
                    if activeGroupID == group.id { activeGroupID = nil }
                }
                actionGroup = nil
            }
        } message: {
            if let group = actionGroup {
                let count = manager.items.filter { $0.groupID == group.id }.count
                return Text(count > 0
                            ? "将删除分组「\(group.name)」及其中的 \(count) 条记录，此操作不可撤销。"
                            : "将删除分组「\(group.name)」，此操作不可撤销。")
            }
            return Text("此操作不可撤销。")
        }
    }

    // MARK: - Search bar (compact, centered)
    // 头部完全平铺：统计 | 搜索框+筛选 | 删除，三个功能区直接平级在同一个
    // HStack 里，给整个 HStack 固定高度。之前的嵌套 searchFieldGroup 结构
    // 中 TextField 在有内容时会突破外层 frame，导致头部高度变化。现在所有
    // 元素直接受同一个固定 frame 约束，彻底避免高度跳动。

    private func searchBar(filtered: [ClipboardItem]) -> some View {
        HStack(spacing: 12) {
            // 左：统计数量（渐变图标 chip + 计数）。
            HStack(spacing: 8) {
                AuroraIconChip(systemName: "list.clipboard", size: 26)
                Text("\(filtered.count) 条")
                    .scaledSystemFont(13, weight: .medium)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // 中：分组 Tag（水平滚动，占中间区域）。
            groupTagRow

            // 右：搜索框 + 删除按钮。
            HStack(spacing: 8) {
                searchGroup
                ClearHistoryButton { showClearAlert = true }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 16)
        // 头部高度 58pt，所有元素垂直居中。
        .frame(height: 58, alignment: .center)
        .zIndex(1)
    }

    /// 搜索是否处于展开态：聚焦中或已有查询文本。
    /// 搜索框视觉展开态：默认展开（`searchExpanded` 默认 true，面板每次打开
    /// 也重置为 true）；有搜索词时必然展开。与键盘焦点**解耦**——展开不再要求
    /// 聚焦，面板打开时焦点仍留在卡片（←/→ 导航、Enter 复制不受影响）。
    private var isSearchExpanded: Bool {
        searchExpanded || !query.isEmpty
    }

    /// 搜索框：默认展开输入框（不聚焦），点击/⌘F 聚焦后可输入；Esc 收回。
    /// 聚焦时外圈品牌渐变描边（聚焦环），非聚焦发丝描边；筛选菜单锚定在
    /// 展开态胶囊的右上角。
    private var searchGroup: some View {
        // 折叠态 spacing 归 0：图标是唯一可见内容，正好独占可用宽度居中。
        // 展开态恢复 spacing 6。否则折叠态 TextField(宽 0) 仍占一个 spacing，
        // 内容宽度(图标+spacing) 超出胶囊可用区，图标几何偏移。
        HStack(spacing: isSearchExpanded ? 6 : 0) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(focusTarget == .search
                                 ? AnyShapeStyle(DesignTokens.Aurora.brandGradient)
                                 : AnyShapeStyle(.secondary))
                .frame(width: 20, height: 20)
            // TextField 始终保留在视图树中（不做条件插入）——否则折叠态下
            // @FocusState 没有可聚焦的目标，search 无法生效。用宽度 + 透明度
            // 控制展开/折叠，聚焦始终有目标对象。
            TextField("搜索…", text: $query)
                .textFieldStyle(.plain)
                .scaledSystemFont(14)
                .frame(width: isSearchExpanded ? 170 : 0)
                .opacity(isSearchExpanded ? 1 : 0)
                .lineLimit(1)
                // 与卡片共享 @FocusState：仅当用户主动点击此处或按 ⌘F
                // 时才获得焦点，避免面板出现时自动抢占焦点导致 ←/→ 失效。
                .focused($focusTarget, equals: .search)
                .allowsHitTesting(isSearchExpanded)
            if isSearchExpanded {
                filterButton
            }
        }
        .padding(.horizontal, isSearchExpanded ? 12 : 8)
        .frame(height: 36)
        .frame(width: isSearchExpanded ? nil : 36)
        .background(
            Capsule()
                .fill(.ultraThinMaterial)
        )
        // 单 overlay 描边：聚焦时用品牌渐变 1.5pt，非聚焦时用极淡 primary 0.08。
        .overlay(
            Capsule()
                .strokeBorder(focusTarget == .search
                               ? AnyShapeStyle(DesignTokens.Aurora.brandGradient)
                               : AnyShapeStyle(Color.primary.opacity(0.08)),
                              lineWidth: focusTarget == .search ? 1.5 : 1)
        )
        // 折叠态点击整颗胶囊聚焦展开。
        .contentShape(Rectangle())
        .onTapGesture {
            searchExpanded = true
            focusTarget = .search
        }
        // 筛选菜单 overlay 锚定在这个搜索框组的右上角，菜单紧贴筛选
        // 按钮下方出现。offset(y: 42) 让菜单越过 36pt 高度 + 一点间隙。
        .overlay(alignment: .topTrailing) {
            if showFilterMenu {
                filterMenu
                    .offset(y: 42)
                    .zIndex(999)
                    .transition(.opacity)
                    .transaction { $0.animation = nil }
                    .onTapGesture { /* swallow */ }
            }
        }
    }

    private var filterButton: some View {
        Button {
            showFilterMenu.toggle()
        } label: {
            Image(systemName: hasActiveDimensionFilters ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hasActiveDimensionFilters
                                 ? AnyShapeStyle(DesignTokens.Aurora.brandGradient)
                                 : AnyShapeStyle(.secondary))
        }
        .buttonStyle(.borderless)
        .help("筛选")
        .accessibilityLabel("筛选")
        .accessibilityValue(activeFilter?.label ?? "全部")
    }

    /// 过滤菜单：类型 / 来源 App / 日期 三个分区，各自可单选，条件叠加生效。
    private var filterMenu: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                filterMenuSectionTitle("类型")
                filterRow(nil, label: "全部")
                ForEach(ClipboardItem.ContentKind.allCases) { kind in
                    filterRow(kind, label: kind.label)
                }

                filterMenuSectionTitle("来源 App")
                filterMenuRow(label: "全部应用", isActive: activeAppBundleID == nil) {
                    activeAppBundleID = nil
                    showFilterMenu = false
                }
                ForEach(sourceApps, id: \.bundleID) { entry in
                    filterMenuRow(
                        label: entry.name,
                        isActive: activeAppBundleID == entry.bundleID,
                        leading: AnyView(appIconLeading(bundleID: entry.bundleID))
                    ) {
                        activeAppBundleID = entry.bundleID
                        showFilterMenu = false
                    }
                }

                filterMenuSectionTitle("日期")
                filterMenuRow(label: "全部时间", isActive: activeDateRange == nil) {
                    activeDateRange = nil
                    showFilterMenu = false
                }
                ForEach(ClipboardDateRange.allCases) { range in
                    filterMenuRow(label: range.label, isActive: activeDateRange == range) {
                        activeDateRange = range
                        showFilterMenu = false
                    }
                }
            }
            .padding(8)
            // 实测内容高度：ScrollView 没有固有内容尺寸，会被父级提议的高度
            // 压扁（此前挂在 36pt 高的搜索胶囊 overlay 里被压成 ~36pt，筛选项
            // 全部不可见）。这里把内层 VStack 的真实高度量出来回写 @State，
            // 供外层用显式 height 精确控制。
            .background(
                GeometryReader { geo in
                    Color.clear
                        .onAppear { filterMenuContentHeight = geo.size.height }
                        .onChange(of: geo.size.height) { _, height in
                            filterMenuContentHeight = height
                        }
                }
            )
        }
        .frame(width: 168)
        // 高度 = min(实测内容高度, 面板可用高度)：内容少时恰好包住内容，
        // 内容多时封顶到面板可见区并允许滚动。
        .frame(height: min(max(filterMenuContentHeight, 1), filterMenuMaxHeight))
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.ultraThickMaterial)
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(DesignTokens.Aurora.glassSheen)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(.white.opacity(0.15), lineWidth: 1)
                )
        )
        .shadow(color: DesignTokens.Aurora.floatShadowColor, radius: 12, y: 4)
    }

    private func filterMenuSectionTitle(_ title: String) -> some View {
        Text(title)
            .scaledSystemFont(10, weight: .semibold)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }

    /// 来源 App 分区行前置图标（取不到图标时回退占位符号）。
    @ViewBuilder
    private func appIconLeading(bundleID: String) -> some View {
        if let icon = AppIconCache.icon(for: bundleID) {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: 16, height: 16)
        } else {
            Image(systemName: "app.dashed")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
        }
    }

    // MARK: - 分组（平铺 Tag）

    /// 分组平铺 Tag 行：全部 + 各分组 + 末尾 + 新建。
    /// 点 Tag 切换分组；右键 Tag 重命名/删除；+ 图标新建分组。
    /// 与搜索框同一行，占剩余宽度（标签多时内部滚动）。
    private var groupTagRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                groupTag(id: nil, label: "全部", isActive: activeGroupID == nil) {
                    activeGroupID = nil
                }
                ForEach(manager.groups) { group in
                    groupTag(id: group.id,
                             label: group.name,
                             color: ClipboardGroupPalette.color(group.colorIndex),
                             isActive: activeGroupID == group.id) {
                        activeGroupID = group.id
                    }
                    .contextMenu {
                        Button("重命名…") {
                            actionGroup = group
                            renameGroupName = group.name
                            showRenameGroupAlert = true
                        }
                        Button("删除") {
                            // P2: 走二次确认弹窗（删除连同分组内条目一起移除）。
                            actionGroup = group
                            showDeleteGroupAlert = true
                        }
                    }
                }
                // 末尾 + 图标：新建分组。
                Button {
                    pendingAssignItem = nil
                    newGroupName = ""
                    showNewGroupAlert = true
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(.ultraThinMaterial))
                        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .contentShape(Rectangle())
                .help("新建分组")
                .accessibilityLabel("新建分组")
            }
            .padding(.vertical, 2)
        }
        .frame(height: 30)
    }

    /// 单个分组 Tag 胶囊。color 为 nil（「全部」）时不显示色点。
    private func groupTag(id: UUID?, label: String, color: Color? = nil, isActive: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let color {
                    Circle()
                        .fill(color)
                        .frame(width: 7, height: 7)
                } else {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 9, weight: .medium))
                }
                Text(label)
                    .scaledSystemFont(12, weight: isActive ? .semibold : .regular,
                                      relativeTo: .caption)
                    .lineLimit(1)
            }
            .foregroundStyle(isActive
                             ? AnyShapeStyle(DesignTokens.Aurora.brandGradient)
                             : AnyShapeStyle(Color.primary.opacity(0.95)))
            .padding(.horizontal, 10)
            .frame(height: 26)
            // 用固定圆角 RoundedRectangle 而非 Capsule：Capsule 的圆角半径
            // 由渲染时的 frame 决定（min(w,h)/2），点击切换 isActive 时字体
            // weight 变化导致标签宽度变化、行内重排，布局中间态的异常 frame
            // 会把圆角压成 0，间歇性出现无圆角直角边框；固定 13pt（26 高）
            // 圆角后不随 frame 变化，彻底消除该渲染问题。
            .background(RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(isActive
                      ? DesignTokens.Aurora.tint.opacity(0.14)
                      : Color.primary.opacity(0.16)))
            .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(isActive
                              ? AnyShapeStyle(DesignTokens.Aurora.brandGradient)
                              : AnyShapeStyle(Color.primary.opacity(0.12)),
                              lineWidth: isActive ? 1.2 : 1))
        }
        // .plain 样式：完全无系统按钮 chrome。.borderless 在 macOS 26 上
        // 点击后仍可能绘制系统焦点/悬停高亮（表现为胶囊外侧多一个方框，
        // 「全部」标签因默认选中、点击无状态变化不触发重绘而最明显）。
        .buttonStyle(.plain)
        // 禁用 SwiftUI focus ring（双保险）。
        .focusEffectDisabled()
        // plain 样式下用胶囊 shape 撑满点击区域，避免只命中文字/图标。
        .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
    }

    private func filterRow(_ kind: ClipboardItem.ContentKind?, label: String) -> some View {
        let isActive = (kind == nil && activeFilter == nil) || (kind != nil && activeFilter == kind)
        // 设计稿指定 6 色固定圆点色值（不再依赖 kind.tint 派生色）。
        let dotColor = filterDotColor(for: kind)
        // 类型圆点（18×18）：颜色区分种类，选中态全亮 + 微光晕。
        return filterMenuRow(
            label: label,
            isActive: isActive,
            leading: AnyView(
                Circle()
                    .fill(dotColor.opacity(isActive ? 1.0 : 0.7))
                    .frame(width: 18, height: 18)
                    .shadow(color: dotColor.opacity(isActive ? 0.45 : 0), radius: 3)
            )
        ) {
            activeFilter = kind
            showFilterMenu = false
        }
    }

    /// 过滤菜单通用行：可选前置视图（色点 / App 图标）+ 文案 + 选中勾。
    private func filterMenuRow(label: String,
                               isActive: Bool,
                               leading: AnyView? = nil,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let leading {
                    leading
                }
                Text(label)
                    .scaledSystemFont(13, weight: isActive ? .semibold : .regular)
                    .foregroundStyle(isActive ? .primary : .secondary)
                    .lineLimit(1)
                Spacer(minLength: 0)
                if isActive {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(DesignTokens.Aurora.brandGradient)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isActive
                          ? AnyShapeStyle(DesignTokens.Aurora.brandGradient.opacity(0.12))
                          : AnyShapeStyle(.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// 设计稿固定的筛选圆点颜色（6 类）。
    private func filterDotColor(for kind: ClipboardItem.ContentKind?) -> Color {
        switch kind {
        case nil:       return DesignTokens.FilterDot.all
        case .text:     return DesignTokens.FilterDot.text
        case .link:     return DesignTokens.FilterDot.link
        case .image:    return DesignTokens.FilterDot.image
        case .file:     return DesignTokens.FilterDot.file
        case .color:    return DesignTokens.FilterDot.color
        }
    }

    // MARK: - Card strip
    // cardStrip 必须始终返回单个视图（而非 Group 内多视图）。
    // 之前空状态用 `Spacer, VStack, Spacer` 3 个视图，Group 对布局透明
    // 导致这 3 个视图直接成为父 VStack 的子视图，与非空状态的 1 个
    // ScrollView 子视图数量不一致——Spacer 注入父 VStack 后会改变布局
    // 测量，间接导致头部 searchBar 高度受影响（"有内容时头部高度变化"）。
    // 现在空状态包裹在单个 VStack 中，Spacer 在其内部，父 VStack 始终
    // 只有 searchBar / Divider / cardStrip 3 个子视图，布局稳定。

    @ViewBuilder
    private func cardStrip(filtered: [ClipboardItem]) -> some View {
        if !manager.isLoaded {
            // 历史尚未从磁盘加载完成（loadFromDisk 异步）：显示全面板居中的
            // 加载占位，避免误判为空历史导致「只出现头部操作栏 / 无数据小窗口」。
            // 视觉与空状态一致（Aurora 渐变圆托底），撑满面板、上下居中。
            VStack {
                Spacer()
                VStack(spacing: 12) {
                    ZStack {
                        Circle()
                            .fill(DesignTokens.Aurora.brandGradient.opacity(0.10))
                        ProgressView()
                            .controlSize(.small)
                    }
                    .frame(width: 56, height: 56)
                    Text("正在加载剪切板历史…")
                        .scaledSystemFont(13, weight: .medium)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filtered.isEmpty {
            VStack {
                Spacer()
                VStack(spacing: 10) {
                    // Aurora v2 空状态：渐变淡底圆形托底 + 渐变图标。
                    ZStack {
                        Circle()
                            .fill(DesignTokens.Aurora.brandGradient.opacity(0.10))
                        Image(systemName: query.isEmpty ? "tray" : "magnifyingglass")
                            .font(.system(size: 24, weight: .medium))
                            .foregroundStyle(DesignTokens.Aurora.brandGradient)
                    }
                    .frame(width: 56, height: 56)
                    Text(query.isEmpty ? "剪切板为空" : "无匹配项")
                        .scaledSystemFont(13, weight: .medium)
                        .foregroundStyle(.secondary)
                    if query.isEmpty {
                        Text("复制的内容会自动出现在这里")
                            .scaledSystemFont(11, relativeTo: .caption)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // GeometryReader 获取 cardStrip 可用高度，动态计算卡片高度，
            // 避免固定 200pt 在小屏（1/4 屏幕高）上溢出被裁剪。
            // cardHeight = 可用高度 - vertical padding(20) - 2pt 余量；
            // 同时卡死上限 220pt，避免面板在预览模式下被拉高时卡片跟着变大。
            GeometryReader { geo in
                HorizontalWheelScrollView(content: {
                    // LazyHStack 仅渲染可见卡片 + 缓冲区，避免 100 条卡片
                    // 同时渲染导致的内存浪费与滚动卡顿。HStack 会一次性构建
                    // 所有子视图，每张卡片的 RTF 解析/图片解码都立即执行，
                    // 100 条历史时滚动明显掉帧。
                    LazyHStack(spacing: DesignTokens.ClipboardLayout.cardSpacing) {
                        ForEach(Array(filtered.enumerated()), id: \.element.id) { index, item in
                            // 卡片高亮 = 鼠标 hover OR 键盘选中 OR 多选中的任一项。
                            let isHighlighted = hoverID == item.id || index == selectedIndex || manager.isBatchSelected(item)
                            ClipboardCard(item: item,
                                         isHover: isHighlighted,
                                         isDimmed: previewIsOpen && previewItem?.id != item.id,
                                         height: min(220, max(120, geo.size.height - 22)))
                                .onHover { hovering in
                                    if hovering {
                                        hoverID = item.id
                                        // 鼠标 hover 同步键盘选中索引，使回车
                                        // 复制时与视觉选中卡片一致。
                                        if !isProgrammaticScroll {
                                            selectedIndex = index
                                        }
                                    } else {
                                        if hoverID == item.id { hoverID = nil }
                                    }
                                }
                                .onTapGesture {
                                    selectedIndex = index
                                    focusTarget = .cards
                                    let flags = NSEvent.modifierFlags
                                    if flags.contains(.command) {
                                        // Cmd 点击：切换多选。
                                        manager.toggleBatchSelection(item)
                                    } else if flags.contains(.shift) {
                                        // Shift 点击：Finder 式区间多选。
                                        manager.extendBatchSelection(to: item)
                                    } else {
                                        if previewIsOpen { closePreview() }
                                        else { reapply(item) }
                                    }
                                }
                                .contextMenu {
                                    Button("预览") {
                                        selectedIndex = index
                                        focusTarget = .cards
                                        openPreview(item)
                                    }
                                    Button("复制") {
                                        selectedIndex = index
                                        focusTarget = .cards
                                        reapply(item)
                                    }
                                    Button("编辑…") {
                                        selectedIndex = index
                                        focusTarget = .cards
                                        ClipboardItemEditorController.present(item: item, manager: manager)
                                    }
                                    Divider()
                                    Button("粘贴到当前应用") {
                                        selectedIndex = index
                                        focusTarget = .cards
                                        reapply(item, autoPaste: true, plainText: false)
                                    }
                                    Button("仅复制到剪贴板") {
                                        selectedIndex = index
                                        focusTarget = .cards
                                        reapply(item, autoPaste: false, plainText: false)
                                    }
                                    Button("以纯文本粘贴") {
                                        selectedIndex = index
                                        focusTarget = .cards
                                        reapply(item, autoPaste: true, plainText: true)
                                    }
                                    // 文本卡片附加操作：生成二维码（文本 kind 且未超过
                                    // 二维码 M 级载荷上限时可用）。合并进卡片主菜单——
                                    // 若在 ClipboardCard 内部再挂 contextMenu 会遮蔽
                                    // 外层菜单，导致只剩二维码操作、删除等入口消失。
                                    if case .text(let text) = item.kind,
                                       TextQRCodeWindowController.canGenerateQRCode(for: text) {
                                        Button("生成二维码") {
                                            let cursor = NSEvent.mouseLocation
                                            let screen = NSScreen.screens.first(where: { $0.frame.contains(cursor) })
                                                ?? NSScreen.main
                                                ?? NSScreen.screens.first
                                            if let screen {
                                                TextQRCodeWindowController.present(text: text, screen: screen)
                                            }
                                        }
                                    }
                                    Divider()
                                    Menu("添加到分组") {
                                        Button("全部（移出分组）") {
                                            manager.assign(item, toGroup: nil)
                                        }
                                        if !manager.groups.isEmpty {
                                            Divider()
                                            ForEach(manager.groups) { group in
                                                Button(group.name) {
                                                    manager.assign(item, toGroup: group.id)
                                                }
                                            }
                                        }
                                        Divider()
                                        Button("新建分组…") {
                                            pendingAssignItem = item
                                            newGroupName = ""
                                            showNewGroupAlert = true
                                        }
                                    }
                                    Divider()
                                    Button("删除") { manager.remove(item) }
                                }
                        }
                    }
                    .padding(.horizontal, DesignTokens.ClipboardLayout.stripHorizontalPadding)
                    .padding(.vertical, 10)
                }, scrollToIndex: scrollToIndex,
                   onDiscreteStep: { direction in
                       moveSelection(direction: direction)
                   },
                   reduceMotion: reduceMotion,
                   onAnimationStateChange: { active in
                       isProgrammaticScroll = active
                   })
            }
            // 卡片容器绑定 @FocusState：默认 focusTarget=.cards（在 onAppear 中设置）。
            // SwiftUI 的 .focusable + .focused 让卡片容器成为 firstResponder 候选，
            // 阻止 NSPanel 默认把 TextField 设为 firstResponder。
            // 注意：.focusable() 会自动给获得焦点的视图加默认蓝色 focus ring，
            // 用 .focusEffectDisabled() 关掉——选中态由卡片自身的 isHover 边框表达。
            .focusable()
            .focusEffectDisabled()
            .focused($focusTarget, equals: .cards)
        }
    }

    // MARK: - Preview

    /// 预览浮层：tooltip 式悬浮在面板上方，无全屏遮罩。
    /// 用阴影 + 圆角边框区分预览与背景。
    /// 仅通过右键菜单「预览」或空格键触发，关闭方式：
    /// 关闭按钮 / Esc / 点击面板背景 / 点击其他卡片。
    @ViewBuilder
    private func previewOverlay(item: ClipboardItem) -> some View {
        // 无全屏遮罩——预览直接悬浮在卡片上方。
        // 垂直居中的放大卡片：约占面板高度 80%，并为阴影留出安全空间。
        GeometryReader { geo in
            let height = ClipboardPreviewGeometry.height(containerHeight: geo.size.height)
            ClipboardPreviewCard(item: item,
                                isExpanded: previewVisible,
                                onClose: { closePreview() },
                                onApply: { reapply(item); closePreview() })
                .frame(width: min(560, max(280, geo.size.width - 32)), height: height)
                .position(x: geo.size.width / 2, y: geo.size.height / 2)
        }
        .opacity(previewVisible ? 1 : 0)
        .scaleEffect(reduceMotion || previewVisible ? 1.0 : 0.92, anchor: .center)
        .animation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.6),
                   value: previewVisible)
        .zIndex(1000)
    }

    private func openPreview(_ item: ClipboardItem) {
        previewItem = item
        // 两阶段渲染：先设 previewVisible=false（初始 scale 0.92/opacity 0），
        // 下一 render pass 切换为 true，让 SwiftUI 观察到值变化播放 spring 动画。
        DispatchQueue.main.async {
            withAnimation(reduceMotion ? nil : .spring(response: 0.42, dampingFraction: 0.6)) {
                previewVisible = true
            }
        }
    }

    private func closePreview() {
        let closedID = previewItem?.id
        withAnimation(.easeOut(duration: 0.18)) {
            previewVisible = false
        }
        // 等动画结束后再移除视图，避免突兀消失。
        // 捕获关闭时的 item id，0.2s 后比较才置 nil——防止快速关再开预览时
        // 旧 closePreview 的 asyncAfter 误清新的 previewItem。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            if !previewVisible, previewItem?.id == closedID {
                previewItem = nil
            }
        }
    }

    /// 触发复制/重应用：通过 controller 路由，避免在视图内捕获大量闭包。
    private func reapply(_ item: ClipboardItem) {
        let expectedAppBundleID = controller.pasteTargetBundleID
        controller.dismiss()
        controller.onReapply?(item, expectedAppBundleID)
    }

    /// 多选底部操作条：非空时显示「已选 N 项 + 复制全部/清除」。
    @ViewBuilder
    private var batchFooter: some View {
        if !manager.batchSelectionIDs.isEmpty {
            HStack(spacing: 12) {
                Text("已选 \(manager.batchSelectionIDs.count) 项")
                    .scaledSystemFont(12, weight: .medium, relativeTo: .caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("清除") { manager.clearBatchSelection() }
                Button("复制全部") { copyBatch() }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 6)
        }
    }

    /// 复制全部选中项（批量复制/粘贴）。
    private func copyBatch() {
        let items = manager.selectedBatchItems()
        guard !items.isEmpty else { return }
        manager.clearBatchSelection()
        let expectedAppBundleID = controller.pasteTargetBundleID
        controller.dismiss()
        controller.onReapplyBatch?(items, expectedAppBundleID)
    }

    /// 空格键触发：若预览已开则关闭；否则预览当前选中卡片。
    private func handleSpaceKey() {
        // 用 controller.isEditingAnyText 判断是否正在编辑文本（搜索框或
        // modal alert 的 TextField）；hasModalPresentation 覆盖无文本框的
        // 模态 alert（如清空确认）。避免在输入分组名或弹窗确认时按空格
        // 误触发预览。
        let editingText = controller.isEditingAnyText || controller.hasModalPresentation
        if previewIsOpen {
            closePreview()
        } else if !editingText,
                  filtered.indices.contains(selectedIndex) {
            openPreview(filtered[selectedIndex])
        }
    }

    /// ←/→/↑/↓ 切换选中卡片，并滚动到选中卡片可见。搜索框聚焦时不拦截，
    /// 让 TextField 处理光标移动。到达首/末张后按同方向键保持不变（不循环）。
    private func handleArrow(direction: Int) {
        let editingText = controller.isEditingAnyText
        guard !editingText, !filtered.isEmpty else { return }
        moveSelection(direction: direction)
    }

    /// 键盘和离散鼠标滚轮共用同一条逐卡选择路径。目标索引在首尾夹紧，
    /// 只有实际变化时才请求最小距离揭示。
    private func moveSelection(direction: Int) {
        guard direction != 0, !filtered.isEmpty else { return }
        if previewIsOpen { closePreview() }
        let newIndex = min(max(0, selectedIndex + direction), filtered.count - 1)
        guard newIndex != selectedIndex else { return }
        selectedIndex = newIndex
        scrollToIndex = selectedIndex
    }

    /// 回车复制当前选中卡片。搜索框聚焦时不拦截（让 TextField 提交）。
    private func handleEnter(modifiers: NSEvent.ModifierFlags = []) {
        let editingText = controller.isEditingAnyText
        guard !editingText, filtered.indices.contains(selectedIndex) else { return }
        let item = filtered[selectedIndex]
        if previewIsOpen { closePreview() }
        // ⌘Enter = 仅复制到剪贴板；⇧Enter = 以纯文本粘贴；无修饰 = 跟随全局设置。
        if modifiers.contains(.command) {
            reapply(item, autoPaste: false, plainText: false)
        } else if modifiers.contains(.shift) {
            reapply(item, autoPaste: true, plainText: true)
        } else {
            reapply(item)
        }
    }

    /// 显式指定粘贴方式（右键菜单 / 修饰键 Enter）：不走全局
    /// `clipboardAutoPaste` / `clipboardPlainPaste`，按本次选择执行。
    private func reapply(_ item: ClipboardItem, autoPaste: Bool, plainText: Bool) {
        let expectedAppBundleID = controller.pasteTargetBundleID
        controller.dismiss()
        if plainText {
            manager.reapplyPlain(item, autoPaste: autoPaste, expectedAppBundleID: expectedAppBundleID)
        } else {
            manager.reapply(item, autoPaste: autoPaste, expectedAppBundleID: expectedAppBundleID)
        }
    }

    /// 搜索/筛选导致列表缩短时，把 selectedIndex 拉回有效范围；
    /// 列表为空时置 0（cardStrip 空状态会兜底）。
    private func clampSelection() {
        guard !filtered.isEmpty else { selectedIndex = 0; return }
        if selectedIndex >= filtered.count { selectedIndex = filtered.count - 1 }
        if selectedIndex < 0 { selectedIndex = 0 }
    }
}

/// 局部 NSEvent 监听键盘事件。随宿主视图生命周期安装/卸载。
/// 监听键：←(123) →(124) ↑(126) ↓(125) Enter(36) Space(49) ⌘F(3+cmdMask) Esc(53)。
/// 仅在面板内捕获；当 firstResponder 是 NSTextView（搜索框）时不拦截
/// ←/→/Enter，让 TextField 自然处理光标移动与提交。⌘F 与 Esc 全局拦截。
private struct ClipboardKeyObserver: NSViewRepresentable {
    final class Coordinator {
        var onArrowLeft: () -> Void = {}
        var onArrowRight: () -> Void = {}
        /// 传入 Enter 时的修饰键（⌘=仅复制 / ⇧=纯文本粘贴 / 无 = 跟随全局设置）。
        var onEnter: (NSEvent.ModifierFlags) -> Void = { _ in }
        var onSpace: () -> Void = {}
        var onCmdF: () -> Void = {}
        var onEsc: () -> Void = {}
        var isModalPresentation: () -> Bool = { false }
        /// 由父视图传入的焦点判断闭包。用 focusTarget == .search 替代
        /// NSApp.keyWindow?.firstResponder is NSTextView——后者在 nonactivatingPanel
        /// 场景下可能取错 key window 导致误判，且会被预览态的 selectable NSTextView 干扰。
        var isEditingText: () -> Bool = { false }
        /// 预览态 RTFTextView 聚焦判断：仅对方向键生效，让用户在 selectable
        /// NSTextView 中移动选择光标。Enter/空格不受影响（RTFTextView 不可编辑，
        /// Enter 应触发粘贴，空格应关闭预览）。
        var isPreviewingTextView: () -> Bool = { false }
        var monitor: Any?

        func updateMonitoring(isActive: Bool) {
            if isActive, monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    guard let self else { return event }
                    return self.handle(event)
                }
            } else if !isActive, let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }

        private func handle(_ event: NSEvent) -> NSEvent? {
            if event.keyCode == 53 {  // Esc
                if isModalPresentation() { return event }
                onEsc()
                return nil
            }
            if event.keyCode == 3 && event.modifierFlags.contains(.command) {
                // P2: 与 Esc 策略对齐——模态弹窗（重命名/新建/删除分组、
                // 清空确认等）打开时放行，避免抢走 alert 内文本框的
                // 系统「查找」快捷键或干扰确认操作。
                if isModalPresentation() { return event }
                onCmdF()
                return nil
            }
            switch event.keyCode {
            case 123, 126:
                // ←(123)/↑(126)：方向键额外检查预览态 RTFTextView 聚焦：用户
                // 点击预览文本后，方向键应在 selectable NSTextView 中移动选择光标
                // 而非触发卡片导航。↑ 与 ← 同样映射为"上一个卡片"。
                if isEditingText() || isPreviewingTextView() { return event }
                onArrowLeft()
                return nil
            case 124, 125:
                // →(124)/↓(125)：与 ←/↑ 对称，映射为"下一个卡片"。
                if isEditingText() || isPreviewingTextView() { return event }
                onArrowRight()
                return nil
            case 36:
                // Enter 不检查 isPreviewingTextView：RTFTextView 不可编辑，
                // Enter 应触发粘贴（handleEnter 中会先 closePreview 再 reapply）。
                if isEditingText() { return event }
                onEnter(event.modifierFlags)
                return nil
            case 49:
                // 空格不检查 isPreviewingTextView：RTFTextView 不可编辑，
                // 空格应触发 handleSpaceKey（预览态关闭预览）。
                if isEditingText() { return event }
                onSpace()
                return nil
            default:
                return event
            }
        }

        func stopMonitoring() {
            updateMonitoring(isActive: false)
        }
    }

    var isActive: Bool
    var onArrowLeft: () -> Void
    var onArrowRight: () -> Void
    var onEnter: (NSEvent.ModifierFlags) -> Void
    var onSpace: () -> Void
    var onCmdF: () -> Void
    var onEsc: () -> Void
    var isModalPresentation: () -> Bool
    var isEditingText: () -> Bool
    var isPreviewingTextView: () -> Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        NSView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onArrowLeft = onArrowLeft
        coordinator.onArrowRight = onArrowRight
        coordinator.onEnter = onEnter
        coordinator.onSpace = onSpace
        coordinator.onCmdF = onCmdF
        coordinator.onEsc = onEsc
        coordinator.isModalPresentation = isModalPresentation
        coordinator.isEditingText = isEditingText
        coordinator.isPreviewingTextView = isPreviewingTextView
        coordinator.updateMonitoring(isActive: isActive)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.stopMonitoring()
    }
}

/// 清空历史按钮（Aurora v2）：圆形图标按钮，hover 时红色淡底 + 红图标，
/// 与设置页破坏按钮的语义色一致。
private struct ClearHistoryButton: View {
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "trash")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isHovered ? DesignTokens.Colors.error : Color.secondary)
                .frame(width: 28, height: 28)
                .background(
                    Circle()
                        .fill(isHovered
                              ? DesignTokens.Colors.errorSurface
                              : Color.primary.opacity(0.05))
                )
        }
        .buttonStyle(.borderless)
        .help("清空历史")
        .accessibilityLabel("清空历史")
        .auroraHover($isHovered)
    }
}

/// 焦点目标：卡片容器（默认）或搜索框。配合 @FocusState 让面板出现时
/// firstResponder 是卡片容器，而非 TextField——这样 ←/→/Enter 直接生效，
/// 不会被 TextField 拦截。用户点击搜索框或按 ⌘F 才切换到搜索态。
private enum FocusTarget: Hashable {
    case cards
    case search
}

/// `filtered` 搜索/筛选结果缓存的引用容器。见 ClipboardOverlayView 中
/// `filterCacheBox` 的注释：用 box 持有缓存，避免在 body 求值期间写
/// @State setter 触发「Modifying state during view update」告警。
private final class FilterCacheBox {
    var value: FilterCache?
}

/// 搜索过滤结果缓存快照：query/filter/分组/数据代次均未变时复用结果。
private struct FilterCache {
    let query: String
    let filter: ClipboardItem.ContentKind?
    let appBundleID: String?
    let dateRange: ClipboardDateRange?
    let groupID: UUID?
    let stamp: Int
    let result: [ClipboardItem]
}

/// 放大预览卡片：与常规 ClipboardCard 同结构（header/middle/footer），
/// 但内容完整可滚动（RTFTextView 无行数限制、图片文件异步加载预览、
/// 链接显示完整 URL）。footer 含操作按钮。
private struct ClipboardPreviewCard: View {
    let item: ClipboardItem
    let isExpanded: Bool
    var onClose: () -> Void
    var onApply: () -> Void

    /// 异步加载的图片文件预览（仅 .file kind 且为图片文件时）。
    @State private var loadedFileImage: NSImage?
    /// Expanded clipboard images are downsampled off-main to the largest size
    /// this panel can use instead of lazily decoding the full source bitmap.
    @State private var loadedClipboardImage: NSImage?
    /// 链接元数据（网页标题 + 站点图标），仅 .url kind 后台预加载。
    @State private var linkMeta: LinkMetadataCache.Metadata?
    @State private var isLoadingLinkMetadata = false
    @ObservedObject private var settings = AppSettings.shared
    @ScaledMetric(relativeTo: .body) private var previewTextSize: CGFloat = 12
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    // 直接复用 ClipboardItem 缓存的 headerForeground，避免每次 body 重算 luminance。
    private var headerForeground: Color { item.headerForeground }

    var body: some View {
        VStack(spacing: 0) {
            header
            content
            actionBar
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(DesignTokens.Aurora.cardSurface)
        )
        .overlay(
            // Aurora v2：品牌渐变描边替代单色 accent 描边。
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(DesignTokens.Aurora.brandGradient.opacity(0.6), lineWidth: 1.5)
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .shadow(color: reduceTransparency ? .clear : DesignTokens.Aurora.floatShadowColor, radius: 12, y: 4)
        .shadow(color: reduceTransparency ? .clear : DesignTokens.Aurora.brandGlow.opacity(0.4), radius: 10, y: 0)
        .task(id: item.id) {
            // 预览 A 开启时切到 B：视图 identity 不变原 .task 不会重跑，旧图/
            // 旧链接元数据残留。绑定 item.id 强制重启，先清空再按新条目加载。
            loadedFileImage = nil
            loadedClipboardImage = nil
            linkMeta = nil
            // 若为单图片文件，后台加载避免阻塞主线程。
            // P1-35(4): 预览走 1600px 降采样（与 .image 预览的
            // previewImage(maxPixelSize: 1600) 同口径）——原先
            // NSImage(data:) 全尺寸构造，显示时整图解码。
            if case .file(let urls) = item.kind,
               let url = urls.first,
               urls.count == 1,
               ClipboardItem.isImageFile(url) {
                if let cg = await ClipboardItem.downsampledFileCGImage(url: url, maxPixelSize: 1600) {
                    loadedFileImage = ClipboardItem.makeNSImage(from: cg)
                }
            }
            // 冷数据图片（>3天）：warmUpAsync() 从磁盘加载 TIFF Data + thumbnail。
            // 预览卡片同样需要触发 warmUp，否则全屏预览显示空白。
            if case .image(let data, _) = item.kind, data == nil, item.imageFileURL != nil {
                await item.warmUpAsync()
            }
            if case .image = item.kind {
                loadedClipboardImage = await item.previewImage(maxPixelSize: 1600)
            }
            // 链接条目：后台预加载网页标题 + 站点图标（类 Paste 链接预览）。
            if case .url(let url, _) = item.kind, settings.clipboardLinkPreviewMode == .automatic {
                linkMeta = await LinkMetadataCache.shared.metadata(for: url.absoluteString)
            }
        }
    }

    private var header: some View {
        // 设计稿：[icon][name][badge]  [time][close-btn]
        HStack(spacing: 8) {
            if let icon = item.sourceAppIcon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 22, height: 22)
            }
            Text(item.sourceAppName ?? "未知")
                .scaledSystemFont(13, weight: .semibold)
                .lineLimit(1)
            Text(item.typeLabel)
                .scaledSystemFont(10, weight: .semibold, relativeTo: .caption2)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Capsule().fill(headerForeground.opacity(0.22)))
            Spacer(minLength: 0)
            TimelineView(.periodic(from: .now, by: 60)) { context in
                Text(RelativeTimeFormatter.string(from: item.createdAt, now: context.date))
                    .scaledSystemFont(11, relativeTo: .caption)
                    .foregroundStyle(headerForeground.opacity(0.9))
            }
            // 设计稿：close-btn 22×22，bg rgba(255,255,255,0.2)，白色 X 图标
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(Color.white.opacity(0.2))
                    )
            }
            .buttonStyle(.borderless)
            .help("关闭")
            .accessibilityLabel("关闭预览")
        }
        .foregroundStyle(headerForeground)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            LinearGradient(
                colors: [Color(nsColor: item.sourceAppTint),
                         Color(nsColor: item.sourceAppTint).opacity(0.72)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
        )
        .clipShape(TopRoundedShape(radius: 16))
    }

    @ViewBuilder
    private var content: some View {
        switch item.kind {
        case .text(let s):
            // RTFTextView 支持富文本（保留代码颜色）+ 滚动，可显示完整长文本。
            RTFTextView(contentID: item.id,
                       rtfData: item.rtfData,
                       plainText: s,
                       font: .monospacedSystemFont(ofSize: previewTextSize, weight: .regular))
                .padding(.horizontal, 6)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .image:
            Image(nsImage: loadedClipboardImage ?? item.imageThumbnail ?? NSImage())
                .resizable()
                .aspectRatio(contentMode: .fit)
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .url(let url, _):
            // 链接预览：站点图标 + 网页标题 + host/path/完整 URL 与「打开」按钮。
            // 图标/标题由 LinkMetadataCache 后台预加载，未加载到则回退系统图标 + host。
            VStack(spacing: 12) {
                if let favicon = linkMeta?.favicon {
                    Image(nsImage: favicon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 44, height: 44)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    Image(systemName: "link.circle")
                        .font(.system(size: 44))
                        .foregroundStyle(Color.accentColor)
                }
                // 网页标题（预加载到则作为主标题显示）。
                if let title = linkMeta?.title {
                    Text(title)
                        .scaledSystemFont(15, weight: .semibold, relativeTo: .headline)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
                VStack(spacing: 4) {
                    Text(url.host ?? "")
                        .scaledSystemFont(linkMeta?.title != nil ? 12 : 15,
                                          weight: .semibold,
                                          relativeTo: linkMeta?.title != nil ? .caption : .headline)
                        .foregroundStyle(linkMeta?.title != nil ? .secondary : .primary)
                        .lineLimit(1)
                    if !url.path.isEmpty, url.path != "/" {
                        Text(url.path)
                            .scaledSystemFont(12, relativeTo: .caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                }
                Text(url.absoluteString)
                    .scaledSystemFont(11, design: .monospaced, relativeTo: .caption)
                    .foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .padding(.horizontal, 16)
                if isExpanded {
                    HStack {
                        if settings.clipboardLinkPreviewMode == .manual, linkMeta == nil {
                            Button {
                                loadLinkMetadata(url)
                            } label: {
                                if isLoadingLinkMetadata {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Label("获取预览", systemImage: "arrow.down.circle")
                                }
                            }
                            .disabled(isLoadingLinkMetadata)
                        }
                        Button("在浏览器中打开") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.vertical, 12)
        case .file(let urls):
            // 图片文件预览：已异步加载 NSImage 时显示。
            if let img = loadedFileImage {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding(12)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: urls.count == 1 ? "doc" : "doc.on.doc")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    if let first = urls.first {
                        Text(first.lastPathComponent)
                            .scaledSystemFont(12, relativeTo: .caption)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 16)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .color(let color, let hex):
            VStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 10)
                    .fill(Color(nsColor: color))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(12)
                Text(hex.uppercased())
                    .scaledSystemFont(13, design: .monospaced)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 8)
            }
        }
    }

    private func loadLinkMetadata(_ url: URL) {
        guard !isLoadingLinkMetadata else { return }
        isLoadingLinkMetadata = true
        Task {
            let metadata = await LinkMetadataCache.shared.metadata(for: url.absoluteString,
                                                                   userInitiated: true)
            linkMeta = metadata.title == nil && metadata.favicon == nil ? nil : metadata
            isLoadingLinkMetadata = false
        }
    }

    private var actionBar: some View {
        HStack {
            Text(item.footerText)
                .scaledSystemFont(11, relativeTo: .caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            // Aurora v2：品牌渐变主按钮，替代原生 borderedProminent。
            Button(action: onApply) {
                Label("复制", systemImage: "doc.on.doc")
            }
            .buttonStyle(AuroraPrimaryButtonStyle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(DesignTokens.Aurora.cardSurface.opacity(0.85))
        .clipShape(BottomRoundedShape(radius: 16))
    }
}

/// A single Paste-style preview card with a top-middle-bottom structure:
/// - Top header: app-tinted background, app icon (left), type label + time-
///   ago (right).
/// - Middle: content preview (text / image / URL / file / color).
/// - Bottom footer: transparent floating strip, centered single-line stat.
private struct ClipboardCard: View {
    let item: ClipboardItem
    let isHover: Bool
    /// 预览开启时其他卡片被淡化以突出预览中的卡片。
    var isDimmed: Bool = false
    /// 卡片高度由父 cardStrip 通过 GeometryReader 动态传入，适配不同
    /// 屏幕尺寸的 1/4 屏幕面板高度。最低 120pt 保证内容可见。
    let height: CGFloat

    /// 异步加载的图片文件预览（仅 .file kind 且为单图片文件时）。
    @State private var loadedFileImage: NSImage?
    /// 链接元数据（网页标题 + 站点图标），仅 .url kind 后台预加载。
    @State private var linkMeta: LinkMetadataCache.Metadata?
    @State private var isLoadingLinkMetadata = false
    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    /// Card width stays modest so many cards fit horizontally.
    private let cardWidth = DesignTokens.ClipboardLayout.cardWidth

    /// Decide whether the header text should be light or dark based on the
    /// tint's luminance — keeps the type/time legible on any app color.
    // 直接复用 ClipboardItem 缓存的 headerForeground，避免每次 body 重算 luminance。
    private var headerForeground: Color { item.headerForeground }

    var body: some View {
        VStack(spacing: 0) {
            header
            middle
            footer
        }
        .frame(width: cardWidth, height: height)
        .background(
            // Aurora v2：卡片用自适应 cardSurface（light 纯白 / dark #242429），
            // 与玻璃面板拉开层次；hover 不改变背景填充。
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(DesignTokens.Aurora.cardSurface)
        )
        .overlay {
            // 描边二选一（条件挂载，非 opacity 切换）：
            // 之前渐变描边对所有卡片常驻（lineWidth 0 / opacity 0 仍每帧
            // 求值渐变着色器），快速滚动时 5-10 张可见卡片的渐变求值
            // 是掉帧主因之一。现在非 hover 卡片只画纯色发丝描边，
            // hover 的那一张才挂载渐变描边。
            if isHover {
                // 选中/hover 态：品牌渐变描边 2.5pt——键盘选中与鼠标 hover
                // 合并为同一视觉（isHover 已合并两态），选中反馈清晰明确。
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(DesignTokens.Aurora.brandGradient, lineWidth: 2.5)
            } else {
                // 常驻发丝描边，让卡片在玻璃上边缘清晰。
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(DesignTokens.Aurora.cardBorder, lineWidth: 1)
            }
        }
        // 性能：非 hover 卡片不渲染阴影（radius 0 不触发离屏模糊）。
        // hover 态用品牌色外发光 + 轻微上浮，突出当前操作目标。
        .shadow(color: isHover && !reduceTransparency ? DesignTokens.Aurora.brandGlow : .clear,
                radius: isHover ? 10 : 0, y: isHover ? 4 : 0)
        .scaleEffect(isHover && !reduceMotion ? 1.03 : 1.0)
        .offset(y: isHover && !reduceMotion ? -2 : 0)
        .opacity(isDimmed ? 0.4 : 1.0)
        // hover 视觉即时切换（不加动画）：快速滚动时鼠标掠过会连续触发
        // hover 变化，若带动画则品牌外发光（离屏模糊）会每帧重渲染，
        // 是滚动掉帧的来源之一。列表增删动画仍由父容器 transaction nil 抑制。
        .transaction { $0.animation = nil }
        .task {
            // 单图片文件后台加载缩略图，避免阻塞主线程。
            // P1-35(4): 卡片走 256px 降采样（与 image kind 的 256px 缩略图
            // 同口径）——原先 NSImage(data:) 全尺寸构造，大图文件卡片
            // 滚动时整图解码、内存峰值高。
            if case .file(let urls) = item.kind,
               let url = urls.first,
               urls.count == 1,
               ClipboardItem.isImageFile(url) {
                if let cg = await ClipboardItem.downsampledFileCGImage(url: url, maxPixelSize: 256) {
                    loadedFileImage = ClipboardItem.makeNSImage(from: cg)
                }
            }
            // 冷数据图片（>3天）：从磁盘加载缩略图。
            // 内存优化（本地化）：卡片渲染只需缩略图——warmUpThumbnailOnlyAsync
            // 读盘生成缩略图后丢弃原图 Data（原先 warmUpAsync 会把 Data 常驻内存，
            // 滚动浏览越多图片内存越高）。原图在 reapply/预览时按需读盘。
            if case .image(_, let thumb) = item.kind, thumb == nil, item.imageFileURL != nil {
                await item.warmUpThumbnailOnlyAsync()
            }
            // 链接条目：后台预加载网页标题 + 站点图标（类 Paste 链接预览）。
            // LinkMetadataCache 内部去重 + 缓存，网络失败静默降级。
            if case .url(let url, _) = item.kind, settings.clipboardLinkPreviewMode == .automatic {
                linkMeta = await LinkMetadataCache.shared.metadata(for: url.absoluteString)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(item.typeLabel)，\(item.title)，来源 \(item.sourceAppName ?? "未知应用")")
        .accessibilityValue(item.footerText)
        // 卡片自身不再挂 contextMenu：子视图菜单会遮蔽外层卡片菜单
        // （预览/复制/分组/删除/生成二维码），导致右键只剩单一操作。
    }

    // MARK: - Top header

    private var header: some View {
        // 设计稿：[icon][app-name][type-badge]  [card-time(margin-left:auto)]
        // badge 紧跟 name，时间用 Spacer 推到最右
        HStack(spacing: 6) {
            if let icon = item.sourceAppIcon {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 18, height: 18)
            }
            Text(item.sourceAppName ?? "未知")
                .scaledSystemFont(12, weight: .semibold, relativeTo: .caption)
                .lineLimit(1)
            Text(item.typeLabel)
                .scaledSystemFont(10, weight: .semibold, relativeTo: .caption2)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Capsule().fill(headerForeground.opacity(0.22)))
            Spacer(minLength: 0)
            TimelineView(.periodic(from: .now, by: 60)) { context in
                Text(RelativeTimeFormatter.string(from: item.createdAt, now: context.date))
                    .scaledSystemFont(10, relativeTo: .caption2)
                    .foregroundStyle(headerForeground.opacity(0.85))
            }
        }
        .foregroundStyle(headerForeground)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            // Aurora v2：应用色调对角渐变，比垂直渐变更有层次。
            LinearGradient(
                colors: [Color(nsColor: item.sourceAppTint),
                         Color(nsColor: item.sourceAppTint).opacity(0.72)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
        )
        .clipShape(TopRoundedShape(radius: 14))
    }

    // MARK: - Middle content

    private var middle: some View {
        previewContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.5))
    }

    @ViewBuilder
    private var previewContent: some View {
        switch item.kind {
        case .text(let s):
            // 若有 RTF 富文本（如 VSCode/Xcode 复制的代码），用缓存的
            // AttributedString 渲染保留颜色/字体样式；否则回退普通 Text。
            // 之前每次 body 都重新解析 RTF，100 张卡片滚动时严重卡顿。
            // 现在从 ClipboardItem.cachedAttributedString 取缓存结果。
            if let attr = item.cachedAttributedString {
                Text(attr)
                    .scaledSystemFont(12, design: .monospaced, relativeTo: .caption)
                    .lineLimit(12)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(8)
            } else {
                Text(s.trimmingCharacters(in: .whitespacesAndNewlines))
                    .scaledSystemFont(12, design: .monospaced, relativeTo: .caption)
                    .lineLimit(12)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(8)
            }
            // 注：曾用 .mask 做底部渐隐，但 mask 会强制每张文本卡片离屏渲染，
            // 快速滚动时每帧多次离屏 pass 导致严重掉帧，已移除（性能优先）。
        case .url(let url, _):
            VStack(spacing: 8) {
                // 预加载到的站点图标优先展示，否则回退系统链接图标。
                if let favicon = linkMeta?.favicon {
                    Image(nsImage: favicon)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 30, height: 30)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                } else {
                    Image(systemName: "link.circle")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                }
                // 网页标题（预加载到则显示），下方仍保留 host 便于辨认来源。
                if let title = linkMeta?.title {
                    Text(title)
                        .scaledSystemFont(11, weight: .medium, relativeTo: .caption)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                }
                Text(url.host ?? url.absoluteString)
                    .scaledSystemFont(11, relativeTo: .caption)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                if settings.clipboardLinkPreviewMode == .manual, linkMeta == nil {
                    Button {
                        loadLinkMetadata(url)
                    } label: {
                        if isLoadingLinkMetadata {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.down.circle")
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(isLoadingLinkMetadata)
                    .help("获取链接预览")
                    .accessibilityLabel("获取链接预览")
                }
            }
        case .image:
            Image(nsImage: item.imageThumbnail ?? NSImage())
                .resizable()
                .aspectRatio(contentMode: .fit)
                .padding(8)
        case .file(let urls):
            // 单图片文件已加载缩略图时直接展示，否则显示文件图标。
            if let img = loadedFileImage {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding(8)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: urls.count == 1 ? "doc" : "doc.on.doc")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    if let first = urls.first {
                        Text(first.lastPathComponent)
                            .scaledSystemFont(11, relativeTo: .caption)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                    }
                }
            }
        case .color(let color, let hex):
            VStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color(nsColor: color))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(8)
                Text(hex.uppercased())
                    .scaledSystemFont(11, design: .monospaced, relativeTo: .caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func loadLinkMetadata(_ url: URL) {
        guard !isLoadingLinkMetadata else { return }
        isLoadingLinkMetadata = true
        Task {
            let metadata = await LinkMetadataCache.shared.metadata(for: url.absoluteString,
                                                                   userInitiated: true)
            linkMeta = metadata.title == nil && metadata.favicon == nil ? nil : metadata
            isLoadingLinkMetadata = false
        }
    }

    // MARK: - Bottom footer

    /// 类型圆点颜色：与筛选菜单一致的 6 类固定色。
    private var kindDotColor: Color {
        switch item.contentKind {
        case .text:  return DesignTokens.FilterDot.text
        case .link:  return DesignTokens.FilterDot.link
        case .image: return DesignTokens.FilterDot.image
        case .file:  return DesignTokens.FilterDot.file
        case .color: return DesignTokens.FilterDot.color
        }
    }

    private var footer: some View {
        // Aurora v2：左 = 类型圆点 + 类型名（彩色），右 = 统计信息。
        // 替代原来的居中单行统计，信息层级更清晰。
        HStack(spacing: 5) {
            Circle()
                .fill(kindDotColor)
                .frame(width: 6, height: 6)
            Text(item.typeLabel)
                .scaledSystemFont(10, weight: .semibold, relativeTo: .caption2)
                .foregroundStyle(kindDotColor)
            Spacer(minLength: 0)
            Text(item.footerText)
                .scaledSystemFont(10, relativeTo: .caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.8))
        .clipShape(BottomRoundedShape(radius: 14))
    }
}

/// Clips the top corners with the given radius, leaving the bottom corners
/// square so the header sits flush against the middle content.
nonisolated private struct TopRoundedShape: Shape {
    let radius: CGFloat
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + radius))
        path.addQuadCurve(to: CGPoint(x: rect.minX + radius, y: rect.minY),
                          control: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - radius, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + radius),
                          control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// Clips the bottom corners with the given radius, leaving the top corners
/// square so the footer's top edge sits flush against the middle content.
nonisolated private struct BottomRoundedShape: Shape {
    let radius: CGFloat
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - radius))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - radius, y: rect.maxY),
                          control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + radius, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - radius),
                          control: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
