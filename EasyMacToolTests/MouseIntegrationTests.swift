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
        router.configure(config, profile:config.resolve(""),radial:true)
        #expect(!router.route(.otherMouseDown,try event(.otherMouseDown,2)))
        #expect(router.route(.otherMouseDown,down))
        #expect(router.route(.otherMouseUp,up))
        #expect(replayed == [.otherMouseDown,.otherMouseUp])
        #expect(router.route(.otherMouseDown,down))
        let drag = try event(.otherMouseDragged,3,y:-45)
        #expect(!router.route(.otherMouseDragged,drag))
        #expect(drag.type == .mouseMoved)
        #expect(router.route(.otherMouseUp,up))
        #expect(router.health.stats.matches == 1)
        #expect(replayed.count == 2)
        router.detach()
    }

    @Test func vendorMotionTimeoutAndReconnect() throws {
        let router = InputRouter(deliver: { _ in })
        let config = MouseConfiguration(enabled:true,global:InputProfile(rules:[
            MouseRule(button:5,action:.switcher),MouseRule(button:5,trigger:.right,action:.forward)
        ]))
        router.configure(config,profile:config.resolve(""),radial:false)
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
        router.configure(c,profile:c.resolve(""),radial:false)
        #expect(c.resolve("").rules.count == 2)
        let first = try event(.keyDown,0), last = try event(.keyUp,0)
        first.setIntegerValueField(.keyboardEventKeycode,value:0)
        last.setIntegerValueField(.keyboardEventKeycode,value:0)
        #expect(!router.keyDown(first))
        #expect(first.getIntegerValueField(.keyboardEventKeycode) == 1)
        router.configure(c,profile:InputProfile(disabled:true),radial:false)
        #expect(!router.keyUp(last))
        #expect(last.getIntegerValueField(.keyboardEventKeycode) == 1)
    }

    @Test func replay100k() throws {
        let input = InputRouter(deliver: { _ in })
        let p = InputProfile(rules:[MouseRule(button:5,action:.switcher),MouseRule(button:5,trigger:.left,action:.launch,app:"Finder")])
        input.configure(MouseConfiguration(enabled:true),profile:p,radial:true)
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
        input.configure(MouseConfiguration(enabled:true), profile:profile, radial:false)
        input.vendor(5,down:true,point:.zero,flags:[])
        input.vendor(5,down:nil,point:.zero,flags:[])
        input.vendor(5,down:false,point:.zero,flags:[])
        #expect(input.health.stats.matches == 0)
        input.detach()
    }

    @Test func syntheticEventsDoNotLoopAndWheelTriggersOnlyOnce() throws {
        let input = InputRouter(deliver: { _ in })
        let profile = InputProfile(rules:[MouseRule(),MouseRule(trigger:.wheelUp,action:.zoomIn)])
        input.configure(MouseConfiguration(enabled:true),profile:profile,radial:false)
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
        input.configure(MouseConfiguration(enabled:true),profile:profile,radial:false)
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
        input.configure(MouseConfiguration(enabled:true),profile:p,radial:false)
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
        router.configure(config, profile: config.resolve(""), radial: false)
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
            router.configure(config, profile: config.resolve(""), radial: false)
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
