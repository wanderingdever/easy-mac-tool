import AppKit
import Testing
import VisionKit
@testable import EasyMacTool

@MainActor
@Suite("贴图选字")
struct PinTextTests {
    private let size = CGSize(width: 400, height: 200)

    private func image() throws -> CGImage {
        try #require(CGContext(data: nil, width: 400, height: 200, bitsPerComponent: 8,
                               bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
    }

    private var result: OCRResult {
        let a = CGRect(x: 0.1, y: 0.6, width: 0.3, height: 0.15)
        let b = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.15)
        return OCRResult(analysis: nil, lines: [
            RecognizedTextLine(text: "第一行", boundingBox: a, tokens: [.init(text: "第一行", boundingBox: a)]),
            RecognizedTextLine(text: "Second", boundingBox: b, tokens: [.init(text: "Second", boundingBox: b)])
        ])
    }

    private func waitForResult(_ overlay: PinTextOverlay) async throws {
        for _ in 0..<100 where overlay.result == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(overlay.result != nil)
    }

    @Test func defaultsAndNormalisedLiveTextFrame() throws {
        _ = NSApplication.shared
        let prefs = PinTextPreferences()
        #expect(prefs.automatic && prefs.selectable && prefs.spaceToDrag)
        #expect(!prefs.copyOnSelection && !prefs.highlight && prefs.engine == .automatic)
        let data = try JSONEncoder().encode(prefs)
        #expect(try JSONDecoder().decode(PinTextPreferences.self, from: data) == prefs)
        if ImageAnalyzer.isSupported {
            let view = PinTextOverlay(size: size, preferences: prefs)
            let native = ImageAnalysisOverlayView()
            view.setFrameSize(CGSize(width: 800, height: 400))
            #expect(view.contentsRect(for: native) == CGRect(x: 0, y: 0, width: 1, height: 1))
        }
    }

    @Test func manualCopyCoalescesAndZoomReusesResult() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var count = 0
        var prefs = PinTextPreferences()
        prefs.automatic = false
        let overlay = PinTextOverlay(size: size, preferences: prefs, pasteboard: board) { _, _ in
            count += 1
            return result
        }
        let parent = NSView(frame: CGRect(origin: .zero, size: size))
        parent.addSubview(overlay)
        overlay.setImage(try image())
        await Task.yield()
        #expect(count == 0)
        overlay.copyAll()
        overlay.copyAll()
        try await waitForResult(overlay)
        #expect(board.string(forType: .string) == "第一行\nSecond")
        #expect(count == 1)
        let point = CGPoint(x: 80, y: 130)
        #expect(parent.hitTest(point) !== parent)
        #expect(parent.hitTest(CGPoint(x: 300, y: 30)) === parent)
        overlay.draggingWithSpace = true
        #expect(parent.hitTest(point) === parent)
        overlay.draggingWithSpace = false
        overlay.setFrameSize(CGSize(width: 800, height: 400))
        #expect(overlay.hasText(at: CGPoint(x: 160, y: 260)))
        prefs.selectable = false
        overlay.apply(prefs)
        #expect(!overlay.selectAll())
        #expect(!overlay.hasText(at: CGPoint(x: 160, y: 260)))
        overlay.copyAll()
        #expect(count == 1)
    }

    @Test func selectionShortcutsAndDismissal() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let rect = CGRect(origin: .zero, size: size)
        let window = PinWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.dismiss() }
        let overlay = PinTextOverlay(size: size, preferences: PinTextPreferences(), pasteboard: board) { _, _ in result }
        let pin = PinContentView(frame: rect, textOverlay: overlay)
        pin.pinWindow = window
        window.contentView = pin
        overlay.setImage(try image())
        try await waitForResult(overlay)
        func key(_ code: UInt16, _ value: String, _ flags: NSEvent.ModifierFlags = .command) throws {
            let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: value,
                charactersIgnoringModifiers: value, isARepeat: false, keyCode: code))
            window.sendEvent(event)
        }
        try key(0, "a")
        #expect(overlay.selectedText == result.text)
        #expect(board.string(forType: .string) == nil)
        try key(8, "c")
        #expect(board.string(forType: .string) == result.text)
        try key(53, "\u{1b}", [])
        #expect(overlay.selectedText.isEmpty && window.contentView === pin)
        try key(53, "\u{1b}", [])
        #expect(window.contentView == nil && overlay.result == nil)
    }

    @Test func dragCopiesOnlyWhenRequested() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var prefs = PinTextPreferences()
        let overlay = PinTextOverlay(size: size, preferences: prefs, pasteboard: board) { _, _ in result }
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = overlay
        defer { window.contentView = nil }
        overlay.setImage(try image())
        try await waitForResult(overlay)
        let view = try #require(overlay.hitTest(CGPoint(x: 85, y: 130)) as? OCRLineSelectionOverlayView)
        func mouse(_ type: NSEvent.EventType, _ y: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: 85, y: y), modifierFlags: [],
                timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try mouse(.leftMouseDown, 130))
        view.mouseUp(with: try mouse(.leftMouseUp, 130))
        #expect(overlay.selectedText == "第一行")
        #expect(board.string(forType: .string) == nil)
        prefs.copyOnSelection = true
        overlay.apply(prefs)
        view.mouseDown(with: try mouse(.leftMouseDown, 130))
        view.mouseDragged(with: try mouse(.leftMouseDragged, 50))
        #expect(board.string(forType: .string) == nil)
        view.mouseUp(with: try mouse(.leftMouseUp, 50))
        #expect(board.string(forType: .string) == result.text)
    }

    @Test func cancelledAnalysisCannotOverwriteClipboard() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("原内容", forType: .string)
        var gate: CheckedContinuation<Void, Never>?
        let overlay = PinTextOverlay(size: size, preferences: PinTextPreferences(), pasteboard: board) { _, _ in
            await withCheckedContinuation { gate = $0 }
            return result
        }
        overlay.setImage(try image())
        overlay.copyAll()
        for _ in 0..<100 where gate == nil { try await Task.sleep(for: .milliseconds(5)) }
        let continuation = try #require(gate)
        overlay.setImage(nil)
        continuation.resume()
        try await Task.sleep(for: .milliseconds(10))
        #expect(overlay.result == nil)
        #expect(board.string(forType: .string) == "原内容")
    }

    @Test func mixedLanguageSpacingAndPartialSelection() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let rect = CGRect(x: 0.1, y: 0.5, width: 0.6, height: 0.2)
        let line = RecognizedTextLine(text: "Hello 你 好", boundingBox: rect, tokens: [
            .init(text: "Hello", boundingBox: CGRect(x: 0.1, y: 0.5, width: 0.25, height: 0.2)),
            .init(text: "你", boundingBox: CGRect(x: 0.4, y: 0.5, width: 0.1, height: 0.2), separatorBefore: " "),
            .init(text: "好", boundingBox: CGRect(x: 0.6, y: 0.5, width: 0.1, height: 0.2), separatorBefore: " ")
        ])
        let overlay = PinTextOverlay(size: size, preferences: PinTextPreferences(), pasteboard: board) { _, _ in
            OCRResult(analysis: nil, lines: [line])
        }
        overlay.setImage(try image())
        try await waitForResult(overlay)
        let view = try #require(overlay.hitTest(CGPoint(x: 85, y: 115)) as? OCRLineSelectionOverlayView)
        view.select(from: CGPoint(x: 85, y: 115), to: CGPoint(x: 175, y: 115))
        #expect(overlay.copySelected())
        #expect(board.string(forType: .string) == "Hello 你")
        #expect(overlay.selectAll())
        #expect(overlay.selectedText == line.text)
    }

    @Test func emptyImageDoesNotConsumeClicksOrChangeClipboard() async throws {
        _ = NSApplication.shared
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("原内容", forType: .string)
        var count = 0
        let overlay = PinTextOverlay(size: size, preferences: PinTextPreferences(), pasteboard: board) { _, _ in
            count += 1
            return OCRResult(analysis: nil, lines: [])
        }
        overlay.setImage(try image())
        try await waitForResult(overlay)
        overlay.copyAll()
        #expect(!overlay.selectAll())
        #expect(overlay.hitTest(CGPoint(x: 85, y: 115)) == nil)
        #expect(board.string(forType: .string) == "原内容")
        #expect(count == 1)
    }
}
