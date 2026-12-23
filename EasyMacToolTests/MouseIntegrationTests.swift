import AppKit
import Testing
@testable import EasyMacTool

@Suite("鼠标与键盘集成")
struct MouseIntegrationTests {
    private func event(_ type: CGEventType, _ button: Int, x: Int64 = 0, y: Int64 = 0) throws -> CGEvent {
        let e = try #require(CGEvent(source: nil))
        e.type = type
        e.flags = []
        e.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        e.setIntegerValueField(.mouseEventDeltaX, value: x)
        e.setIntegerValueField(.mouseEventDeltaY, value: y)
        return e
    }

    @Test func savedRulesSurviveRemovalOfMigrationAndToggle() throws {
        var value = MouseConfiguration(enabled: true)
        value.global.rules = [MouseRule(), MouseRule(button: 4, action: .forward),
                              MouseRule(button: 5, action: .switcher),
                              MouseRule(button: 5, trigger: .left, action: .launch, app: "Finder")]
        value.global.scroll.duration = 20
        for _ in 0..<20 {
            value.enabled.toggle()
            #expect(try MouseConfiguration.decode(JSONEncoder().encode(value)) == value)
        }
        value.version = 999
        #expect(throws: (any Error).self) { try MouseConfiguration.decode(JSONEncoder().encode(value)) }
    }

    @Test func legacyProfileKeepsWorkingWhenNewFieldsAppear() throws {
        var value = MouseConfiguration(enabled: true)
        value.global.rules = [MouseRule(button: 5, action: .radialMenu),
                              MouseRule(button: 3, action: .back)]
        value.global.scroll.duration = 20
        // 模拟旧版本存下的配置：缺少后来新增的字段，解码时按默认值补齐。
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
        object.removeValue(forKey: "inertia")
        var global = try #require(object["global"] as? [String: Any])
        global.removeValue(forKey: "inheritKeys")
        var rules = try #require(global["rules"] as? [[String: Any]])
        rules[0].removeValue(forKey: "bidirectional")
        global["rules"] = rules
        object["global"] = global
        let restored = try MouseConfiguration.decode(try JSONSerialization.data(withJSONObject: object))
        #expect(restored.enabled)
        #expect(restored.global.rules.map(\.action) == [.radialMenu, .back])
        #expect(restored.inertia)
        #expect(restored.global.inheritKeys)
        #expect(restored.global.scroll.duration == 20)
    }

    @Test func holdRepeatsAndCancelsClick() {
        let rule = MouseRule(trigger:.hold, repeating:true)
        var g = MouseGesture(button:3,rules:[rule],origin:.zero,began:1)
        #expect(g.tick(at:1.49,delay:0.5,interval:0.1) == nil)
        #expect(g.tick(at:1.5,delay:0.5,interval:0.1) == rule)
        #expect(g.tick(at:1.51,delay:0.5,interval:0.1) == nil)
        #expect(g.tick(at:1.61,delay:0.5,interval:0.1) == rule)
        #expect(g.consumed)
    }

    @Test func appOverrideAndExclusion() {
        var config = MouseConfiguration()
        config.global.rules = [MouseRule(), MouseRule(button:4, action:.forward)]
        config.exceptions = [InputProfile(bundle:"test", rules:[MouseRule(action:.clipboard)])]
        #expect(config.resolve("test").rules.map(\.action) == [.clipboard,.forward])
        #expect(config.resolve("elsewhere").rules.map(\.action) == [.back,.forward])
        config.exceptions[0].inheritButtons = false
        #expect(config.resolve("test").rules.count == 1)
        config.exceptions[0].disabled = true
        #expect(config.resolve("test").disabled)
    }

    @Test func rawClickFallbackAndPriority() throws {
        var replayed: [CGEventType] = []
        let router = InputRouter(deliver: { _ in }, replay: { replayed.append($0.type) })
        let down = try event(.otherMouseDown, 3), up = try event(.otherMouseUp,3)
        let config = MouseConfiguration(enabled:true,global:InputProfile(rules:[MouseRule(trigger:.up),MouseRule(button:2)]))
        router.configure(config, profile:config.resolve(""))
        // Middle clicks now belong to the same router as every other button.
        #expect(router.route(.otherMouseDown,try event(.otherMouseDown,2)))
        #expect(router.route(.otherMouseUp,try event(.otherMouseUp,2)))
        #expect(router.health.stats.matches == 1)
        #expect(router.route(.otherMouseDown,down))
        #expect(router.route(.otherMouseUp,up))
        #expect(replayed == [.otherMouseDown,.otherMouseUp])
        #expect(router.route(.otherMouseDown,down))
        let drag = try event(.otherMouseDragged,3,y:-45)
        #expect(!router.route(.otherMouseDragged,drag))
        #expect(drag.type == .mouseMoved)
        #expect(router.route(.otherMouseUp,up))
        #expect(router.health.stats.matches == 2)
        #expect(replayed.count == 2)
        router.detach()
    }

    @Test @MainActor func outsideClicksMustBelongToCurrentPanel() {
        let frame = CGRect(x: 20, y: 20, width: 300, height: 200)
        #expect(!OverlayPanelController.shouldDismiss(click: 1, presentedAt: 2, location: .zero, frame: frame))
        #expect(!OverlayPanelController.shouldDismiss(click: 3, presentedAt: nil, location: .zero, frame: frame))
        #expect(!OverlayPanelController.shouldDismiss(click: 3, presentedAt: 2, location: CGPoint(x: 30, y: 30), frame: frame))
        #expect(OverlayPanelController.shouldDismiss(click: 3, presentedAt: 2, location: .zero, frame: frame))
    }

    @Test @MainActor func transientEmptyRefreshDoesNotDismissPanel() async {
        for batch in [[[1]], [[], [2]], [[], []]] {
            var samples = batch
            let result = await WindowStateStore.confirmedRefresh(delay: .zero) { samples.removeFirst() }
            #expect(result == batch.last)
            #expect(samples.isEmpty)
        }
    }

