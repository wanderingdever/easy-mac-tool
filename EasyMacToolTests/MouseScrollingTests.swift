import CoreGraphics
import Foundation
import Testing
@testable import EasyMacTool

@Suite("Mouse wheel and pointer")
struct MouseScrollingTests {
    private func wheel(_ y: Int32 = 1, x: Int32 = 0, flags: CGEventFlags = []) throws -> CGEvent {
        let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line,
                                         wheelCount: 2, wheel1: y, wheel2: x, wheel3: 0))
        event.flags = flags
        return event
    }

    @Test func savedWheelSettingsRoundTripWithoutActivation() throws {
        var profile = ScrollProfile()
        profile.speed = 10
        profile.acceleration = 0.1
        profile.horizontalGain = 1.6
        profile.reverseVertical = true
        profile.zoomModifier = CGEventFlags.maskControl.rawValue
        profile.smooth = false
        profile.speed = 3
        profile.acceleration = 1.4
        let data = try JSONEncoder().encode(profile)
        var saved = try JSONDecoder().decode(ScrollProfile.self, from: data)
        #expect(saved == profile)
        #expect(!saved.enabled && !saved.pointerEnabled)
        #expect(saved.speed == 3 && saved.acceleration == 1.4)
        saved.smooth = true
        #expect(saved.speed == 10 && saved.acceleration == 0.1)
    }

    @Test func invalidInputIsBoundedAndFourPresetsRemainIndependent() {
        var p = ScrollProfile()
        p.duration = -1
        p.brake = 200
        p.filter = .nan
        let curve = ScrollCurve(p)
        #expect(curve.brake == 1 && curve.frames == 1 && curve.filter == 0)
        for index in 0..<4 {
            p.smooth = index & 1 == 1
            p.accelerated = index & 2 == 2
            p.speed = Double(index + 1)
        }
        for index in 0..<4 {
            p.smooth = index & 1 == 1
            p.accelerated = index & 2 == 2
            #expect(p.speed == Double(index + 1))
        }
    }

    @Test func leavesDisabledContinuousPhasedAndOwnEventsUntouched() throws {
        let engine = ScrollEngine(post: { _ in Issue.record("Unexpected synthetic event") })
        var profile = ScrollProfile()
        #expect(try !engine.handle(wheel(), profile: profile))
        profile.enabled = true
        for field: CGEventField in [.scrollWheelEventIsContinuous, .scrollWheelEventScrollPhase,
                                     .scrollWheelEventMomentumPhase, .eventSourceUserData] {
            let event = try wheel()
            event.setIntegerValueField(field, value: field == .eventSourceUserData ? ScrollEngine.marker : 1)
            #expect(!engine.handle(event, profile: profile))
        }
    }

    @Test func discreteDirectionsAndModifiersDoNotFeedBack() throws {
        var p = ScrollProfile()
        p.enabled = true
        p.smooth = false
        p.accelerated = false
        p.speed = 2
        p.reverseVertical = true
        p.gainModifier = CGEventFlags.maskCommand.rawValue
        var results = [CGEvent]()
        let engine = ScrollEngine(post: { results.append($0) })
        #expect(try engine.handle(wheel(1, x: 1), profile: p))
        let direct = try #require(results.last)
        #expect(direct.getIntegerValueField(.scrollWheelEventDeltaAxis1) == -2)
        #expect(direct.getIntegerValueField(.scrollWheelEventDeltaAxis2) == 2)
        #expect(direct.getIntegerValueField(.eventSourceUserData) == 0x45415354)
        #expect(!engine.handle(direct, profile: p))
        #expect(try engine.handle(wheel(flags: [.maskShift, .maskCommand, .maskAlternate]), profile: p))
        let shifted = try #require(results.last)
        #expect(shifted.getIntegerValueField(.scrollWheelEventDeltaAxis1) == 0)
        #expect(shifted.getIntegerValueField(.scrollWheelEventDeltaAxis2) == 6)
        #expect(shifted.flags == .maskAlternate)
        #expect(results.count == 2)
    }

    @Test func scrollDistanceIndependentOfTimerRate() throws {
        var p = ScrollProfile()
        p.enabled = true
        p.speed = 4
        p.duration = 20
        p.filter = 0.85
        let curve = ScrollCurve(p)
        #expect(curve.duration == 1.0 / 3.0)
        for hz in [60, 120, 144] {
            var now = 0.0
            var travel: Int64 = 0
            let engine = ScrollEngine(post: {
                travel += $0.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
            }, clock: { now })
            defer { engine.reset() }
            #expect(try engine.handle(wheel(), profile: p))
            for step in 1...(hz / 3) {
                now = Double(step) / Double(hz)
                engine.tick()
            }
            #expect(travel == 48)
        }
    }

    @Test func resetAndStaleTimersNeverReplayQueuedTravel() throws {
        var p = ScrollProfile()
        p.enabled = true
        var now = 0.0
        let engine = ScrollEngine(post: { _ in Issue.record("Stale movement") }, clock: { now })
        #expect(try engine.handle(wheel(), profile: p))
        engine.reset()
        now += 0.1
        engine.tick()
        #expect(try engine.handle(wheel(), profile: p))
        now += 5
        engine.tick()
    }

    @Test func panConservesFractionalMotionWithOrWithoutInertia() {
        for inertia in [true, false] {
            var now = 0.0
            var x: Int64 = 0
            var y: Int64 = 0
            let engine = ScrollEngine(post: {
                x += $0.getIntegerValueField(.scrollWheelEventPointDeltaAxis2)
                y += $0.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
            }, clock: { now })
            defer { engine.reset() }
            for _ in 0..<8 {
                engine.pan(deltaX: -1.25, deltaY: 2.5, flags: [], profile: ScrollProfile(), inertia: inertia)
            }
            now = 0.21
            engine.tick()
            #expect(x == -10 && y == 20)
        }
    }

    @Test func pointerChangesOnlyWhenExplicitlyEnabled() throws {
        let event = try #require(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                                         mouseCursorPosition: CGPoint(x: 100, y: 70), mouseButton: .left))
        event.setIntegerValueField(.mouseEventDeltaX, value: 8)
        var p = ScrollProfile()
        p.pointerSpeed = 2
        let engine = ScrollEngine(post: { _ in Issue.record("Pointer should pass through") })
        #expect(!engine.handle(event, profile: p))
        #expect(event.location.x == 100)
        p.pointerEnabled = true
        #expect(!engine.handle(event, profile: p))
        #expect(event.location.x == 108)
        #expect(event.getIntegerValueField(.mouseEventDeltaX) == 16)
    }

    @Test func accelerationResetsOnDirectionChange() throws {
        var p = ScrollProfile()
        p.enabled = true
        p.smooth = false
        p.speed = 3
        p.acceleration = 1
        var motion = [Int64]()
        var now = 0.0
        let engine = ScrollEngine(post: {
            motion.append($0.getIntegerValueField(.scrollWheelEventDeltaAxis1))
        }, clock: { now })
        for step: Int32 in [1, 1, -1] {
            #expect(try engine.handle(wheel(step), profile: p))
            now += 0.01
        }
        #expect(motion == [3, 6, -3])
    }

    @Test func zoomUsesPairedAndMarkedShortcutsOnlyInSmoothMode() throws {
        var p = ScrollProfile()
        p.enabled = true
        p.zoomModifier = CGEventFlags.maskControl.rawValue
        var output = [CGEvent]()
        let engine = ScrollEngine(post: { output.append($0) })
        #expect(try engine.handle(wheel(flags: .maskControl), profile: p))
        #expect(output.map { $0.type } == [.keyDown, .keyUp])
        #expect(output.allSatisfy { $0.flags == .maskCommand &&
            $0.getIntegerValueField(.eventSourceUserData) == ScrollEngine.marker })
        p.smooth = false
        #expect(try engine.handle(wheel(flags: .maskControl), profile: p))
        #expect(output.last?.type == .scrollWheel)
    }
}
