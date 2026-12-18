import AppKit
@preconcurrency import VisionKit

struct PinTextPreferences: Codable, Equatable {
    enum Engine: String, Codable, CaseIterable {
        case automatic, liveText, vision

        var title: String {
            switch self {
            case .automatic: "自动（优先实况文本）"
            case .liveText: "仅实况文本"
            case .vision: "Vision 兼容模式"
            }
        }
    }

    var automatic = true
    var selectable = true
    var copyOnSelection = false
    var spaceToDrag = true
    var highlight = false
    var engine: Engine = .automatic

    private static let key = "pinTextPreferences.v1"

    static var current: Self {
        get {
            guard let data = ModuleStore.shared.data(forKey: key),
                  let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
            return value
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            ModuleStore.shared.set(data, forKey: key)
            PinWindowManager.shared.applyTextPreferences(newValue)
        }
    }
}

/// Transparent host over the drawn image. Return nil on non-text pixels so
/// the existing pin owns window movement, double-clicks and zoom gestures.
final class PinTextOverlay: NSView, ImageAnalysisOverlayViewDelegate {
    typealias Analyzer = @MainActor (CGImage, PinTextPreferences.Engine) async -> OCRResult

    private let fallback: OCRLineSelectionOverlayView
    private var live: ImageAnalysisOverlayView?
    private let analyze: Analyzer
    private let pasteboard: NSPasteboard
    private(set) var preferences: PinTextPreferences
    private var source: CGImage?
    private var task: Task<Void, Never>?
    private var pendingCopy: Int?
    private var pendingSelectionCopy: Int?
    private(set) var result: OCRResult?
    private var selectionChanged = false
    private var pointerStart: CGPoint?
    private var geometry: Task<OCRResult, Never>?
    private var retryTask: Task<Void, Never>?
    var draggingWithSpace = false
    var onBusyChange: ((Bool) -> Void)?
    var onMessage: ((String) -> Void)?

    init(size: NSSize, preferences: PinTextPreferences = .current,
         pasteboard: NSPasteboard = .general, analyze: @escaping Analyzer = OCRService.analyze) {
        self.preferences = preferences
        self.pasteboard = pasteboard
        self.analyze = analyze
        fallback = OCRLineSelectionOverlayView(imageSize: size)
        super.init(frame: NSRect(origin: .zero, size: size))
        fallback.frame = bounds
        fallback.autoresizingMask = [.width, .height]
        fallback.isHidden = true
        fallback.onSelectText = { [weak self] _, _, isFinal in
            guard isFinal else { return }
            self?.selectionChanged = true
            self?.finishPointerSelection()
        }
        addSubview(fallback)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        task?.cancel()
        geometry?.cancel()
        retryTask?.cancel()
    }

    func setImage(_ image: CGImage?) {
        cancel()
        geometry?.cancel()
        geometry = nil
        source = image
        result = nil
        selectionChanged = false
        live?.analysis = nil
        fallback.clearSelection()
        fallback.lines = []
        updateVisibility()
        if preferences.automatic { start() }
    }

    func apply(_ newValue: PinTextPreferences) {
        let previous = preferences
        preferences = newValue
        if !newValue.spaceToDrag { draggingWithSpace = false }
        if previous.engine != newValue.engine {
            setImage(source)
            return
        }
        if !newValue.automatic, pendingCopy == nil { cancel() }
        if !newValue.selectable {
            cancelPointerSelection()
            _ = clearSelection()
        }
        updateVisibility()
        if newValue.automatic { start() }
    }

    func cancelPointerSelection() {
        pointerStart = nil
        pendingSelectionCopy = nil
        selectionChanged = false
        if let retryTask {
            retryTask.cancel()
            self.retryTask = nil
            onBusyChange?(false)
        }
    }

    private func cancel() {
        cancelPointerSelection()
        task?.cancel()
        task = nil
        pendingCopy = nil
        onBusyChange?(false)
    }