    @Test @MainActor func thumbPanelReleaseSurvivesStorageAndDispatch() throws {
        for mode in [ShortcutConfig.ReleaseBehavior?.none, .hold, .focus] {
            let rule = MouseRule(button: 5, action: .switcher, panelRelease: mode)
            var swipe = MouseRule(button: 5, trigger: .right)
            swipe.useSystemAppSwitcher()
            let config = MouseConfiguration(enabled: true, global: InputProfile(rules: [rule, swipe]))
            let restored = try MouseConfiguration.decode(JSONEncoder().encode(config))
            let actions = MappedActions()
            let router = InputRouter(deliver: { actions.record($0) })
            router.configure(restored, profile: restored.resolve(""))
            for down in [true, false] { router.vendor(5, down: down, point: .zero, flags: []) }
            router.vendor(5, down: true, point: .zero, flags: [])
            router.vendorMotion(80, 0)
            router.vendor(5, down: false, point: .zero, flags: [])
            router.detach()
            #expect(actions.rules == [rule, swipe])
            let clicked = try #require(actions.rules.first)
            let shortcut = try #require(HotkeyManager.mousePanelShortcut(ShortcutConfig.defaults, behavior: clicked.panelBehavior))
            #expect(shortcut.releaseBehavior == (mode ?? .hold))
            for visible in [false, true] {
                var events: [String] = []
                HotkeyManager.dispatchMousePanel(shortcut, visible: visible) { event in
                    switch event {
                    case .openMousePanel: events.append("open")
                    case .activate: events.append("focus")
                    case .next: events.append("next")
                    default: Issue.record("Unexpected panel action")
                    }
                }
                let expected = mode == .focus ? (visible ? ["focus"] : ["open", "focus"]) : (visible ? ["next"] : ["open"])
                #expect(events == expected)
            }
        }
    }

    @Test func vendorMotionTimeoutAndReconnect() throws {
        let router = InputRouter(deliver: { _ in })
        let config = MouseConfiguration(enabled:true,global:InputProfile(rules:[
            MouseRule(button:5,action:.switcher),MouseRule(button:5,trigger:.right,action:.forward)
        ]))
        router.configure(config,profile:config.resolve(""))
        func press(_ state: Bool) { router.vendor(5,down:state,point:.zero,flags:[]) }
        press(true)
        _ = router.route(.mouseMoved,try event(.mouseMoved,0,x:42))
        press(false)
        #expect(router.health.stats.matches == 1)
        press(true)
        router.reset()
        press(false)
        #expect(router.health.stats.matches == 1)
        press(true)
        press(false)
        #expect(router.health.stats.matches == 2)
        router.detach()
    }

    @Test func keyPairSurvivesAppChange() throws {
        let router = InputRouter(deliver: { _ in })
        let remap = MouseRule(trigger:.key,source:0,action:.shortcut,key:1,flags:0,bidirectional:true)
        let c = MouseConfiguration(enabled:true,global:InputProfile(rules:[remap]))
        router.configure(c,profile:c.resolve(""))
        #expect(c.resolve("").rules.count == 2)
        let first = try event(.keyDown,0), last = try event(.keyUp,0)
        first.setIntegerValueField(.keyboardEventKeycode,value:0)
        last.setIntegerValueField(.keyboardEventKeycode,value:0)
        #expect(!router.keyDown(first))
        #expect(first.getIntegerValueField(.keyboardEventKeycode) == 1)
        router.configure(c,profile:InputProfile(disabled:true))
        #expect(!router.keyUp(last))
        #expect(last.getIntegerValueField(.keyboardEventKeycode) == 1)
    }

    @Test func replay100k() throws {
        let input = InputRouter(deliver: { _ in })
        let p = InputProfile(rules:[MouseRule(button:5,action:.switcher),MouseRule(button:5,trigger:.left,action:.launch,app:"Finder")])
        input.configure(MouseConfiguration(enabled:true),profile:p)
        let down = try event(.otherMouseDown,5), up = try event(.otherMouseUp,5)
        let move = try event(.otherMouseDragged,5,x:-8)
        var timings: [UInt64] = []
        timings.reserveCapacity(100000)
        for i in 0..<100000 {
            let e = i % 10 == 0 ? down : i % 10 == 9 ? up : move
            let type: CGEventType = e === down ? .otherMouseDown : e === up ? .otherMouseUp : .otherMouseDragged
            e.type = type
            e.setIntegerValueField(.mouseEventButtonNumber,value:5)
            let start = DispatchTime.now().uptimeNanoseconds
            _ = input.route(type,e)
            timings.append(DispatchTime.now().uptimeNanoseconds - start)
        }
        input.detach()
        let p99 = timings.sorted()[98999]
        print("InputRouter 100k replay, p99 \(p99) ns")
        #expect(input.health.stats.events == 100000)
        #expect(input.health.stats.matches == 10000)
        #expect(p99 < 1_000_000)
    }
}

extension MouseIntegrationTests {
    @Test func recoveryRequiresUnobservedMotion() {
        var watch = InputActivityWatch()
        func healthy(_ x: Int, _ count: Int, pause: Bool = false) -> Bool {
            watch.check(cursor: CGPoint(x:x,y:0), count:count, suspended:pause)
        }
        #expect(healthy(0,0))
        #expect(healthy(0,0))
        #expect(healthy(1,0))
        #expect(!healthy(2,0))
        #expect(healthy(3,1))
        #expect(healthy(4,1,pause:true))
        #expect(healthy(5,1))
        #expect(healthy(6,1))
        #expect(healthy(7,2))
    }

    @Test func twoMissingSamplesAfterPhysicalPress() {
        let probe = PhysicalButtonProbe(button:.center)
        probe.observe(false)
        probe.observe(false)
        #expect(!probe.released)
        probe.observe(true)
        probe.observe(false)
        #expect(!probe.released)
        probe.observe(true)
        probe.observe(false)
        probe.observe(false)
        #expect(probe.released)
    }

    @Test func disconnectDoesNotDispatchClick() {
        let input = InputRouter(deliver: { _ in Issue.record("Disconnect fired a click") })
        let profile = InputProfile(rules:[MouseRule(button:5,action:.switcher)])
        input.configure(MouseConfiguration(enabled:true), profile:profile)
        input.vendor(5,down:true,point:.zero,flags:[])
        input.vendor(5,down:nil,point:.zero,flags:[])
        input.vendor(5,down:false,point:.zero,flags:[])
        #expect(input.health.stats.matches == 0)
        input.detach()
    }

