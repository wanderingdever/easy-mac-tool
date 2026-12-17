import AppKit
import Testing
@testable import EasyMacTool

@Suite("暖白橙界面")
@MainActor
struct WarmInterfaceTests {
    @Test func accessiblePalette() throws {
        func luminance(_ color: NSColor, _ appearance: NSAppearance) throws -> Double {
            let rgb = try #require(AdaptiveChrome.resolvedColor(color, for: appearance).usingColorSpace(.sRGB))
            func linear(_ value: CGFloat) -> Double {
                value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        }
        for name in [NSAppearance.Name.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua] {
            let appearance = try #require(NSAppearance(named: name))
            for (text, bg) in [(WarmPalette.ink, WarmPalette.page), (WarmPalette.ink, WarmPalette.sidebar),
                               (WarmPalette.secondary, WarmPalette.page), (WarmPalette.secondary, WarmPalette.surface),
                               (WarmPalette.link, WarmPalette.selection), (WarmPalette.onAction, WarmPalette.action)] {
                let a = try luminance(text, appearance), b = try luminance(bg, appearance)
                #expect((max(a, b) + 0.05) / (min(a, b) + 0.05) >= 4.5)
            }
        }
    }

    @Test func dynamicSurfaceReactsToAppearanceChange() throws {
        let view = AdaptiveChromeSurfaceView(style: .toolbar, cornerRadius: 12)
        view.appearance = NSAppearance(named: .aqua)
        view.viewDidChangeEffectiveAppearance()
        let light = try #require(view.layer?.backgroundColor)
        view.appearance = NSAppearance(named: .darkAqua)
        view.viewDidChangeEffectiveAppearance()
        let dark = try #require(view.layer?.backgroundColor)
        #expect(light != dark)
    }

    @Test func deviceSelectionAndHotspots() throws {
        #expect(MouseDiagramModel.isMaster("Wireless Mouse MX Master 3"))
        #expect(MouseDiagramModel.isMaster("MX Master 3S"))
        #expect(MouseDiagramModel.isMaster("MX Master 3 · Bluetooth Low Energy"))
        #expect(MouseDiagramModel.isMaster("Wireless Mouse MX Master 3S · USB"))
        #expect(!MouseDiagramModel.isMaster("Logitech Receiver · 通道 3"))
        #expect(!MouseDiagramModel.isMaster("MX Master 2S"))
        #expect(!MouseDiagramModel.isMaster(nil))
        let points = MouseDiagramModel.masterPoints
        #expect(Set(points.keys) == Set(0...5))
        for (key, p) in points {
            #expect((0...1).contains(p.x) && (0...1).contains(p.y))
            for (peer, q) in points where peer != key {
                let w = MouseDiagramModel.compactWidth
                #expect(hypot((p.x - q.x) * w, (p.y - q.y) * w * 1.5) > MouseDiagramModel.targetSize)
            }
        }
    }

    @Test func thumbSelectionPreservesAllDirectionsAndModifiers() {
        let rules = [MouseRule(button: 5, trigger: .up), MouseRule(button: 3),
                     MouseRule(button: 5, modifiers: 262145, trigger: .click, action: .radialMenu),
                     MouseRule(button: 5, trigger: .key), MouseRule(button: 5, trigger: .right)]
        #expect(MouseDiagramModel.rules(rules, button: 5) == [rules[0], rules[2], rules[4]])
        #expect(MouseDiagramModel.rules(rules, button: nil).count == 4)
        #expect(MouseDiagramModel.rules(rules, button: 2).isEmpty)
    }

    @Test func editorToolbarMaintainsHitTargetsAndDispatch() throws {
        let items: [ToolbarItemID] = [.pin, .undo, .arrow, .record, .scrollCapture, .save, .confirm]
        let bar = ToolbarView(items: items, orientation: .horizontal)
        var actions = [String]()
        bar.onPin = { actions.append("pin") }
        bar.onUndo = { actions.append("undo") }
        bar.onRecord = { actions.append("record") }
        bar.onScrollCapture = { actions.append("scroll") }
        bar.onSave = { actions.append("save") }
        bar.onConfirm = { actions.append("confirm") }
        bar.onToolSelected = { _ in actions.append("tool") }
        var previous: CGFloat = 0
        for id in items {
            let frame = try #require(bar.frame(for: id))
            #expect(frame.minX > previous && frame.maxX <= bar.preferredSize.width)
            previous = frame.maxX
            let button = try #require(bar.subviews.first(where: { $0.frame == frame }) as? NSButton)
            button.performClick(nil)
        }
        #expect(actions == ["pin", "undo", "tool", "record", "scroll", "save", "confirm"])
    }

    @Test func pinToolbarAndRecordingControls() {
        _ = NSApplication.shared
        var calls = [String]()
        let pin = PinToolbarView(frame: NSRect(x: 0, y: 0, width: PinToolbarView.preferredWidth,
                                               height: PinToolbarView.preferredHeight))
        pin.onOCR = { calls.append("ocr") }
        pin.onEdit = { calls.append("edit") }
        pin.onCopy = { calls.append("copy") }
        pin.onClose = { calls.append("close") }
        pin.isOCRActive = true
        pin.layoutSubtreeIfNeeded()
        for case let control as NSButton in pin.subviews where control.action != nil {
            control.performClick(nil)
        }
        #expect(Set(calls) == Set(["ocr", "edit", "copy", "close"]))
        let hud = RecordingHUDPanel(onPauseToggle: {}, onCancel: {}, onStop: {})
        hud.update(elapsedSeconds: 3601)
        hud.setPaused(true)
        hud.setPaused(false)
        hud.dismiss()
    }
}
