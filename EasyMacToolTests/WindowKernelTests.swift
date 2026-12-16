import CoreGraphics
import Testing
@testable import EasyMacTool

@Suite("Window kernels")
struct WindowKernelTests {
    @Test func filterShowsVisibleCurrentSpaceAndRespectsSpaceScope() {
        let current = WindowFilterInput(
            isVisible: true, isMinimized: false, isHidden: false, isCurrentSpace: true
        )
        let otherSpace = WindowFilterInput(
            isVisible: true, isMinimized: false, isHidden: false, isCurrentSpace: false
        )
        let unknownSpace = WindowFilterInput(
            isVisible: true, isMinimized: false, isHidden: false, isCurrentSpace: nil
        )

        #expect(WindowFilterResolver.decide(current, minimizedWindows: .hide,
                                            hiddenWindows: .hide,
                                            spacesToShow: .visible) == .show)
        #expect(WindowFilterResolver.decide(otherSpace, minimizedWindows: .hide,
                                            hiddenWindows: .hide,
                                            spacesToShow: .visible) == .hide)
        #expect(WindowFilterResolver.decide(otherSpace, minimizedWindows: .hide,
                                            hiddenWindows: .hide,
                                            spacesToShow: .all) == .show)
        // 空间未知（nil）不参与空间过滤（方案 D5）。
        #expect(WindowFilterResolver.decide(unknownSpace, minimizedWindows: .hide,
                                            hiddenWindows: .hide,
                                            spacesToShow: .visible) == .show)
        // 仅非可见空间：当前空间窗口被隐藏。
        #expect(WindowFilterResolver.decide(current, minimizedWindows: .hide,
                                            hiddenWindows: .hide,
                                            spacesToShow: .nonVisible) == .hide)
        #expect(WindowFilterResolver.decide(otherSpace, minimizedWindows: .hide,
                                            hiddenWindows: .hide,
                                            spacesToShow: .nonVisible) == .show)
    }

    @Test func filterGivesMinimizedAndHiddenPriorityOverVisible() {
        let minimized = WindowFilterInput(
            isVisible: true, isMinimized: true, isHidden: false, isCurrentSpace: false
        )
        let hidden = WindowFilterInput(
            isVisible: false, isMinimized: false, isHidden: true, isCurrentSpace: false
        )

        #expect(WindowFilterResolver.decide(minimized, minimizedWindows: .show,
                                            hiddenWindows: .hide,
                                            spacesToShow: .visible) == .show)
        #expect(WindowFilterResolver.decide(minimized, minimizedWindows: .hide,
                                            hiddenWindows: .hide,
                                            spacesToShow: .visible) == .hide)
        #expect(WindowFilterResolver.decide(hidden, minimizedWindows: .hide,
                                            hiddenWindows: .show,
                                            spacesToShow: .visible) == .show)
        // 「排到末尾」三态：保留但标记降级。
        #expect(WindowFilterResolver.decide(hidden, minimizedWindows: .hide,
                                            hiddenWindows: .atEnd,
                                            spacesToShow: .visible) == .showAtEnd)
        #expect(WindowFilterResolver.decide(minimized, minimizedWindows: .atEnd,
                                            hiddenWindows: .hide,
                                            spacesToShow: .visible) == .showAtEnd)
    }

    @Test func filterHidesFullscreenAccordingToPolicy() {
        let fullscreen = WindowFilterInput(
            isVisible: true, isMinimized: false, isHidden: false,
            isCurrentSpace: true, isFullscreen: true
        )
        #expect(WindowFilterResolver.decide(fullscreen, minimizedWindows: .hide,
                                            hiddenWindows: .hide,
                                            fullscreenWindows: .show,
                                            spacesToShow: .visible) == .show)
        #expect(WindowFilterResolver.decide(fullscreen, minimizedWindows: .hide,
                                            hiddenWindows: .hide,
                                            fullscreenWindows: .atEnd,
                                            spacesToShow: .visible) == .showAtEnd)
        #expect(WindowFilterResolver.decide(fullscreen, minimizedWindows: .hide,
                                            hiddenWindows: .hide,
                                            fullscreenWindows: .hide,
                                            spacesToShow: .visible) == .hide)
    }

    @Test func orderPutsOnScreenBeforeOffScreen() {
        let onScreen = WindowSortKey(
            id: 1, pid: 1, isOffScreen: false, windowRank: 5, appRank: 5,
            title: "B", appName: "Beta"
        )
        let offScreen = WindowSortKey(
            id: 2, pid: 2, isOffScreen: true, windowRank: 1, appRank: 1,
            title: "A", appName: "Alpha"
        )

        #expect(WindowOrderResolver.sortedIndices([offScreen, onScreen]) == [1, 0])
    }

    @Test func orderUsesWindowMRUBeforeAppFallback() {
        let tracked = WindowSortKey(
            id: 1, pid: 1, isOffScreen: false, windowRank: 2, appRank: 1,
            title: "One", appName: "App"
        )
        let untrackedWindow = WindowSortKey(
            id: 2, pid: 2, isOffScreen: false, windowRank: Int.max, appRank: 3,
            title: "Two", appName: "App"
        )
        let untrackedApp = WindowSortKey(
            id: 3, pid: 3, isOffScreen: false, windowRank: Int.max, appRank: 1,
            title: "Three", appName: "Alpha"
        )

        #expect(WindowOrderResolver.sortedIndices(
            [untrackedWindow, tracked, untrackedApp]
        ) == [1, 2, 0])
    }

    @Test func orderSupportsAlphabeticalMode() {
        let beta = WindowSortKey(
            id: 1, pid: 1, isOffScreen: false, windowRank: 0, appRank: 0,
            title: "B", appName: "Beta"
        )
        let alpha = WindowSortKey(
            id: 2, pid: 2, isOffScreen: false, windowRank: 0, appRank: 0,
            title: "A", appName: "Alpha"
        )
        #expect(WindowOrderResolver.sortedIndices(
            [beta, alpha], order: .alphabetical
        ) == [1, 0])
    }

    @Test func orderDemotesAtEndWindowsToTheTail() {
        let normal = WindowSortKey(id: 5, pid: 1, isOffScreen: false, windowRank: 9,
                                   appRank: 9, title: "A", appName: "A")
        let demoted = WindowSortKey(id: 1, pid: 2, isOffScreen: false, windowRank: 1,
                                    appRank: 1, title: "B", appName: "B", isDemoted: true)
        // 非 demoted 在前，即使其 MRU 更差（方案 D2）。
        #expect(WindowOrderResolver.sortedIndices([demoted, normal]) == [1, 0])
    }

    @Test func orderSupportsRecentlyCreatedByWindowID() {
        let older = WindowSortKey(id: 10, pid: 1, isOffScreen: false, windowRank: 1,
                                  appRank: 1, title: "A", appName: "A")
        let newer = WindowSortKey(id: 20, pid: 2, isOffScreen: false, windowRank: 1,
                                  appRank: 1, title: "B", appName: "B")
        #expect(WindowOrderResolver.sortedIndices([newer, older], order: .recentlyCreated) == [1, 0])
        // 离屏排在最后。
        let offScreen = WindowSortKey(id: 30, pid: 3, isOffScreen: true, windowRank: 0,
                                      appRank: 0, title: "C", appName: "C")
        #expect(WindowOrderResolver.sortedIndices([offScreen, older],
                                                  order: .recentlyCreated) == [1, 0])
    }

    @Test func orderGroupsBySpaceNumberWithUnknownLast() {
        let space1 = WindowSortKey(id: 1, pid: 1, isOffScreen: false, windowRank: 3,
                                   appRank: 3, title: "A", appName: "A", spaceNumber: 1)
        let space2 = WindowSortKey(id: 2, pid: 2, isOffScreen: false, windowRank: 1,
                                   appRank: 1, title: "B", appName: "B", spaceNumber: 2)
        let unknown = WindowSortKey(id: 3, pid: 3, isOffScreen: false, windowRank: 0,
                                    appRank: 0, title: "C", appName: "C", spaceNumber: nil)
        #expect(WindowOrderResolver.sortedIndices([unknown, space2, space1], order: .space)
            == [2, 1, 0])
    }

    @Test func pidUnderCursorPicksFrontmostNormalWindow() {
        let point = CGPoint(x: 100, y: 100)
        let refs = [
            OnScreenWindowRef(pid: 1, layer: 25, alpha: 1,
                              bounds: CGRect(x: 0, y: 0, width: 200, height: 200)),
            OnScreenWindowRef(pid: 2, layer: 0, alpha: 1,
                              bounds: CGRect(x: 0, y: 0, width: 200, height: 200)),
            OnScreenWindowRef(pid: 3, layer: 0, alpha: 1,
                              bounds: CGRect(x: 0, y: 0, width: 200, height: 200))
        ]
        // 跳过 layer 25 的系统 UI，命中前→后中第一个普通窗口。
        #expect(WindowOrderResolver.pidUnderCursor(point, frontToBack: refs) == 2)
        // 完全透明窗口不占位。
        let transparent = [
            OnScreenWindowRef(pid: 5, layer: 0, alpha: 0,
                              bounds: CGRect(x: 0, y: 0, width: 200, height: 200)),
            OnScreenWindowRef(pid: 6, layer: 0, alpha: 1,
                              bounds: CGRect(x: 0, y: 0, width: 200, height: 200))
        ]
        #expect(WindowOrderResolver.pidUnderCursor(point, frontToBack: transparent) == 6)
        // 光标不在任何窗口内 → nil。
        #expect(WindowOrderResolver.pidUnderCursor(CGPoint(x: 999, y: 999),
                                                   frontToBack: refs) == nil)
    }

    @Test func selectionAdvancesAndWraps() {
        #expect(SelectionResolver.nextIndex(current: 0, count: 3, direction: 1) == 1)
        #expect(SelectionResolver.nextIndex(current: 2, count: 3, direction: 1) == 0)
        #expect(SelectionResolver.nextIndex(current: 0, count: 3, direction: -1) == 2)
        #expect(SelectionResolver.nextIndex(
            current: 2, count: 3, direction: 1, wraps: false
        ) == nil)
        #expect(SelectionResolver.nextIndex(current: 0, count: 0, direction: 1) == nil)
    }

    @Test func selectionAdjustsAfterRemoval() {
        #expect(SelectionResolver.indexAfterRemoval(
            current: 2, removedIndex: 0, countAfterRemoval: 3
        ) == 1)
        #expect(SelectionResolver.indexAfterRemoval(
            current: 2, removedIndex: 2, countAfterRemoval: 2
        ) == 1)
        #expect(SelectionResolver.indexAfterRemoval(
            current: 1, removedIndex: 2, countAfterRemoval: 2
        ) == 1)
        #expect(SelectionResolver.indexAfterRemoval(
            current: 0, removedIndex: 0, countAfterRemoval: 0
        ) == nil)
    }

    @Test func axMatchPrefersExactWindowID() {
        let candidates = [
            AXWindowMatchCandidate(
                id: 77,
                title: "谁在举报郭德纲？ - Google Chrome",
                frame: CGRect(x: 0, y: 30, width: 2240, height: 1151)
            ),
            AXWindowMatchCandidate(
                id: 78,
                title: "Second Window",
                frame: CGRect(x: 0, y: 0, width: 100, height: 100)
            )
        ]

        #expect(AXWindowMatchResolver.exactIndex(
            in: candidates,
            targetID: 77
        ) == 0)
        #expect(AXWindowMatchResolver.frameFallbackIndex(
            in: candidates,
            targetFrame: CGRect(x: 0, y: 30, width: 2240, height: 1151),
            targetTitle: "认仇人做父"
        ) == 0)
    }

    @Test func axMatchAcceptsUniqueFrameEvenWhenTitleDiffers() {
        let candidates = [
            AXWindowMatchCandidate(
                id: nil,
                title: "谁在举报郭德纲？ - Google Chrome - Matt",
                frame: CGRect(x: 0, y: 30, width: 2240, height: 1151)
            )
        ]

        #expect(AXWindowMatchResolver.frameFallbackIndex(
            in: candidates,
            targetFrame: CGRect(x: 0, y: 30, width: 2240, height: 1151),
            targetTitle: "认仇人做父，把亲爹送上绝路"
        ) == 0)
    }

    @Test func axMatchUsesTitleToDisambiguateSameFrameWindows() {
        let frame = CGRect(x: 0, y: 30, width: 2240, height: 1151)
        let candidates = [
            AXWindowMatchCandidate(id: nil, title: "Profile A", frame: frame),
            AXWindowMatchCandidate(id: nil, title: "认仇人做父", frame: frame)
        ]

        #expect(AXWindowMatchResolver.frameFallbackIndex(
            in: candidates,
            targetFrame: frame,
            targetTitle: "认仇人做父"
        ) == 1)
    }

    @Test func axMatchUsesContainedTitleForChromeSameFrameWindows() {
        let frame = CGRect(x: 0, y: 30, width: 2240, height: 1151)
        let candidates = [
            AXWindowMatchCandidate(
                id: nil,
                title: "Google 账号邮箱 - Google Chrome - DAVIE",
                frame: frame
            ),
            AXWindowMatchCandidate(
                id: nil,
                title: "V2EX - Google Chrome - Matt",
                frame: frame
            )
        ]

        #expect(AXWindowMatchResolver.frameFallbackIndex(
            in: candidates,
            targetFrame: frame,
            targetTitle: "V2EX"
        ) == 1)
        #expect(AXWindowMatchResolver.frameFallbackIndex(
            in: candidates,
            targetFrame: frame,
            targetTitle: "Google 账号邮箱"
        ) == 0)
    }

    @Test func axMatchDoesNotGuessWhenAllSameFrameTitlesDiffer() {
        let frame = CGRect(x: 0, y: 30, width: 2240, height: 1151)
        let candidates = [
            AXWindowMatchCandidate(id: nil, title: "Profile A", frame: frame),
            AXWindowMatchCandidate(id: nil, title: "Profile B", frame: frame)
        ]

        #expect(AXWindowMatchResolver.frameFallbackIndex(
            in: candidates,
            targetFrame: frame,
            targetTitle: "认仇人做父"
        ) == nil)
    }

}