    @Test func syntheticEventsDoNotLoopAndWheelTriggersOnlyOnce() throws {
        let input = InputRouter(deliver: { _ in })
        let profile = InputProfile(rules:[MouseRule(),MouseRule(trigger:.wheelUp,action:.zoomIn)])
        input.configure(MouseConfiguration(enabled:true),profile:profile)
        // Quartz can preserve the first source tag on subsequent writes.
        func wheel(_ tag: Int64) throws -> CGEvent {
            let e = try #require(CGEvent(scrollWheelEvent2Source:nil,units:.line,wheelCount:1,wheel1:1,wheel2:0,wheel3:0))
            e.setIntegerValueField(.eventSourceUserData,value:tag)
            try #require(e.getIntegerValueField(.eventSourceUserData) == tag)
            return e
        }
        #expect(input.route(.otherMouseDown,try event(.otherMouseDown,3)))
        for tag in [HotkeyManager.syntheticMarker, 0x6361_7063_0001] {
            #expect(!input.route(.scrollWheel,try wheel(tag)))
        }
        #expect(input.health.stats.matches == 0)
        #expect(input.route(.scrollWheel,try wheel(0)))
        #expect(input.route(.otherMouseUp,try event(.otherMouseUp,3)))
        #expect(input.health.stats.matches == 1)
        input.detach()
    }

    @Test func twoFingerPhaseEndsOrCancels() throws {
        var phases = [Int64]()
        let input = InputRouter(deliver:{ _ in },replay:{ e in
            phases.append(e.getIntegerValueField(.scrollWheelEventScrollPhase))
        })
        let profile = InputProfile(rules:[MouseRule(action:.twoFingerScroll)])
        input.configure(MouseConfiguration(enabled:true),profile:profile)
        for cancel in [false,true] {
            #expect(input.route(.otherMouseDown,try event(.otherMouseDown,3)))
            for _ in 0..<2 { _ = input.route(.otherMouseDragged,try event(.otherMouseDragged,3,x:1)) }
            if cancel { input.reset() }
            else { #expect(input.route(.otherMouseUp,try event(.otherMouseUp,3))) }
        }
        #expect(phases == [1,2,4,1,2,8])
        input.detach()
    }

    @Test func programmableKeyExcludesProtectedControls() {
        let rows = [0x50,0x51,0x52,0xC3,0xD0,0xC4,0xC4,0x1A2].map {
            [UInt8($0 >> 8), UInt8($0 & 255), 0, 0, 0x20]
        }
        #expect(MouseHID.mappable(rows + [[0,32,0,0,0],[0]]) == [0xC4,0x1A2])
    }
}

extension MouseIntegrationTests {
    @Test func thirdPartyTagsOnReplayedClicksCannotReenter() throws {
        var result: [CGEvent] = []
        let input = InputRouter(deliver: { _ in Issue.record("Unexpected gesture") },replay:{ result.append($0) })
        let p = InputProfile(rules:[MouseRule(trigger:.up)])
        input.configure(MouseConfiguration(enabled:true),profile:p)
        for type in [CGEventType.otherMouseDown,.otherMouseUp] {
            let e = try event(type,3)
            e.setIntegerValueField(.eventSourceUserData,value:42)
            #expect(input.route(type,e))
        }
        #expect(result.map(\.type) == [.otherMouseDown,.otherMouseUp])
        for e in result {
            #expect(e.getIntegerValueField(.eventSourceUserData) == HotkeyManager.syntheticMarker)
            #expect(e.getIntegerValueField(.mouseEventButtonNumber) == 3)
            #expect(!input.route(e.type,e))
        }
        input.detach()
    }
}

private nonisolated final class MappedActions: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [MouseRule] = []
    func record(_ rule: MouseRule) { lock.withLock { values.append(rule) } }
    var rules: [MouseRule] { lock.withLock { values } }
}

