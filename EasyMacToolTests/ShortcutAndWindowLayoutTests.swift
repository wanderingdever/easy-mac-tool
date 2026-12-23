import CoreGraphics
import Foundation
import Testing
@testable import EasyMacTool

@Suite("Shortcut and window layout policies")
struct ShortcutAndWindowLayoutTests {
    @Test func recordingConsumesShortcutUntilPhysicalRelease() {
        var gate = RecordingGate()
        let session = UUID()
        gate.session = session
        #expect(gate.route(.flagsChanged, key: 54, repeated: false) == .deliver(session))
        #expect(gate.route(.keyDown, key: 48, repeated: false) == .deliver(session))
        gate.session = nil
        #expect(gate.route(.keyDown, key: 48, repeated: true) == .consume)
        #expect(gate.route(.keyUp, key: 48, repeated: false) == .consume)
        #expect(gate.route(.keyDown, key: 48, repeated: false) == .normal)
        #expect(gate.route(.keyUp, key: 48, repeated: false) == .normal)
    }

    @Test func recordingIgnoresRepeatsAndSeparatesConsecutiveSessions() {
        var gate = RecordingGate()
        let first = UUID(), second = UUID()
        gate.session = first
        #expect(gate.route(.keyDown, key: 9, repeated: true) == .consume)
        #expect(gate.route(.keyUp, key: 9, repeated: false) == .normal)
        #expect(gate.route(.keyDown, key: 53, repeated: false) == .deliver(first))
        gate.session = second
        #expect(gate.route(.keyUp, key: 53, repeated: false) == .consume)
        #expect(gate.route(.keyDown, key: 9, repeated: false) == .deliver(second))
        gate.session = nil
        // A lost key-up must not suppress the next fresh press.
        #expect(gate.route(.keyDown, key: 9, repeated: false) == .normal)
    }

    @MainActor @Test func zeroKeyCodeIsAAndLegacyClearedBindingsStayCleared() throws {
        let settings = CaptureSettings()
        let screenshot = settings.shortcut(for: .screenshot)
        #expect(!screenshot.isUnset)
        #expect(settings.action(for: 0, modifiers: [.maskCommand, .maskShift]) == .screenshot)
        #expect(!settings.shortcut(for: EditorHotkeyAction.arrow).isUnset)
        #expect(!settings.shortcut(for: EditorHotkeyAction.selectAllAnnotations).isUnset)

        let decoder = JSONDecoder()
        let cleared = try decoder.decode(CaptureShortcut.self, from: Data(
            #"{"keyCode":0,"modifiersRaw":0}"#.utf8
        ))
        #expect(cleared.isUnset)
        let legacyA = try decoder.decode(CaptureShortcut.self, from: Data(
            #"{"keyCode":0,"modifiersRaw":1179648}"#.utf8
        ))
        #expect(legacyA == screenshot)
        let savedBareA = try JSONEncoder().encode(settings.shortcut(for: EditorHotkeyAction.arrow))
        let savedCleared = try JSONEncoder().encode(cleared)
        #expect(try decoder.decode(CaptureShortcut.self, from: savedBareA).keyCode == 0)
        #expect(try !decoder.decode(CaptureShortcut.self, from: savedBareA).isUnset)
        #expect(try decoder.decode(CaptureShortcut.self, from: savedCleared).isUnset)
    }

