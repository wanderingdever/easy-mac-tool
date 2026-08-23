import AppKit

// TEMP-DEBUG: pin 编辑链路追踪日志
func pinEditTrace(_ msg: String) {
    let line = "[\(Date())] " + msg + "\n"
    let url = URL(fileURLWithPath: "/tmp/pinedit.log")
    if let handle = try? FileHandle(forWritingTo: url) {
        defer { try? handle.close() }
        handle.seekToEndOfFile()
        handle.write(Data(line.utf8))
    } else {
        try? line.write(to: url, atomically: true, encoding: .utf8)
    }
}

/// Hosts EasyMacTool's full `EditWindowController` in a borderless panel.
///
/// Two modes:
/// - **Fixed image** (`init(image:completion:)`): the captured image is passed
///   as `overrideBaseImage`, so the editor operates in image-edit mode.
/// - **Live region** (`init(rect:screen:autoStartScrollCapture:completion:)`):
///   a transparent live editor over the given screen region (used by the
///   long-screenshot hotkey), so the in-editor scroll-capture flow works on
///   the live screen.
@MainActor
final class CaptureEditorController {
    private var panel: NSPanel?
    private var editor: EditWindowController?
    private let completion: (NSImage?) -> Void

    init(image: NSImage, on screen: NSScreen? = nil, completion: @escaping (NSImage?) -> Void) {
        self.completion = completion
        // 优先在调用方指定的屏幕（如 pin 所在屏）弹出，避免编辑器
        // 显示在另一个显示器上导致"点击编辑没反应"的错觉。
        let target = screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let target else {
            completion(nil)
            return
        }

        let fittedSize = Self.fittedSize(for: image.size, in: target.visibleFrame)
        let selectionRect = NSRect(
            x: target.visibleFrame.midX - fittedSize.width / 2,
            y: target.visibleFrame.midY - fittedSize.height / 2,
            width: fittedSize.width,
            height: fittedSize.height
        )
        present(
            screen: target,
            selectionRect: selectionRect,
            overrideBaseImage: image,
            onRecordingSelection: nil,
            autoStartScrollCapture: false
        )
    }

    init(
        rect: NSRect,
        screen: NSScreen,
        autoStartScrollCapture: Bool,
        completion: @escaping (NSImage?) -> Void
    ) {
        self.completion = completion
        present(
            screen: screen,
            selectionRect: rect,
            overrideBaseImage: nil,
            onRecordingSelection: { rect, screen in
                RecordingController.shared.start(rect: rect, screen: screen)
            },
            autoStartScrollCapture: autoStartScrollCapture
        )
    }

    private func present(
        screen: NSScreen,
        selectionRect: NSRect,
        overrideBaseImage: NSImage?,
        onRecordingSelection: ((NSRect, NSScreen) -> Void)?,
        autoStartScrollCapture: Bool
    ) {
        let panel = NSPanel(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .screenSaver
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let hostView = SelectionView(frame: screen.frame)
        hostView.selectionLocked = true
        hostView.selectionInteractionEnabled = false
        panel.contentView = hostView

        let captureRect = CGRect(
            x: selectionRect.minX,
            y: screen.frame.maxY - selectionRect.maxY,
            width: selectionRect.width,
            height: selectionRect.height
        )

        let editor = EditWindowController(
            captureRect: captureRect,
            screen: screen,
            selectionRect: selectionRect,
            selectionViewRect: selectionRect,
            hostSelectionView: hostView,
            preSnapshot: nil,
            overrideBaseImage: overrideBaseImage,
            windowBaseImage: nil,
            isWindowCapture: false,
            onRecordingSelection: onRecordingSelection,
            onRequestFocusReturn: nil,
            keepsHostWindowAcrossSpaces: false,
            autoStartScrollCapture: autoStartScrollCapture,
            onComplete: { [weak self] finalImage in
                guard let self else { return }
                self.panel?.orderOut(nil)
                self.panel = nil
                self.editor = nil
                self.completion(finalImage)
            }
        )

        self.panel = panel
        self.editor = editor
        pinEditTrace("present: panel=\(panel) hostView=\(hostView) override=\(overrideBaseImage != nil) autoStart=\(autoStartScrollCapture)")
        panel.orderFrontRegardless()
        pinEditTrace("present: panel ordered front, isVisible=\(panel.isVisible) frame=\(panel.frame)")
        editor.show()
        pinEditTrace("present: editor.show() returned, panel.isVisible=\(panel.isVisible)")
    }

    private static func fittedSize(for imageSize: NSSize, in visible: NSRect) -> NSSize {
        guard imageSize.width > 0, imageSize.height > 0 else { return imageSize }
        let maxWidth = visible.width * 0.8
        let maxHeight = visible.height * 0.8
        let scale = min(1, maxWidth / imageSize.width, maxHeight / imageSize.height)
        return NSSize(
            width: max(1, imageSize.width * scale),
            height: max(1, imageSize.height * scale)
        )
    }
}