extension MouseIntegrationTests {
    @Test func sharedThumbReportsRouteExactCustomActionsAndNeverReleaseAnotherDiversion() throws {
        let actions = MappedActions()
        let router = InputRouter(deliver: { actions.record($0) })
        defer { router.detach() }
        let rules = [
            MouseRule(button: 5, action: .switcher),
            MouseRule(button: 5, trigger: .up, action: .missionControl),
            MouseRule(button: 5, trigger: .left, action: .launch, app: "Finder"),
            MouseRule(button: 5, trigger: .right, action: .switcher),
            MouseRule(button: 5, trigger: .down, action: .shortcut, key: 0, flags: CGEventFlags.maskCommand.rawValue)
        ]
        let config = MouseConfiguration(enabled: true, global: InputProfile(rules: rules))
        router.configure(config, profile: config.resolve(""))
        var packets: [[UInt8]] = []
        let endpoint = LogiEndpoint(write: { packets.append($0); return true }, address: 255,
            queue: .main, name: "Test", restore: nil, hasThumbRules: config.hasThumbRules,
            preference: { _ in }, update: { _ in }, button: { n, down in
                router.vendor(n, down: down, point: .zero, flags: [])
            })
        endpoint.motion = { router.vendorMotion($0, $1) }
        endpoint.model.gestureCID = 0xC3
        endpoint.indexes[.controls] = 7
        endpoint.read(.controls)
        var reply = try #require(packets.last)
        reply[6] = 1
        endpoint.receive(reply)
        #expect(endpoint.model.usesGesture)
        let down = MouseHID.packet(0, 7, 0, 0, [0, 0xC3])
        let up = MouseHID.packet(0, 7, 0, 0, [])
        for (x, y): (Int64, Int64) in [(0,0), (0,-40), (-40,0), (40,0), (0,40)] {
            endpoint.receive(down)
            endpoint.receive(down)
            _ = router.route(.mouseMoved, try event(.mouseMoved, 0, x: x, y: y))
            endpoint.receive(up)
            endpoint.receive(up)
        }
        let rawLeft = MouseHID.packet(0, 7, 1, 0, [255, 236, 0, 0]) // -20
        endpoint.receive(rawLeft)
        endpoint.receive(down)
        endpoint.receive(rawLeft)
        _ = router.route(.mouseMoved, try event(.mouseMoved, 0, x: 80))
        endpoint.receive(rawLeft)
        endpoint.receive(up)
        endpoint.receive(down)
        endpoint.set(.gesture(false))
        endpoint.receive(up)
        endpoint.receive(try #require(packets.last))
        endpoint.stop(removed: false)
        #expect(actions.rules == rules + [rules[2]])
        #expect(packets.allSatisfy { $0[3] >> 4 == 2 })
    }

    @Test func thumbWriteRequiresReadbackAndReleasesOnlyOwnChange() throws {
        for succeeds in [true, false] {
            var packets: [[UInt8]] = []
            let endpoint = LogiEndpoint(write: { packets.append($0); return true }, address: 1,
                queue: .main, name: "Test", restore: nil, hasThumbRules: true, preference: { _ in },
                update: { _ in }, button: { _,_ in })
            endpoint.model.gestureCID = 0xD0
            endpoint.indexes[.controls] = 8
            endpoint.read(.controls)
            endpoint.receive(try #require(packets.last))
            let command = try #require(packets.last)
            #expect(command[3] >> 4 == 3 && command[6] == 3)
            endpoint.receive(command)
            #expect(!endpoint.model.usesGesture)
            var reply = try #require(packets.last)
            reply[6] = succeeds ? 1 : 0
            endpoint.receive(reply)
            #expect(endpoint.model.usesGesture == succeeds)
            endpoint.stop(removed: false)
            #expect(packets.count == (succeeds ? 4 : 3))
            if succeeds { #expect(packets.last?[6] == 2) }
        }
    }

    @Test func customChordAndKeyboardShortcutsRespectModifiersAndPause() throws {
        let actions = MappedActions()
        let router = InputRouter(deliver: { actions.record($0) })
        defer { router.detach() }
        let chord = MouseRule(button: 3, chord: 5, modifiers: CGEventFlags.maskShift.rawValue,
                              action: .shortcut, key: 12, flags: CGEventFlags.maskControl.rawValue)
        let shortcut = MouseRule(modifiers: CGEventFlags.maskCommand.rawValue, trigger: .key,
                                 source: 0, action: .shortcut, key: 23, flags: CGEventFlags.maskShift.rawValue)
        var config = MouseConfiguration(enabled: true, global: InputProfile(rules: [
            MouseRule(button: 5, action: .switcher), chord, shortcut
        ]))
        for enabled in [true, false, true] {
            config.enabled = enabled
            router.configure(config, profile: config.resolve(""))
            let mouse = try event(.otherMouseDown, 3)
            mouse.flags = .maskShift
            #expect(!router.route(.otherMouseDown, mouse))
            _ = router.route(.otherMouseUp, mouse)
            router.vendor(5, down: true, point: .zero, flags: [])
            #expect(router.route(.otherMouseDown, mouse) == enabled)
            #expect(router.route(.otherMouseUp, mouse) == enabled)
            router.vendor(5, down: false, point: .zero, flags: [])
            let key = try event(.keyDown, 0)
            key.setIntegerValueField(.keyboardEventKeycode, value: 0)
            #expect(!router.keyDown(key))
            key.flags = .maskCommand
            #expect(router.keyDown(key) == enabled)
            #expect(router.keyUp(key) == enabled)
        }
        #expect(actions.rules == [chord, shortcut, chord, shortcut])
    }

    @Test @MainActor func tapBlocksRunOffMainAndStopReliably() throws {
        for _ in 0..<20 {
            let ready = DispatchSemaphore(value: 0)
            let stopped = DispatchSemaphore(value: 0)
            nonisolated(unsafe) var loop: CFRunLoop?
            Thread.detachNewThread {
                let timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: false) { _ in }
                loop = CFRunLoopGetCurrent()
                ready.signal()
                let result = CFRunLoopRunInMode(.defaultMode, 2, false)
                timer.invalidate()
                if result == .stopped { stopped.signal() }
            }
            try #require(ready.wait(timeout: .now() + 2) == .success)
            let tap = try #require(loop)
            let input = InputRouter(deliver: { _ in })
            HotkeyManager.enqueueOnTap(tap) {
                input.attach()
                input.vendor(5, down: true, point: .zero, flags: [])
                input.reset()
                input.detach()
            }
            HotkeyManager.enqueueOnTap(tap) { CFRunLoopStop(CFRunLoopGetCurrent()) }
            try #require(stopped.wait(timeout: .now() + 3) == .success)
        }
    }

    @Test func localWindowSelectionUsesExactWindowNumberAndRejectsAmbiguousFallback() {
        #expect(WindowActivator.localWindowIndex(ids: [13, 24], target: 24, real: true) == 1)
        #expect(WindowActivator.localWindowIndex(ids: [13], target: 24, real: true) == nil)
        #expect(WindowActivator.localWindowIndex(ids: [13], target: 0, real: false) == 0)
        #expect(WindowActivator.localWindowIndex(ids: [13, 24], target: 0, real: false) == nil)
    }
}

extension MouseIntegrationTests {
    @Test func radialMigrationRespectsExplicitRulesAndAppOverrides() throws {
        let click = MouseRule(button: 2, action: .clipboard)
        var value = MouseConfiguration(enabled: true, global: InputProfile(rules: [click]))
        value.migrateRadialMenu(enabled: false)
        #expect(value.global.rules == [click])
        value.migrateRadialMenu(enabled: true)
        value.migrateRadialMenu(enabled: true)
        #expect(value.global.rules.map(\.action) == [.radialMenu, .clipboard])
        let radial = try #require(value.global.rules.first)
        #expect(radial.button == 2 && radial.trigger == .hold && radial.radialDelay == 180)
        let override = MouseRule(button: 2, trigger: .hold, action: .missionControl)
        value.exceptions = [InputProfile(bundle: "app", rules: [override])]
        #expect(value.resolve("app").rules == [override, click])
        #expect(value.resolve("other").rules == [radial, click])
        value.global.rules = [override]
        value.migrateRadialMenu(enabled: true)
        #expect(value.global.rules == [override])
        #expect(!MouseRule(button: 0, trigger: .hold, action: .radialMenu).valid)
        #expect(MouseRule(button: 2, trigger: .click, action: .radialMenu).valid)
        #expect(!MouseRule(trigger: .key, action: .radialMenu).valid)
        #expect(radial.overlaps(MouseRule(button: 2, trigger: .left)))
        #expect(!radial.overlaps(MouseRule(button: 2, modifiers: CGEventFlags.maskCommand.rawValue, trigger: .hold)))
    }

    @Test @MainActor func radialCustomClickResetDeletionAndExclusion() async throws {
        let actions = MappedActions()
        var opened = 0, released = 0, cancelled = 0
        let tap = InputRouter(deliver: { actions.record($0) }, onRadial: { event in
            switch event {
            case .show: opened += 1
            case .release: released += 1
            case .cancel: cancelled += 1
            default: break
            }
        }, replay: { _ in Issue.record("Custom click should not replay") })
        defer { tap.detach() }
        let click = MouseRule(button: 2, action: .clipboard)
        var config = MouseConfiguration(enabled: true, global: InputProfile(rules: [.radialMenu(), click]))
        tap.configure(config, profile: config.resolve(""))
        let down = try event(.otherMouseDown, 2), up = try event(.otherMouseUp, 2)
        down.timestamp = 1_000_000_000
        up.timestamp = 1_020_000_000
        #expect(tap.route(.otherMouseDown, down))
        #expect(tap.route(.otherMouseUp, up))
        #expect(actions.rules == [click])
        #expect(tap.route(.otherMouseDown, down))
        for _ in 0..<50 where opened == 0 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(opened == 1)
        tap.reset() // Recording, tap timeout, or wake.
        #expect(!tap.route(.otherMouseUp, up))
        for _ in 0..<20 where cancelled == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(cancelled == 1 && released == 0)
        #expect(actions.rules == [click])
        config.exceptions = [InputProfile(bundle: "off", disabled: true)]
        tap.configure(config, profile: config.resolve("off"))
        #expect(!tap.route(.otherMouseDown, down))
        config.global.rules = []
        let restored = try MouseConfiguration.decode(JSONEncoder().encode(config))
        tap.configure(restored, profile: restored.resolve(""))
        #expect(!tap.route(.otherMouseDown, down))
        #expect(!tap.route(.otherMouseUp, up))
    }

    @Test @MainActor func logitechWheelWithoutQuartzShowsOnceAndDisconnectCancels() async throws {
        var opened = 0, cancelled = 0
        var releases: [CGPoint] = []
        let tap = InputRouter(onRadial: { input in
            switch input {
            case .show: opened += 1
            case .release(let point): releases.append(point)
            case .cancel: cancelled += 1
            default: break
            }
        }, replay: { _ in Issue.record("No native press to replay") })
        defer { tap.detach() }
        let config = MouseConfiguration(enabled: true, global: InputProfile(rules: [.radialMenu()]))
        tap.configure(config, profile: config.resolve(""))
        for index in 1...2 {
            tap.vendor(2, down: true, point: .zero, flags: [])
            let movement = try event(.mouseMoved, 0)
            movement.location = CGPoint(x: 43, y: 4)
            _ = tap.route(.mouseMoved, movement)
            for _ in 0..<60 where opened < index { try await Task.sleep(for: .milliseconds(10)) }
            #expect(opened == index)
            tap.vendor(2, down: index == 1 ? false : nil, point: movement.location, flags: [])
        }
        for _ in 0..<30 where cancelled == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(releases == [CGPoint(x: 43, y: 4)])
        #expect(cancelled == 1)
        #expect(tap.health.stats.wheelHID == 2 && tap.health.stats.wheelQuartz == 0)
    }

    @Test @MainActor func logitechWheelPairsBothEventOrdersWithoutDoubleClick() async throws {
        var replayed: [CGEventType] = []
        var opened = 0, released = 0
        let tap = InputRouter(onRadial: { input in
            if case .show = input { opened += 1 }
            if case .release = input { released += 1 }
        }, replay: { replayed.append($0.type) })
        defer { tap.detach() }
        let config = MouseConfiguration(enabled: true, global: InputProfile(rules: [.radialMenu()]))
        tap.configure(config, profile: config.resolve(""))
        let down = try event(.otherMouseDown, 2), up = try event(.otherMouseUp, 2)
        down.timestamp = 1_000_000_000
        for hidFirst in [true, false] {
            for long in [true, false] {
                up.timestamp = down.timestamp + (long ? 300_000_000 : 20_000_000)
                if hidFirst { tap.vendor(2, down: true, point: .zero, flags: []) }
                #expect(tap.route(.otherMouseDown, down))
                if !hidFirst { tap.vendor(2, down: true, point: .zero, flags: []) }
                if hidFirst { tap.vendor(2, down: false, point: .zero, flags: []) }
                #expect(tap.route(.otherMouseUp, up))
                if !hidFirst { tap.vendor(2, down: false, point: .zero, flags: []) }
            }
        }
        for _ in 0..<30 where released < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(opened == 2 && released == 2)
        #expect(replayed == [.otherMouseDown, .otherMouseUp, .otherMouseDown, .otherMouseUp])
        #expect(tap.health.stats.wheelHID == 4 && tap.health.stats.wheelQuartz == 4)
    }

    @Test @MainActor func logitechWheelRecoversMissingQuartzUpAndRespectsRemovedBinding() async throws {
        var released = 0
        let actions = MappedActions()
        let tap = InputRouter(deliver: { actions.record($0) }, onRadial: { input in
            if case .release = input { released += 1 }
        }, replay: { _ in Issue.record("Unexpected replay") })
        defer { tap.detach() }
        let click = MouseRule(button: 2, action: .clipboard)
        var config = MouseConfiguration(enabled: true, global: InputProfile(rules: [.radialMenu(), click]))
        tap.configure(config, profile: config.resolve(""))
        let down = try event(.otherMouseDown, 2)
        down.timestamp = DispatchTime.now().uptimeNanoseconds
        #expect(tap.route(.otherMouseDown, down))
        tap.vendor(2, down: true, point: .zero, flags: [])
        for _ in 0..<60 where tap.health.stats.matches == 0 { try await Task.sleep(for: .milliseconds(10)) }
        tap.vendor(2, down: false, point: CGPoint(x: 60, y: 0), flags: [])
        for _ in 0..<30 where released == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(released == 1)
        config.global.rules = [click]
        tap.configure(config, profile: config.resolve(""))
        tap.vendor(2, down: true, point: .zero, flags: [])
        tap.vendor(2, down: false, point: .zero, flags: [])
        #expect(actions.rules.isEmpty)
        #expect(tap.route(.otherMouseDown, down))
        #expect(tap.route(.otherMouseUp, try event(.otherMouseUp, 2)))
        #expect(actions.rules == [click])
    }

    @Test @MainActor func radialThumbReleaseKeepsRawSelection() async throws {
        let rule = MouseRule(button: 5, trigger: .hold, action: .radialMenu, radialDelayMS: 100)
        let config = MouseConfiguration(enabled: true, global: InputProfile(rules: [rule]))
        var drag: RadialDrag?
        var released: CGPoint?
        let tap = InputRouter(onRadial: { event in
            if case .show(_, let sample) = event { drag = sample }
            if case .release(let point) = event { released = point }
        }, replay: { _ in Issue.record("Unexpected replay") })
        defer { tap.detach() }
        tap.configure(config, profile: config.resolve(""))
        let origin = CGPoint(x: 60, y: 80)
        tap.vendor(5, down: true, point: origin, flags: [])
        tap.vendorMotion(20, -10)
        let stationary = try event(.mouseMoved, 0)
        stationary.location = origin
        _ = tap.route(.mouseMoved, stationary)
        tap.vendorMotion(30, -5)
        for _ in 0..<50 where drag == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(drag?.location == CGPoint(x: 110, y: 65))
        tap.vendor(5, down: false, point: origin, flags: [])
        for _ in 0..<20 where released == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(released == CGPoint(x: 110, y: 65))
    }

    @Test @MainActor func middleHoldOnEventThreadOpensAndReleasesOnce() async {
        var events = [String]()
        let tap = InputRouter(onRadial: { event in
            switch event {
            case .began: events.append("down")
            case .show: events.append("show")
            case .release: events.append("up")
            default: events.append("unexpected")
            }
        }, replay: { _ in Issue.record("Unexpected click") })
        let config = MouseConfiguration(enabled: true, global: InputProfile(rules: [.radialMenu()]))
        tap.configure(config, profile: config.resolve(""))
        let openedBeforeRelease = await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                tap.attach()
                defer { tap.detach() }
                guard let down = CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown,
                                         mouseCursorPosition: .zero, mouseButton: .center),
                      let up = down.copy() else { continuation.resume(returning: false); return }
                down.flags = []
                up.type = .otherMouseUp
                let captured = tap.route(.otherMouseDown, down)
                RunLoop.current.run(until: Date().addingTimeInterval(0.32))
                let opened = tap.health.stats.matches == 1
                let released = tap.route(.otherMouseUp, up)
                continuation.resume(returning: captured && opened && released)
            }
        }
        #expect(openedBeforeRelease)
        for _ in 0..<20 where events.count < 3 { try? await Task.sleep(for: .milliseconds(10)) }
        #expect(events == ["down", "show", "up"])
    }

    @Test @MainActor func radialCanBeMovedToSideButtonWithModifier() async throws {
        let rule = MouseRule(button: 4, modifiers: CGEventFlags.maskAlternate.rawValue,
                             trigger: .hold, action: .radialMenu, radialDelayMS: 250)
        let config = MouseConfiguration(enabled: true, global: InputProfile(rules: [rule]))
        var opened = [Int]()
        var released = [CGPoint]()
        let tap = InputRouter(onRadial: { event in
            if case .show(let button, _) = event { opened.append(button) }
            if case .release(let point) = event { released.append(point) }
        }, replay: { _ in Issue.record("Unexpected replay") })
        defer { tap.detach() }
        tap.configure(config, profile: config.resolve(""))
        #expect(!tap.route(.otherMouseDown, try event(.otherMouseDown, 2)))
        let down = try event(.otherMouseDown, 4), up = try event(.otherMouseUp, 4)
        #expect(!tap.route(.otherMouseDown, down))
        down.flags = .maskAlternate
        down.timestamp = 1_000_000_000
        up.timestamp = 1_250_000_000
        up.location = CGPoint(x: 142, y: 130)
        #expect(tap.route(.otherMouseDown, down))
        #expect(tap.route(.otherMouseUp, up))
        for _ in 0..<20 where released.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(opened == [4])
        #expect(released == [up.location])
        #expect(tap.health.stats.matches == 1)
    }
}