    @MainActor @Test func globalShortcutValidationIncludesCaptureAndIgnoresClearedBindings() {
        let capture = CaptureSettings()
        let screenshot = capture.shortcut(for: .screenshot)
        let cleared = ShortcutConfig(name: "未绑定", keyCode: KeyComboFormatter.unboundKeyCode, modifiers: [])
        #expect(AppSettings.globalShortcutConflictDescription(
            keyCode: screenshot.keyCode, modifiers: screenshot.modifiers,
            switcherShortcuts: [cleared], clipboardShortcut: nil, layoutShortcuts: [],
            excludingWindowShortcutID: nil, capture: capture
        ) == "已被截图快捷键使用")
        #expect(AppSettings.globalShortcutConflictDescription(
            keyCode: screenshot.keyCode, modifiers: screenshot.modifiers,
            switcherShortcuts: [cleared], clipboardShortcut: nil, layoutShortcuts: [],
            excludingWindowShortcutID: nil, capture: capture, excludingCaptureAction: .screenshot
        ) == nil)
        #expect(AppSettings.globalShortcutConflictDescription(
            keyCode: cleared.keyCode, modifiers: [],
            switcherShortcuts: [cleared], clipboardShortcut: nil, layoutShortcuts: [],
            excludingWindowShortcutID: nil, capture: capture
        ) == nil)
    }

    @MainActor @Test func captureShortcutEligibilityUsesActionAndRecordingState() {
        let settings = CaptureSettings(screenshotEnabled: false, recordingEnabled: false)
        #expect(settings.routableShortcut(for: .presetArea, screenRecordingAllowed: true, recordingActive: false) == nil)
        #expect(settings.routableShortcut(for: .recording, screenRecordingAllowed: true, recordingActive: false) == nil)
        #expect(settings.routableShortcut(for: .stopRecording, screenRecordingAllowed: false, recordingActive: true) != nil)
        #expect(settings.routableShortcut(for: .stopRecording, screenRecordingAllowed: true, recordingActive: false) == nil)
        for action in [CaptureHotkeyAction.colorPicker, .pinClipboardImage, .mergeImages] {
            #expect(settings.routableShortcut(for: action, screenRecordingAllowed: false, recordingActive: false) != nil)
        }
        #expect(CaptureSettings().routableShortcut(for: .screenshot, screenRecordingAllowed: false, recordingActive: false) == nil)
    }

    @MainActor @Test func restoringShortcutCombosPreservesProfileAndSurvivesReload() throws {
        let suite = "EasyMacTool.shortcut-reset.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        var secondary = ShortcutConfig.defaults[1]
        secondary.name = "自定义反向切换"
        secondary.showMainWindowOnly = true
        secondary.keyCombo = CaptureShortcut()
        settings.shortcuts = [ShortcutConfig.defaults[0], secondary]
        settings.flushForTermination()

        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.shortcuts[1].isUnset)
        reloaded.shortcuts[1].keyCombo = reloaded.shortcuts[1].defaultKeyCombo
        reloaded.flushForTermination()
        let restored = AppSettings(defaults: defaults).shortcuts[1]
        #expect(restored.id == secondary.id)
        #expect(restored.name == secondary.name)
        #expect(restored.showMainWindowOnly)
        #expect(restored.keyCombo == ShortcutConfig.defaults[1].keyCombo)
    }

    @Test func blocksReservedSystemShortcutsOnlyOnExactModifiers() {
        #expect(AppSettings.isReservedSystemCombo(keyCode: 0x0C, modifiers: .maskCommand))
        #expect(AppSettings.isReservedSystemCombo(
            keyCode: 0x35, modifiers: [.maskCommand, .maskAlternate]
        ))
        #expect(!AppSettings.isReservedSystemCombo(
            keyCode: 0x0C, modifiers: [.maskCommand, .maskShift]
        ))
    }

    @MainActor @Test func globalShortcutConflictRejectsLayoutConflictsAndHonorsExclusion() {
        let layout = LayoutShortcut(action: .leftHalf, keyCode: 0x30, modifiers: .maskCommand)
        #expect(AppSettings.globalShortcutConflictDescription(
            keyCode: 0x30,
            modifiers: .maskCommand,
            switcherShortcuts: [],
            clipboardShortcut: nil,
            layoutShortcuts: [layout],
            excludingWindowShortcutID: nil
        ) == "已被窗口布局「左半屏」使用")
        #expect(AppSettings.layoutShortcutConflictDescription(
            keyCode: 0x30,
            modifiers: .maskCommand,
            excludingAction: .leftHalf,
            shortcuts: [layout]
        ) == nil)
    }

    @MainActor @Test func globalShortcutConflictChecksSwitcherAndClipboardShortcuts() {
        let switcher = ShortcutConfig(name: "测试", keyCode: 0x30, modifiers: .maskCommand)
        #expect(AppSettings.globalShortcutConflictDescription(
            keyCode: 0x30,
            modifiers: .maskCommand,
            switcherShortcuts: [switcher],
            clipboardShortcut: nil,
            layoutShortcuts: [],
            excludingWindowShortcutID: nil
        ) == "已被窗口切换快捷键「测试」使用")

        let clipboard = ShortcutConfig(name: "剪贴板", keyCode: 0x09, modifiers: [.maskCommand, .maskShift])
        #expect(AppSettings.globalShortcutConflictDescription(
            keyCode: 0x09,
            modifiers: [.maskCommand, .maskShift],
            switcherShortcuts: [],
            clipboardShortcut: clipboard,
            layoutShortcuts: [],
            excludingWindowShortcutID: nil
        ) == "已被剪切板快捷键使用")
    }

    @Test func fallbackWindowIDIsStableAndUsesMarkerBits() {
        let first = WindowEnumerator.fallbackWindowID(pid: 42, title: "T", windowIndex: 0)
        let second = WindowEnumerator.fallbackWindowID(pid: 42, title: "T", windowIndex: 0)
        #expect(first == second)
        #expect(first & 0xF0000000 == 0xF0000000)
        #expect(first != WindowEnumerator.fallbackWindowID(pid: 43, title: "T", windowIndex: 0))
        #expect(first != WindowEnumerator.fallbackWindowID(pid: 42, title: "T", windowIndex: 1))
    }

    @MainActor @Test func shortcutConfigBackwardCompatibilityDefaultsNewFields() throws {
        let json = """
        {
          "id": "11111111-1111-1111-1111-111111111111",
          "name": "默认",
          "keyCode": 48,
          "modifiersRaw": 1048576,
          "showMinimized": false,
          "showHidden": false,
          "currentSpaceOnly": true,
          "releaseBehavior": "focus",
          "previewSize": "small",
          "isDefault": true
        }
        """
        let data = try #require(json.data(using: .utf8))
        let decoded = try JSONDecoder().decode(ShortcutConfig.self, from: data)

        // 旧 Bool → 三态迁移；旧 currentSpaceOnly=true → 仅可见空间。
        #expect(decoded.minimizedWindows == .hide)
        #expect(decoded.hiddenWindows == .hide)
        #expect(decoded.fullscreenWindows == .show)
        #expect(decoded.spacesToShow == .visible)
        #expect(decoded.showWindowless)
        #expect(!decoded.showMainWindowOnly)
        #expect(decoded.screensToShow == .all)
        #expect(decoded.tabGrouping == .singleWindow)
        #expect(decoded.appsToShow == .all)
        #expect(decoded.windowOrder == .recentlyFocused)
        #expect(decoded.excludedBundleIDs.isEmpty)
        #expect(decoded.styleOverride == nil)
    }

    @MainActor @Test func shortcutConfigMigratesLegacyBoolsToShowHowTriState() throws {
        let json = """
        {
          "id": "22222222-2222-2222-2222-222222222222",
          "name": "旧配置",
          "keyCode": 48,
          "modifiersRaw": 1048576,
          "showMinimized": true,
          "showHidden": true,
          "showFullscreen": false,
          "currentSpaceOnly": false,
          "isDefault": false
        }
        """
        let data = try #require(json.data(using: .utf8))
        let decoded = try JSONDecoder().decode(ShortcutConfig.self, from: data)

        #expect(decoded.minimizedWindows == .show)
        #expect(decoded.hiddenWindows == .show)
        #expect(decoded.fullscreenWindows == .hide)
        // 旧 currentSpaceOnly=false → 全部空间。
        #expect(decoded.spacesToShow == .all)
    }

    @MainActor @Test func shortcutConfigRoundTripsNewPhaseOneFields() throws {
        var config = ShortcutConfig(name: "新", keyCode: 0x30, modifiers: .maskCommand)
        config.spacesToShow = .nonVisible
        config.minimizedWindows = .atEnd
        config.hiddenWindows = .atEnd
        config.fullscreenWindows = .hide
        config.appsToShow = .appUnderCursor
        config.windowOrder = .space
        config.excludedBundleIDs = ["com.foo.bar"]
        config.styleOverride = .appIcons

        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(ShortcutConfig.self, from: data)

        #expect(decoded.spacesToShow == .nonVisible)
        #expect(decoded.minimizedWindows == .atEnd)
        #expect(decoded.hiddenWindows == .atEnd)
        #expect(decoded.fullscreenWindows == .hide)
        #expect(decoded.appsToShow == .appUnderCursor)
        #expect(decoded.windowOrder == .space)
        #expect(decoded.excludedBundleIDs == ["com.foo.bar"])
        #expect(decoded.styleOverride == .appIcons)
    }

    @Test func normalizesInvalidMonitorIntervals() {
        #expect(AppSettings.normalizedMonitorInterval(-10) == 1)
        #expect(AppSettings.normalizedMonitorInterval(0) == 1)
        #expect(AppSettings.normalizedMonitorInterval(5) == 5)
    }

    @Test func mapsRadialAnglesAcrossWraparound() {
        #expect(RadialSector.sector(forAngleDegrees: 0) == .right)
        #expect(RadialSector.sector(forAngleDegrees: 90) == .top)
        #expect(RadialSector.sector(forAngleDegrees: -90) == .bottom)
        #expect(RadialSector.sector(forAngleDegrees: 359) == .right)
    }

    @Test func formatsTheNonContiguousANSIKeypadRow() {
        let codes: [CGKeyCode] = [0x1D, 0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19]
        for (digit, code) in codes.enumerated() {
            #expect(KeyComboFormatter.format(keyCode: code, modifiers: []) == String(digit))
        }
        #expect(KeyComboFormatter.format(keyCode: 0x1E, modifiers: []) == "Key30")
    }

    @Test func preservesNegativeScreenOrigins() {
        let screen = CGRect(x: -1920, y: 120, width: 1920, height: 1080)
        #expect(WindowLayoutManager.targetFrame(for: .leftHalf, visibleFrame: screen)
            == CGRect(x: -1920, y: 120, width: 960, height: 1080))
        #expect(WindowLayoutManager.targetFrame(for: .topRight, visibleFrame: screen)
            == CGRect(x: -960, y: 660, width: 960, height: 540))
        #expect(WindowLayoutManager.targetFrame(for: .fullScreen, visibleFrame: screen) == screen)
    }

    // MARK: - Phase 2: 动作能力补齐

    @Test func mapsThirdsAndFourthsProportionally() {
        let screen = CGRect(x: 0, y: 0, width: 1200, height: 900)
        #expect(framesApproximatelyEqual(
            WindowLayoutManager.targetFrame(for: .leftThird, visibleFrame: screen),
            CGRect(x: 0, y: 0, width: 400, height: 900)))
        #expect(framesApproximatelyEqual(
            WindowLayoutManager.targetFrame(for: .horizontalCenterThird, visibleFrame: screen),
            CGRect(x: 400, y: 0, width: 400, height: 900)))
        #expect(framesApproximatelyEqual(
            WindowLayoutManager.targetFrame(for: .rightTwoThirds, visibleFrame: screen),
            CGRect(x: 400, y: 0, width: 800, height: 900)))
        // y 向上：上 1/3 位于顶部条带（原点 y = 600）。
        #expect(framesApproximatelyEqual(
            WindowLayoutManager.targetFrame(for: .topThird, visibleFrame: screen),
            CGRect(x: 0, y: 600, width: 1200, height: 300)))
        #expect(framesApproximatelyEqual(
            WindowLayoutManager.targetFrame(for: .bottomTwoThirds, visibleFrame: screen),
            CGRect(x: 0, y: 0, width: 1200, height: 600)))
        #expect(framesApproximatelyEqual(
            WindowLayoutManager.targetFrame(for: .secondFourth, visibleFrame: screen),
            CGRect(x: 300, y: 0, width: 300, height: 900)))
        // 几乎最大化：占可用区 98%（四边各留 1%）。
        #expect(framesApproximatelyEqual(
            WindowLayoutManager.targetFrame(for: .almostMaximize, visibleFrame: screen),
            CGRect(x: 12, y: 9, width: 1176, height: 882)))
    }

    @Test func centerKeepsWindowSizeAndCentersIt() {
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 800)
        #expect(WindowLayoutManager.targetFrame(for: .center,
                                                visibleFrame: screen,
                                                windowSize: CGSize(width: 400, height: 300))
            == CGRect(x: 300, y: 250, width: 400, height: 300))
    }

    @Test func everyProportionalActionStaysInsideVisibleFrame() {
        let screen = CGRect(x: -1920, y: 120, width: 1920, height: 1080)
        for action in WindowLayoutAction.allCases where action.multiplyValues != nil {
            let frame = WindowLayoutManager.targetFrame(for: action, visibleFrame: screen)
            #expect(screen.contains(frame), "\(action.rawValue) escaped the visible frame")
        }
    }

    @Test func onlyOriginalActionsRemainInRadialMenu() {
        // 新增动作不得进入径向菜单（本轮径向交互不变）。
        let radialActions = Set(RadialSector.allCases.map(\.action))
        #expect(radialActions.count == 8)
        #expect(!radialActions.contains(.leftThird))
        #expect(!radialActions.contains(.center))
    }

    // MARK: - Phase 1: 几何辅助函数

    @Test func geometryDetectsTouchingEdgesAndAnchorsConstrainedWindows() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let leftHalf = CGRect(x: 0, y: 0, width: 500, height: 800)
        let edges = WindowLayoutGeometry.edgesTouching(leftHalf, in: bounds)
        #expect(edges.contains(.leading))
        #expect(edges.contains(.top))
        #expect(edges.contains(.bottom))
        #expect(!edges.contains(.trailing))

        // 实际宽度更窄 ⇒ 左边与上下边仍贴合（y 向上：上边 = maxY 对齐）。
        let anchored = WindowLayoutGeometry.anchoredFrame(
            for: CGSize(width: 300, height: 800),
            within: leftHalf,
            targetEdges: edges,
            bounds: bounds)
        #expect(anchored == CGRect(x: 0, y: 0, width: 300, height: 800))

        // 右侧贴合 ⇒ maxX 对齐。
        let rightHalf = CGRect(x: 500, y: 0, width: 500, height: 800)
        let rightEdges = WindowLayoutGeometry.edgesTouching(rightHalf, in: bounds)
        let anchoredRight = WindowLayoutGeometry.anchoredFrame(
            for: CGSize(width: 300, height: 800),
            within: rightHalf,
            targetEdges: rightEdges,
            bounds: bounds)
        #expect(anchoredRight.maxX == rightHalf.maxX)
        #expect(anchoredRight.minX == 700)
    }

    @Test func geometryCentersAndPushesInsideBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        #expect(WindowLayoutGeometry.centered(size: CGSize(width: 200, height: 100), in: bounds)
            == CGRect(x: 400, y: 350, width: 200, height: 100))

        let escaped = CGRect(x: 950, y: 750, width: 200, height: 100)
        let pushed = WindowLayoutGeometry.pushedInside(escaped, bounds: bounds)
        #expect(pushed.maxX <= bounds.maxX)
        #expect(pushed.maxY <= bounds.maxY)
        #expect(pushed == CGRect(x: 800, y: 700, width: 200, height: 100))
    }

    // MARK: - Phase 3: 拖拽吸附分区

    @Test func snapZoneResolverMapsScreenEdges() {
        let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        func resolve(_ point: CGPoint, current: WindowLayoutAction? = nil) -> WindowLayoutAction? {
            WindowSnapZoneResolver.resolve(mouseLocation: point,
                                           currentAction: current,
                                           screenFrame: screen,
                                           menuBarHeight: 25)
        }

        // 左边缘：贴顶 → 左上角；中部 → 左半屏（16:9 屏的短轴不启用三分）；贴底 → 左下角。
        #expect(resolve(CGPoint(x: 2, y: 1075)) == .topLeft)
        #expect(resolve(CGPoint(x: 2, y: 540)) == .leftHalf)
        #expect(resolve(CGPoint(x: 2, y: 5)) == .bottomLeft)

        // 底边：贴左 → 左下角；中心区默认 → 下半屏。
        #expect(resolve(CGPoint(x: 12, y: 2)) == .bottomLeft)
        #expect(resolve(CGPoint(x: 960, y: 2)) == .bottomHalf)
        // 中心区：自本边缘外区进入 → 中心三分条；已选中本边缘半屏 → 保持稳定。
        #expect(resolve(CGPoint(x: 960, y: 2), current: .leftThird) == .horizontalCenterThird)
        #expect(resolve(CGPoint(x: 960, y: 2), current: .bottomHalf) == .bottomHalf)

        // 顶边：中部 → 全屏（最大化）；近左右 20% → 上半屏；极端两端 → 角。
        #expect(resolve(CGPoint(x: 960, y: 1075)) == .fullScreen)
        #expect(resolve(CGPoint(x: 300, y: 1075)) == .topHalf)
        #expect(resolve(CGPoint(x: 12, y: 1075)) == .topLeft)

        // 屏幕中央 → 不吸附。
        #expect(resolve(CGPoint(x: 960, y: 540)) == nil)
    }

    @Test func snapZoneResolverEnablesThirdsOnNearSquareScreens() {
        // 近正方屏（4:3 附近）：长短轴均启用三分 ⇒ 左边缘靠上位置应给上 1/3。
        let screen = CGRect(x: 0, y: 0, width: 1200, height: 1000)
        let action = WindowSnapZoneResolver.resolve(mouseLocation: CGPoint(x: 2, y: 850),
                                                    currentAction: nil,
                                                    screenFrame: screen,
                                                    menuBarHeight: 0)
        #expect(action == .topThird)
    }

    private func framesApproximatelyEqual(_ lhs: CGRect, _ rhs: CGRect,
                                          tolerance: CGFloat = 0.001) -> Bool {
        abs(lhs.minX - rhs.minX) <= tolerance
            && abs(lhs.minY - rhs.minY) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance
            && abs(lhs.height - rhs.height) <= tolerance
    }

    @Test func metricHistoryKeepsOldestToNewestOrderWithoutShifting() {
        var history = MetricHistory(capacity: 3)
        history.push(1)
        history.push(2)
        #expect(history.values == [1, 2])
        history.push(3)
        history.push(4)
        #expect(history.values == [2, 3, 4])
        history.push(5)
        #expect(history.values == [3, 4, 5])
    }

    @MainActor @Test func parsesCSSRGBChannelsWithoutAmbiguousNormalization() throws {
        let (_, darkRedHex) = try #require(ColorStringParser.parse("rgb(1, 0, 0)"))
        #expect(darkRedHex == "#010000")
        let (_, redHex) = try #require(ColorStringParser.parse("rgba(255, 0, 0, 0.5)"))
        #expect(redHex == "#FF0000")
        #expect(ColorStringParser.parse("rgb(256, 0, 0)") == nil)
        #expect(ColorStringParser.parse("rgba(0, 0, 0, 2)") == nil)
    }
}

