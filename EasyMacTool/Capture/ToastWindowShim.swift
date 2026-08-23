import AppKit

/// Minimal compatibility shim while EasyMacTool's capture layer is being ported.
/// Full toast UI will be copied together with the overlay controller.
nonisolated enum ToastWindow {
    static var captureExcludedWindowNumbers: [CGWindowID] { [] }

    static func dismiss() {}

    static func show(
        message: String = "",
        on screen: NSScreen? = nil,
        centerAnchor: NSPoint? = nil,
        duration: TimeInterval = 2
    ) {}
}
