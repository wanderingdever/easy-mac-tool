import AppKit
@preconcurrency import ScreenCaptureKit

/// All sampling, matching and compositing is serialized off the UI thread.
nonisolated final class ScrollCapturer: @unchecked Sendable {
    enum FrameOutcome: Sendable, Equatable {
        case appended, revisited, noNewContent, unmatched, atFrameLimit
    }

    private let queue = DispatchQueue(label: "EasyMacTool.scroll-capture", qos: .userInitiated)
    private let canvas = ScrollCanvas()
    private let rect: CGRect
    private let display: CGDirectDisplayID?
    private let scale: CGFloat
    private let exclusions: Set<CGWindowID>
    private let preview: @MainActor @Sendable (CGImage) -> Void
    private var filter: SCContentFilter?
    private var cachedExclusions = Set<CGWindowID>()
    private var configuration: SCStreamConfiguration?
    private var space: CGColorSpace?
    private var lastOutcome: FrameOutcome = .noNewContent
    private var finished = false

    @MainActor init(rect: CGRect, screen: NSScreen, excludingWindowNumbers: [CGWindowID],
                    preview: @escaping @MainActor @Sendable (CGImage) -> Void) {
        self.rect = rect
        display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        scale = screen.backingScaleFactor
        exclusions = Set(excludingWindowNumbers)
        self.preview = preview
    }

    func start(_ completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        queue.async {
            let success = self.captureFrame(expected: 0) == .appended
            DispatchQueue.main.async { completion(success) }
        }
    }

    func stopAndStitch(completion: @escaping @MainActor @Sendable (CGImage?, Bool) -> Void) {
        queue.async {
            self.finished = true
            if self.canvas.height > 0 && self.lastOutcome != .atFrameLimit {
                self.captureFrame(expected: 0)
            }
            let incomplete = self.lastOutcome == .unmatched || self.lastOutcome == .atFrameLimit
            let result = self.canvas.output()
            DispatchQueue.main.async { completion(result, incomplete) }
        }
    }

    /// Only called on the auto-scroll or manual sampling worker.
    func captureSynchronously(expectedShiftPoints: CGFloat) -> FrameOutcome {
        dispatchPrecondition(condition: .notOnQueue(.main))
        return queue.sync {
            if finished { return .atFrameLimit }
            return captureFrame(expected: Int((expectedShiftPoints * scale).rounded()))
        }
    }

    @discardableResult
    private func captureFrame(expected: Int) -> FrameOutcome {
        let interval = InteractionTrace.begin("ScrollFrame")
        defer { InteractionTrace.end("ScrollFrame", interval) }
        // Retry in place. A bad registration must never advance the page.
        for _ in 0..<2 {
            guard let frame = settled() else { continue }
            let outcome = autoreleasepool { canvas.add(frame, expected: expected) }
            if outcome == .unmatched { continue }
            if outcome == .appended, !finished, let image = canvas.preview {
                DispatchQueue.main.async { self.preview(image) }
            }
            lastOutcome = outcome
            return outcome
        }
        lastOutcome = .unmatched
        return lastOutcome
    }

    private func settled() -> ScrollFrame? {
        let deadline = ProcessInfo.processInfo.systemUptime + 1.1
        var previous: ScrollFrame?
        var delay = 0.025
        while ProcessInfo.processInfo.systemUptime < deadline {
            guard let frame = autoreleasepool(invoking: { sample(until: deadline) }) else {
                filter = nil
                return nil
            }
            if let previous, frame.stable(comparedTo: previous) { return frame }
            previous = frame
            Thread.sleep(forTimeInterval: delay)
            delay = min(0.075, delay * 1.4)
        }
        return nil
    }

    private final class Sample: @unchecked Sendable {
        var image: CGImage?
        var filter: SCContentFilter?
        let semaphore = DispatchSemaphore(value: 0)
    }

    private func sample(until deadline: TimeInterval) -> ScrollFrame? {
        guard let display else { return nil }
        let excluded = exclusions.union(ToastWindow.captureExcludedWindowNumbers)
        if cachedExclusions != excluded {
            filter = nil
            cachedExclusions = excluded
        }
        let box = Sample()
        box.filter = filter
        let config: SCStreamConfiguration
        if let configuration {
            config = configuration
        } else {
            config = SCStreamConfiguration()
            let bounds = CGDisplayBounds(display)
            config.sourceRect = rect.offsetBy(dx: -bounds.minX, dy: -bounds.minY)
            config.width = Int(ceil(rect.width * scale))
            config.height = Int(ceil(rect.height * scale))
            config.showsCursor = false
            config.capturesAudio = false
            configuration = config
        }
        let task = Task.detached(priority: .userInitiated) {
            defer { box.semaphore.signal() }
            if box.filter == nil {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard let screen = content.displays.first(where: { $0.displayID == display }) else { return }
                let windows = content.windows.filter { excluded.contains($0.windowID) }
                box.filter = SCContentFilter(display: screen, excludingWindows: windows)
            }
            guard let filter = box.filter, !Task.isCancelled else { return }
            box.image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        }
        let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        guard box.semaphore.wait(timeout: .now() + remaining) == .success else {
            task.cancel()
            // A cancelled request may still be holding the old configuration.
            configuration = nil
            return nil
        }
        filter = box.filter
        guard let image = box.image, let frame = ScrollFrame(image, space: space) else { return nil }
        space = frame.space
        return frame
    }
}