@MainActor
@Suite("布局写入与撤销")
struct WindowLayoutHistoryTests {
    let initial = CGRect(x: 25, y: 60, width: 570, height: 412)
    let left = CGRect(x: 0, y: 66, width: 1280, height: 1344)
    let right = CGRect(x: 1280, y: 66, width: 1280, height: 1344)

    @Test func undoAndNewLayoutPreserveOriginal() {
        var history = WindowLayoutRecords()
        history.commit(id: 1, action: .leftHalf, before: initial, after: left)
        history.commit(id: 1, action: .rightHalf, before: left, after: right)
        #expect(history.destination(for: .undo, id: 1) == left)
        // Looking up an undo must not consume it before the write succeeds.
        #expect(history.destination(for: .undo, id: 1) == left)
        history.commit(id: 1, action: .undo, before: right, after: left)
        history.commit(id: 1, action: .almostMaximize, before: left, after: left.union(right))
        #expect(history.destination(for: .initialFrame, id: 1) == initial)
        history.commit(id: 1, action: .initialFrame, before: left.union(right), after: initial)
        #expect(history.destination(for: .undo, id: 1) == nil)
    }

    @Test func userMovementAndRepeatedLayouts() {
        var history = WindowLayoutRecords()
        history.commit(id: 2, action: .leftHalf, before: initial, after: left)
        history.commit(id: 2, action: .leftHalf, before: left, after: left)
        #expect(history.destination(for: .undo, id: 2) == initial)
        let moved = left.offsetBy(dx: -2000, dy: 240)
        history.commit(id: 2, action: .rightHalf, before: moved, after: right)
        #expect(history.destination(for: .initialFrame, id: 2) == moved)
        history.forget(id: 2)
        #expect(history.destination(for: .undo, id: 2) == nil)
    }
}