    func copyAll() {
        if let result {
            reportCopy(result.text)
        } else if source != nil {
            pendingCopy = pasteboard.changeCount
            onBusyChange?(true)
            start()
        } else {
            onMessage?(L10n.ocrNoText)
        }
    }

    private func start() {
        guard task == nil, result == nil, let source else { return }
        let engine = preferences.engine
        task = Task { @MainActor [weak self, analyze] in
            guard !Task.isCancelled else { return }
            let recognized = await analyze(source, engine)
            guard let self, !Task.isCancelled else { return }
            self.task = nil
            self.result = recognized
            if let analysis = recognized.analysis {
                let view = self.live ?? self.makeLiveOverlay()
                view.analysis = analysis
            }
            self.fallback.lines = recognized.lines
            self.updateVisibility()
            if let change = self.pendingCopy {
                self.pendingCopy = nil
                self.onBusyChange?(false)
                if change == self.pasteboard.changeCount { self.reportCopy(recognized.text) }
            }
        }
    }

    private func makeLiveOverlay() -> ImageAnalysisOverlayView {
        let view = ImageAnalysisOverlayView(frame: bounds)
        view.delegate = self
        view.preferredInteractionTypes = .textSelection
        view.setSupplementaryInterfaceHidden(true, animated: false)
        view.autoresizingMask = [.width, .height]
        addSubview(view)
        live = view
        return view
    }

    /// Shared between optional visual hints and a failed native drag.
    /// Primary recognition never waits for geometry.
    private func textGeometry(_ image: CGImage) -> Task<OCRResult, Never> {
        if let geometry { return geometry }
        let request = Task { @MainActor [weak self, analyze] in
            let output = await analyze(image, .vision)
            if !Task.isCancelled, let self, self.result?.analysis != nil, !output.lines.isEmpty {
                self.fallback.lines = output.lines
                self.updateVisibility()
            }
            return output
        }
        geometry = request
        return request
    }

    private func updateVisibility() {
        live?.isHidden = !preferences.selectable || result?.analysis == nil
        // VisionKit's own highlighter darkens the entire image. Keep its
        // selection UI but draw only the text runs on our transparent layer.
        live?.selectableItemsHighlighted = false
        live?.setSupplementaryInterfaceHidden(true, animated: false)
        if preferences.highlight, preferences.selectable, result?.analysis != nil, let source, geometry == nil {
            _ = textGeometry(source)
        }
        fallback.isHidden = !preferences.selectable || fallback.lines.isEmpty
        fallback.showsLineBoxes = !fallback.isHidden
        fallback.highlightsRegions = preferences.highlight
        live?.setContentsRectNeedsUpdate()
        window?.invalidateCursorRects(for: self)
    }

    override func layout() {
        super.layout()
        live?.setContentsRectNeedsUpdate()
    }

