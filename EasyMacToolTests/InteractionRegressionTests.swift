import AppKit
import Testing
@testable import EasyMacTool

@Suite("Radial input and scrolling capture")
struct InteractionRegressionTests {
    @Test func middleButtonLifecycle() {
        for i in 1...60 {
            let now = UInt64(i) * 1_000_000_000
            var gesture = RadialPress(rule: .radialMenu(), origin: .zero, start: now)
            #expect(gesture.advance(now: now - 1) == false)
            #expect(gesture.advance(now: now + 179_999_999) == false)
            #expect(gesture.advance(now: now + 180_000_000) == true)
            #expect(gesture.advance(now: now + 180_000_001) == false)
        }
        var rule = MouseRule.radialMenu()
        rule.radialDelayMS = 350
        var buffered = RadialPress(rule: rule, origin: .zero, start: 0)
        #expect(buffered.advance(now: 400_000_000, down: 1, up: 200_000_001) == false)
        #expect(buffered.advance(now: 0, down: 1, up: 350_000_001) == true)
    }

    private func enableRadial(_ tap: InputRouter) {
        let config = MouseConfiguration(enabled: true, global: InputProfile(rules: [.radialMenu()]))
        tap.configure(config, profile: config.resolve(""))
    }

    @Test @MainActor func middleTapReplaysOnlyShortPairs() throws {
        var replayed: [CGEvent] = []
        let tap = InputRouter(onRadial: { _ in }, replay: { replayed.append($0) })
        let down = try #require(CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown,
                                        mouseCursorPosition: CGPoint(x: 40, y: 80), mouseButton: .center))
        let up = try #require(CGEvent(mouseEventSource: nil, mouseType: .otherMouseUp,
                                      mouseCursorPosition: CGPoint(x: 41, y: 81), mouseButton: .center))
        down.flags = []
        down.timestamp = 1_000_000_000
        up.timestamp = down.timestamp + 70_000_000
        #expect(!tap.route(.otherMouseDown, down))
        enableRadial(tap)
        defer { tap.detach() }
        tap.setKeyboardRadialActive(true)
        #expect(!tap.route(.otherMouseDown, down))
        tap.setKeyboardRadialActive(false)
        #expect(tap.route(.otherMouseDown, down))
        let interceptedClick = tap.route(.otherMouseUp, up)
        #expect(interceptedClick)
        #expect(replayed.map(\.type) == [.otherMouseDown, .otherMouseUp])
        for event in replayed {
            #expect(event.getIntegerValueField(.eventSourceUserData) == HotkeyManager.syntheticMarker)
            #expect(!tap.route(event.type, event))
        }
        #expect(up.getIntegerValueField(.eventSourceUserData) != HotkeyManager.syntheticMarker)
        up.timestamp = down.timestamp + 300_000_000
        #expect(tap.route(.otherMouseDown, down))
        let motion = try #require(CGEvent(mouseEventSource: nil, mouseType: .otherMouseDragged,
                                          mouseCursorPosition: CGPoint(x: 82, y: 80), mouseButton: .center))
        #expect(!tap.route(.otherMouseDragged, motion))
        #expect(motion.type == .mouseMoved)
        let interceptedHold = tap.route(.otherMouseUp, up)
        let interceptedDuplicate = tap.route(.otherMouseUp, up)
        #expect(interceptedHold)
        #expect(!interceptedDuplicate)
        #expect(replayed.count == 2)
    }

    @Test @MainActor func holdOpensBeforeReleaseWithoutMovement() async throws {
        var events: [String] = []
        let tap = InputRouter(onRadial: { event in
            switch event {
            case .began: events.append("down")
            case .show: events.append("show")
            case .release: events.append("up")
            default: events.append("unexpected")
            }
        }, replay: { _ in Issue.record("Long press was replayed") })
        let down = try #require(CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown,
                                        mouseCursorPosition: .zero, mouseButton: .center))
        down.flags = []
        down.timestamp = 0
        enableRadial(tap)
        defer { tap.detach() }
        #expect(tap.route(.otherMouseDown, down))
        for _ in 0..<50 where events.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(events == ["down", "show"])
        let up = try #require(CGEvent(mouseEventSource: nil, mouseType: .otherMouseUp,
                                      mouseCursorPosition: .zero, mouseButton: .center))
        #expect(tap.route(.otherMouseUp, up))
        for _ in 0..<20 where events.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(events == ["down", "show", "up"])
    }

    @Test @MainActor func middleDragTracksKeyboardHighlightBeforeRelease() async throws {
        var displayed: RadialDrag?
        let tap = InputRouter(onRadial: { update in
            if case .show(_, let drag) = update { displayed = drag }
        }, replay: { _ in Issue.record("Long press was replayed") })
        let center = CGPoint(x: -520, y: 250)
        func mouse(_ type: CGEventType, _ dx: CGFloat, _ dy: CGFloat) throws -> CGEvent {
            try #require(CGEvent(mouseEventSource: nil, mouseType: type,
                                 mouseCursorPosition: CGPoint(x: center.x + dx, y: center.y - dy),
                                 mouseButton: .center))
        }
        enableRadial(tap)
        defer { tap.detach() }
        let down = try mouse(.otherMouseDown, 0, 0)
        down.flags = []
        #expect(tap.route(.otherMouseDown, down))
        let early = try mouse(.otherMouseDragged, 48, 0)
        #expect(!tap.route(.otherMouseDragged, early))
        for _ in 0..<50 where displayed == nil { try await Task.sleep(for: .milliseconds(20)) }
        let drag = try #require(displayed)
        let appKitCenter = RadialSelection.appKitPoint(center)
        var mouseSelection = RadialSelection(center: .zero, drag: drag)
        var keyboardSelection = RadialSelection(center: appKitCenter)
        let first = try #require(drag.location)
        #expect(first == early.location)
        let firstAction = mouseSelection.update()
        #expect(firstAction == .rightHalf)
        let movements: [(CGFloat, CGFloat, WindowLayoutAction)] = [
            (-48, 0, .leftHalf), (48, 0, .rightHalf), (-48, 0, .leftHalf),
            (0, 48, .topHalf), (48, 48, .topRight), (-48, 48, .topLeft),
            (0, -48, .bottomHalf), (-48, -48, .bottomLeft), (48, -48, .bottomRight),
            (0, 0, .fullScreen),
        ]
        for (dx, dy, expected) in movements {
            let event = try mouse(.otherMouseDragged, dx, dy)
            #expect(!tap.route(.otherMouseDragged, event))
            #expect(event.type == .mouseMoved)
            let highlight = mouseSelection.update()
            let keyboard = keyboardSelection.update(at: CGPoint(x: appKitCenter.x + dx, y: appKitCenter.y + dy))
            #expect(highlight == expected)
            #expect(highlight == keyboard)
        }
        let up = try mouse(.otherMouseUp, 0, 0)
        #expect(tap.route(.otherMouseUp, up))
        let later = try mouse(.otherMouseDragged, 72, 0)
        #expect(!tap.route(.otherMouseDragged, later))
        #expect(later.type == .otherMouseDragged)
        #expect(drag.location == center)
    }

    @Test(arguments: [1, 2])
    func exactPixelsAfterForwardReverseAndSmallSteps(scale: Int) throws {
        let canvas = ScrollCanvas()
        let width = 191 * scale
        let height = 240 * scale
        for (index, offset) in [0, 61, 62, 28, 61, 98, 149].enumerated() {
            let image = scrollFixture(width, height, offset * scale, sticky: 18 * scale)
            let result = canvas.add(try #require(ScrollFrame(image)), expected: 0)
            #expect(result == ([3, 4].contains(index) ? .revisited : .appended))
        }
        let expected = scrollFixture(width, height + 149 * scale, 0, sticky: 18 * scale)
        let output = try #require(canvas.output())
        #expect(output.height == expected.height)
        let identical = (output.dataProvider?.data as Data?) == (expected.dataProvider?.data as Data?)
        #expect(identical)
    }

    @Test func duplicateAndUnrelatedFramesPreserveAcceptedContent() throws {
        let canvas = ScrollCanvas()
        let first = try #require(ScrollFrame(scrollFixture(258, 256, 0)))
        #expect(canvas.add(first, expected: 0) == .appended)
        #expect(canvas.add(first, expected: 0) == .noNewContent)
        let unrelated = try #require(ScrollFrame(scrollFixture(258, 256, 5021)))
        #expect(canvas.add(unrelated, expected: 36) == .unmatched)
        let differentSize = try #require(ScrollFrame(scrollFixture(257, 256, 40)))
        #expect(canvas.add(differentSize, expected: 0) == .unmatched)
        #expect(canvas.height == 256)
    }

    @Test func animatedTileAndScrollbarDoNotMoveTheMatch() throws {
        let a = try #require(ScrollFrame(scrollFixture(480, 320, 0, sticky: 32)))
        let b = try #require(ScrollFrame(scrollFixture(480, 320, 67, sticky: 32)))
        for y in 0..<320 {
            for x in 466..<480 { b.pixels[(y * 480 + x) * 4] = 42 }
            if (130..<166).contains(y) {
                for x in 90..<154 { b.pixels[(y * 480 + x) * 4] = 42 }
            }
        }
        #expect(a.match(b, expected: 65) == 67)
    }

    @Test func movingThumbIsExcludedWithoutCroppingThePage() throws {
        let canvas = ScrollCanvas()
        for i in 0...3 {
            let frame = try #require(ScrollFrame(scrollFixture(300, 240, i * 50)))
            for y in 0..<240 {
                let value: UInt8 = (i * 12..<(i * 12 + 25)).contains(y) ? 60 : 250
                for x in 289..<297 {
                    for c in 0..<3 { frame.pixels[(y * 300 + x) * 4 + c] = value }
                }
            }
            #expect(canvas.add(frame, expected: 50) == .appended)
        }
        let image = try #require(canvas.output())
        #expect(image.width == 300)
        let bytes = try #require(image.dataProvider?.data as Data?)
        let cleanTrack = (0..<390).allSatisfy { bytes[($0 * 300 + 292) * 4] == 250 }
        #expect(cleanTrack)
    }

    @Test func thirtyFullScreensOfContent() throws {
        let canvas = ScrollCanvas()
        for i in 0...145 {
            let frame = try #require(ScrollFrame(scrollFixture(159, 160, i * 32)))
            #expect(canvas.add(frame, expected: 32) == .appended)
        }
        let output = try #require(canvas.output())
        let expected = scrollFixture(159, 160 * 30, 0)
        let identical = (output.dataProvider?.data as Data?) == (expected.dataProvider?.data as Data?)
        #expect(identical)
    }

    @Test func thirtyViewportsStayAligned() throws {
        let canvas = ScrollCanvas()
        let width = 327
        let height = 302
        for i in 0..<30 {
            let frame = try #require(ScrollFrame(scrollFixture(width, height, i * 57)))
            #expect(canvas.add(frame, expected: 56) == .appended)
            let preview = try #require(canvas.preview)
            #expect(preview.height <= 800 && preview.width <= 240)
        }
        let output = try #require(canvas.output())
        let expected = scrollFixture(width, height + 29 * 57, 0)
        let identical = (output.dataProvider?.data as Data?) == (expected.dataProvider?.data as Data?)
        #expect(identical)
    }
}

// Deterministic line art, single-pixel rules, a textured region and optional
// fixed navigation strips. Any viewport can be regenerated at its absolute Y.
private func scrollFixture(_ width: Int, _ height: Int, _ offset: Int, sticky: Int = 0) -> CGImage {
    var bytes = [UInt8](repeating: 255, count: width * height * 4)
    for y in 0..<height {
        let row = offset + y
        for x in 0..<width {
            let index = (y * width + x) * 4
            if y < sticky || y >= height - sticky {
                bytes[index] = y < sticky ? 30 : 90
            } else if row % 31 == 0 || x % 101 == 0 {
                bytes[index] = 0
                bytes[index + 1] = 0
                bytes[index + 2] = 0
            } else if x > width / 2 || (row % 19 < 11 && x % 7 < 4) {
                let value = (row &* 2654435761) ^ (x &* 1327217885)
                bytes[index] = UInt8(truncatingIfNeeded: value >> 13)
                bytes[index + 1] = UInt8(truncatingIfNeeded: value >> 21)
                bytes[index + 2] = UInt8(truncatingIfNeeded: value >> 4)
            }
        }
    }
    let provider = CGDataProvider(data: Data(bytes) as CFData)!
    return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                   bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                   bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                   provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
}