extension MouseIntegrationTests {
    @Test @MainActor func radialClickRulesRejectAmbiguousBindingsAndSurviveSaving() throws {
        let menu = MouseRule.controlMiddleMenu()
        let sameClick = MouseRule(button: 2, modifiers: CGEventFlags.maskControl.rawValue)
        var sameHold = menu
        sameHold.trigger = .hold
        #expect(menu.valid && menu.radialDelay == 0)
        #expect(menu.overlaps(sameClick) && sameClick.overlaps(menu))
        #expect(menu.overlaps(sameHold) && sameHold.overlaps(menu))
        #expect(!sameHold.overlaps(sameClick))
        #expect(!menu.overlaps(.radialMenu()))
        #expect(!MouseRule(button: 2, chord: 2, action: .radialMenu).valid)
        #expect(!MouseRule(button: 2, chord: 32, action: .radialMenu).valid)
        #expect(!MouseRule(button: 2, trigger: .up, action: .radialMenu).valid)
        let profile = MouseConfiguration(enabled: true, global: InputProfile(rules: [menu]))
        let restored = try MouseConfiguration.decode(JSONEncoder().encode(profile))
        #expect(restored.resolve("").rules == [menu])
        #expect(menu.label.contains("Control"))
    }

    @Test @MainActor func controlClickOpensBeforeMouseUpAndTracksUntilControlRelease() async throws {
        var shown = 0, released = [CGPoint]()
        let tap = InputRouter(onRadial: { update in
            if case .show = update { shown += 1 }
            if case .release(let point) = update { released.append(point) }
        }, replay: { _ in Issue.record("Control-click must not reach the page") })
        defer { tap.detach() }
        let config = MouseConfiguration(enabled: true, global: InputProfile(rules: [.controlMiddleMenu()]))
        tap.configure(config, profile: config.resolve(""))
        tap.modifiersChanged(.maskControl, at: .zero)
        #expect(tap.health.stats.matches == 0)
        let down = try event(.otherMouseDown, 2), up = try event(.otherMouseUp, 2)
        let scroll = try event(.scrollWheel, 0)
        scroll.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: 1)
        #expect(!tap.route(.scrollWheel, scroll))
        for flags: CGEventFlags in [[], .maskShift, [.maskControl, .maskAlternate]] {
            down.flags = flags
            #expect(!tap.route(.otherMouseDown, down))
            #expect(!tap.route(.otherMouseUp, up))
        }
        down.flags = [.maskControl, .maskAlphaShift]
        up.flags = .maskControl
        down.location = CGPoint(x: 10, y: 20)
        up.location = down.location
        #expect(tap.route(.otherMouseDown, down))
        #expect(tap.health.stats.matches == 1)
        #expect(tap.route(.scrollWheel, scroll))
        #expect(tap.route(.otherMouseUp, up))
        #expect(tap.route(.scrollWheel, scroll))
        let motion = try event(.mouseMoved, 0)
        motion.location = CGPoint(x: 70, y: 20)
        _ = tap.route(.mouseMoved, motion)
        tap.modifiersChanged([.maskControl, .maskShift], at: motion.location)
        for _ in 0..<40 where shown == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(shown == 1 && released.isEmpty)
        tap.modifiersChanged([], at: motion.location)
        tap.modifiersChanged([], at: motion.location)
        for _ in 0..<40 where released.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(released == [motion.location])
        #expect(!tap.route(.scrollWheel, scroll))
    }

    @Test @MainActor func controlMiddleDragDeduplicatesHIDAndQuartzAndCommitsOnUp() async throws {
        var shown = 0, released = [CGPoint]()
        let tap = InputRouter(onRadial: { update in
            if case .show = update { shown += 1 }
            if case .release(let point) = update { released.append(point) }
        }, replay: { _ in Issue.record("Unexpected middle click") })
        defer { tap.detach() }
        let config = MouseConfiguration(enabled: true, global: InputProfile(rules: [.controlMiddleMenu()]))
        tap.configure(config, profile: config.resolve(""))
        let down = try event(.otherMouseDown, 2), up = try event(.otherMouseUp, 2)
        down.flags = .maskControl
        up.flags = .maskControl
        down.location = .zero
        up.location = CGPoint(x: 42, y: 0)
        tap.vendor(2, down: true, point: .zero, flags: .maskControl)
        #expect(tap.route(.otherMouseDown, down))
        #expect(tap.health.stats.matches == 1)
        tap.vendor(2, down: false, point: up.location, flags: .maskControl)
        #expect(tap.route(.otherMouseUp, up))
        for _ in 0..<40 where released.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(shown == 1 && released == [up.location])
        tap.modifiersChanged([], at: .zero)
        #expect(tap.health.stats.matches == 1)
    }

    @Test @MainActor func mouseChordAndKeyboardModifiersAreRequiredTogether() throws {
        let actions = MappedActions()
        var menu = MouseRule.controlMiddleMenu()
        menu.chord = 3
        let back = MouseRule(button: 3, action: .back)
        let config = MouseConfiguration(enabled: true, global: InputProfile(rules: [menu, back]))
        let tap = InputRouter(deliver: { actions.record($0) }, onRadial: { _ in }, replay: { _ in Issue.record("Unexpected replay") })
        defer { tap.detach() }
        tap.configure(config, profile: config.resolve(""))
        let down = try event(.otherMouseDown, 2), up = try event(.otherMouseUp, 2)
        let side = try event(.otherMouseDown, 3), sideUp = try event(.otherMouseUp, 3)
        down.flags = .maskControl
        #expect(!tap.route(.otherMouseDown, down))
        _ = tap.route(.otherMouseUp, up)
        #expect(tap.route(.otherMouseDown, side))
        down.flags = []
        #expect(!tap.route(.otherMouseDown, down))
        _ = tap.route(.otherMouseUp, up)
        down.flags = .maskControl
        #expect(tap.route(.otherMouseDown, down))
        #expect(tap.health.stats.matches == 1)
        #expect(tap.route(.otherMouseUp, up))
        #expect(tap.route(.otherMouseUp, sideUp))
        #expect(actions.rules.isEmpty)
        #expect(tap.route(.otherMouseDown, side))
        #expect(tap.route(.otherMouseUp, sideUp))
        #expect(actions.rules == [back])
    }

    @Test @MainActor func controlMenuEscapeAndProfileChangeCancelWithoutCommit() async throws {
        var cancelled = 0, committed = 0
        let tap = InputRouter(onRadial: { event in
            if case .cancel = event { cancelled += 1 }
            if case .release = event { committed += 1 }
        }, replay: { _ in Issue.record("Unexpected replay") })
        defer { tap.detach() }
        var config = MouseConfiguration(enabled: true, global: InputProfile(rules: [.controlMiddleMenu()]))
        tap.configure(config, profile: config.resolve(""))
        for useEscape in [true, false] {
            tap.vendor(2, down: true, point: .zero, flags: .maskControl)
            tap.vendor(2, down: false, point: .zero, flags: .maskControl)
            if useEscape {
                let esc = try event(.keyDown, 0)
                esc.setIntegerValueField(.keyboardEventKeycode, value: 53)
                #expect(tap.keyDown(esc))
                #expect(tap.keyUp(esc))
            } else {
                config.enabled = false
                tap.configure(config, profile: config.resolve(""))
            }
            tap.modifiersChanged([], at: CGPoint(x: 70, y: 35))
        }
        for _ in 0..<40 where cancelled < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(cancelled >= 2 && committed == 0)
    }
}