    override var mouseDownCanMoveWindow: Bool { false }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldBeginAt point: CGPoint,
                     forAnalysisType analysisType: ImageAnalysisOverlayView.InteractionTypes) -> Bool {
        !draggingWithSpace && preferences.selectable
    }

    func overlayView(_ overlayView: ImageAnalysisOverlayView, shouldShowMenuForEvent event: NSEvent,
                     atPoint point: CGPoint) -> Bool { true }

    // VisionKit expects a normalized image rectangle, not points or pixels.
    func contentsRect(for overlayView: ImageAnalysisOverlayView) -> CGRect {
        CGRect(x: 0, y: 0, width: 1, height: 1)
    }
    func contentView(for overlayView: ImageAnalysisOverlayView) -> NSView? { self }

    func hasText(at point: CGPoint) -> Bool {
        guard !isHidden, preferences.selectable, bounds.contains(point) else { return false }
        if let live, !live.isHidden {
            let p = live.convert(point, from: self)
            if live.hasText(at: p) || live.analysisHasText(at: p) { return true }
            // A narrow tolerance keeps descenders and the ends of small
            // lines selectable without turning all whitespace into a target.
            for (x, y): (CGFloat, CGFloat) in [(0, -3), (0, 3), (-4, 0), (4, 0)] {
                if live.hasText(at: CGPoint(x: p.x + x, y: p.y + y)) { return true }
            }
        }
        return !fallback.isHidden && fallback.hasText(at: fallback.convert(point, from: self))
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard !draggingWithSpace, hasText(at: local) else { return nil }
        if let live, !live.isHidden { return live.hitTest(local) ?? live }
        return fallback
    }

    var selectedText: String {
        guard preferences.selectable else { return "" }
        if let live, !live.isHidden, !live.selectedText.isEmpty { return live.selectedText }
        return fallback.selectedText
    }

    func selectAll() -> Bool {
        cancelPointerSelection()
        fallback.clearSelection()
        guard preferences.selectable else { return false }
        if let live, !live.isHidden {
            let text = live.text
            guard !text.isEmpty else { return false }
            window?.makeFirstResponder(live)
            live.selectedRanges = [text.startIndex..<text.endIndex]
            return true
        }
        return !fallback.isHidden && fallback.selectAllText()
    }

    func clearSelection() -> Bool {
        let wasRetrying = retryTask != nil
        cancelPointerSelection()
        guard live?.hasActiveTextSelection == true || !fallback.selectedText.isEmpty else { return wasRetrying }
        live?.resetSelection()
        fallback.clearSelection()
        selectionChanged = false
        return true
    }

    func beginPointerSelection(at point: CGPoint) {
        cancelPointerSelection()
        guard !draggingWithSpace, live?.isHidden == false, hasText(at: point) else { return }
        fallback.clearSelection()
        pointerStart = point
    }

    func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
        guard pointerStart != nil || retryTask != nil else { return }
        selectionChanged = !overlayView.selectedText.isEmpty
    }

    func endPointerSelection(at point: CGPoint, clicks: Int) {
        guard let start = pointerStart else { return }
        pointerStart = nil
        if !selectedText.isEmpty {
            finishPointerSelection()
            return
        }
        guard preferences.engine == .automatic, let source,
              clicks >= 2 || hypot(point.x - start.x, point.y - start.y) >= 3 else { return }
        let originalBounds = bounds
        retryTask = Task { @MainActor [weak self] in
            defer { if !Task.isCancelled { self?.pendingSelectionCopy = nil } }
            // Allow VisionKit to finish updating the range on mouse-up.
            await Task.yield()
            guard !Task.isCancelled else { return }
            guard self?.selectedText.isEmpty == true else {
                self?.retryTask = nil
                self?.finishPointerSelection()
                return
            }
            self?.onBusyChange?(true)
            guard let retry = await self?.textGeometry(source).value else { return }
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            self.onBusyChange?(false)
            guard self.selectedText.isEmpty else {
                self.finishPointerSelection()
                return
            }
            guard self.bounds == originalBounds, !retry.lines.isEmpty, !self.isHidden else { return }
            self.layoutSubtreeIfNeeded()
            guard self.fallback.hasText(at: start) else { return }
            self.fallback.select(from: start, to: point)
        }
    }

    private func finishPointerSelection() {
        defer { selectionChanged = false }
        guard selectionChanged, preferences.copyOnSelection || pendingSelectionCopy == pasteboard.changeCount else { return }
        _ = copySelected()
    }

    @discardableResult func copySelected() -> Bool {
        if !selectedText.isEmpty { return write(selectedText) }
        // Cmd-C can arrive just after mouse-up, before compatibility OCR returns.
        guard retryTask != nil else { return false }
        pendingSelectionCopy = pasteboard.changeCount
        return true
    }

    private func reportCopy(_ text: String) {
        let copied = write(text)
        onMessage?(copied ? L10n.ocrCopied : L10n.ocrNoText)
    }

    private func write(_ text: String) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
}