extension MouseIntegrationTests {
    @Test func sideSpecificModifiersMatchExactlyAndLegacyBindingsMatchBoth() {
        for group in ModifierBits.groups {
            let left = group.generic | group.left
            let right = group.generic | group.right
            #expect(ModifierBits.matches(left, left))
            #expect(ModifierBits.matches(right, right))
            #expect(!ModifierBits.matches(left, right))
            #expect(!ModifierBits.matches(right, left))
            #expect(!ModifierBits.matches(left, group.mask))
            #expect(ModifierBits.matches(group.generic, left))
            #expect(ModifierBits.matches(group.generic, right))
            #expect(ModifierBits.matches(group.mask, group.mask))
            #expect(!ModifierBits.overlaps(left, right))
            #expect(ModifierBits.overlaps(group.generic, right))
            #expect(ModifierBits.describe(raw: left).hasPrefix("左"))
            #expect(ModifierBits.describe(raw: right).hasPrefix("右"))
            let a = CaptureShortcut(keyCode: 12, modifiers: CGEventFlags(rawValue: left))
            let b = CaptureShortcut(keyCode: 12, modifiers: CGEventFlags(rawValue: right))
            #expect(!a.overlaps(b))
            #expect(a.overlaps(CaptureShortcut(keyCode: 12, modifiers: CGEventFlags(rawValue: group.generic))))
        }
        let rightCommand = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | ModifierBits.rightCommand)
        #expect(AppSettings.isReservedSystemCombo(keyCode: 12, modifiers: rightCommand))
    }

    @Test @MainActor func sideSpecificMouseAndKeyRulesChooseDifferentActions() throws {
        let l = MouseRule.controlMiddleMenu(side: ModifierBits.leftControl)
        let r = MouseRule.controlMiddleMenu(side: ModifierBits.rightControl)
        #expect(!l.overlaps(r))
        #expect(r.overlaps(.controlMiddleMenu()))
        let leftKey = MouseRule(modifiers: l.modifiers, trigger: .key, source: 11, action: .back)
        let rightKey = MouseRule(modifiers: r.modifiers, trigger: .key, source: 11, action: .forward)
        let config = MouseConfiguration(enabled: true, global: InputProfile(rules: [l, leftKey, rightKey]))
        let actions = MappedActions()
        let tap = InputRouter(deliver: { actions.record($0) }, onRadial: { _ in }, replay: { _ in Issue.record("unexpected replay") })
        tap.configure(config, profile: config.resolve(""))
        defer { tap.detach() }
        let down = try event(.otherMouseDown, 2)
        let up = try event(.otherMouseUp, 2)
        for rule in [r,l] {
            tap.modifiersChanged(CGEventFlags(rawValue: rule.modifiers), at: .zero)
            down.flags = .maskControl // HID has omitted the side. Use the tracked modifier state.
            let accept = tap.route(.otherMouseDown, down)
            #expect(accept == (rule == l))
            _ = tap.route(.otherMouseUp, up)
            let key = try event(.keyDown, 0)
            key.setIntegerValueField(.keyboardEventKeycode, value: 11)
            key.flags = CGEventFlags(rawValue: rule.modifiers)
            #expect(tap.keyDown(key))
            #expect(tap.keyUp(key))
        }
        #expect(actions.rules == [rightKey, leftKey])
        #expect(tap.health.stats.matches == 3)
    }

    @Test @MainActor func radialSingleKeyConsumesOnlyItsOwnPairAndIgnoresRepeats() async throws {
        var updates = [String]()
        let tap = InputRouter(onRadial: { event in
            switch event {
            case .keyboardShow: updates.append("open")
            case .keyboardRelease: updates.append("commit")
            case .cancel: updates.append("cancel")
            default: break
            }
        })
        defer { tap.detach() }
        let original = RadialKeyTrigger(modifiersRaw: 0, keyCode: 0)
        let trigger = try JSONDecoder().decode(RadialKeyTrigger.self, from: JSONEncoder().encode(original))
        #expect(!trigger.isNone && trigger.keyCode == 0)
        tap.setKeyboardTrigger(trigger)
        let key = try event(.keyDown, 0)
        key.setIntegerValueField(.keyboardEventKeycode, value: 0)
        #expect(!tap.routeKeyboardMenu(.keyDown, key, allowStart: false))
        #expect(tap.routeKeyboardMenu(.keyDown, key, allowStart: true))
        key.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        #expect(tap.routeKeyboardMenu(.keyDown, key, allowStart: true))
        #expect(tap.routeKeyboardMenu(.keyUp, key, allowStart: true))
        #expect(!tap.routeKeyboardMenu(.keyUp, key, allowStart: true))
        key.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        #expect(tap.routeKeyboardMenu(.keyDown, key, allowStart: true))
        tap.setKeyboardTrigger(.none)
        #expect(tap.routeKeyboardMenu(.keyUp, key, allowStart: false))
        #expect(!tap.routeKeyboardMenu(.keyDown, key, allowStart: true))
        for _ in 0..<40 where updates.count < 4 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(updates == ["open", "commit", "open", "cancel"])
    }

    @Test @MainActor func radialFunctionKeyAndModifierReleaseEdges() async throws {
        var updates = [String]()
        let tap = InputRouter(onRadial: { event in
            switch event {
            case .keyboardShow: updates.append("open")
            case .keyboardRelease: updates.append("release")
            case .cancel: updates.append("cancel")
            default: break
            }
        })
        defer { tap.detach() }
        let command = CGEventFlags.maskCommand.rawValue | ModifierBits.rightCommand
        let shift = CGEventFlags.maskShift.rawValue | ModifierBits.leftShift
        tap.setKeyboardTrigger(RadialKeyTrigger(modifiersRaw: command))
        let flags = try event(.flagsChanged, 0)
        func change(_ bits: UInt64) {
            flags.flags = CGEventFlags(rawValue: bits)
            _ = tap.routeKeyboardMenu(.flagsChanged, flags, allowStart: true)
        }
        change(command)
        change(command | shift)
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 111, keyDown: true))
        key.flags = flags.flags
        #expect(!tap.routeKeyboardMenu(.keyDown, key, allowStart: true))
        change(command)
        change(0)
        tap.setKeyboardTrigger(RadialKeyTrigger(modifiersRaw: 0, keyCode: 111))
        key.flags = .maskSecondaryFn
        #expect(tap.routeKeyboardMenu(.keyDown, key, allowStart: true))
        let up = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 111, keyDown: false))
        #expect(tap.routeKeyboardMenu(.keyUp, up, allowStart: true))
        await withCheckedContinuation { end in DispatchQueue.main.async { end.resume() } }
        #expect(updates == ["open", "cancel", "open", "release"])
    }

    @Test @MainActor func legacyRightCommandAndRightControlKeyChord() async throws {
        let legacy = try JSONDecoder().decode(RadialKeyTrigger.self, from: Data(#"{"modifiersRaw":1048592}"#.utf8))
        #expect(legacy.keyCode == nil && legacy.displayString == "右⌘")
        var opens = 0, releases = 0
        let tap = InputRouter(onRadial: { event in
            if case .keyboardShow = event { opens += 1 }
            if case .keyboardRelease = event { releases += 1 }
        })
        defer { tap.detach() }
        tap.setKeyboardTrigger(legacy)
        let flags = try event(.flagsChanged, 0)
        for bits in [CGEventFlags.maskCommand.rawValue | ModifierBits.leftCommand, 0, legacy.modifiersRaw, 0] {
            flags.flags = CGEventFlags(rawValue: bits)
            #expect(!tap.routeKeyboardMenu(.flagsChanged, flags, allowStart: true))
        }
        let right = MouseRule.controlMiddleMenu(side: ModifierBits.rightControl)
        tap.setKeyboardTrigger(RadialKeyTrigger(modifiersRaw: right.modifiers, keyCode: 11))
        let key = try event(.keyDown, 0)
        key.setIntegerValueField(.keyboardEventKeycode, value: 11)
        key.flags = CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | ModifierBits.leftControl)
        #expect(!tap.routeKeyboardMenu(.keyDown, key, allowStart: true))
        key.flags = CGEventFlags(rawValue: right.modifiers)
        #expect(tap.routeKeyboardMenu(.keyDown, key, allowStart: true))
        #expect(!tap.routeKeyboardMenu(.flagsChanged, flags, allowStart: true))
        #expect(tap.routeKeyboardMenu(.keyUp, key, allowStart: true))
        for _ in 0..<40 where releases < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(opens == 2 && releases == 2)
    }
}
