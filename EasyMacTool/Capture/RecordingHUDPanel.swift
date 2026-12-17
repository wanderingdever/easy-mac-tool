import AppKit

/// Recording control HUD: elapsed time + pause/resume, cancel and a prominent
/// red stop button on a rounded, appearance-aware plate.
@MainActor
final class RecordingHUDPanel {
    private let panel = NSPanel(
        contentRect: NSRect(x: 0, y: 0, width: 360, height: 46),
        styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered,
        defer: false
    )
    private let timeLabel = NSTextField(labelWithString: "00:00")
    private let pauseButton = HUDColorButton(
        symbolName: "pause.fill",
        fillColor: WarmPalette.action,
        toolTip: "暂停"
    )
    private let cancelButton = HUDColorButton(
        symbolName: "xmark",
        fillColor: nil,
        toolTip: "取消"
    )
    private let stopButton = HUDColorButton(
        symbolName: "stop.fill",
        fillColor: .systemRed,
        toolTip: "停止"
    )
    private var onPauseToggle: (() -> Void)?
    private var onCancel: (() -> Void)?
    private var onStop: (() -> Void)?
    private var isPaused = false

    init(
        onPauseToggle: @escaping () -> Void,
        onCancel: @escaping () -> Void,
        onStop: @escaping () -> Void
    ) {
        self.onPauseToggle = onPauseToggle
        self.onCancel = onCancel
        self.onStop = onStop

        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces]
        panel.animationBehavior = .utilityWindow

        buildContent()
    }

    private func buildContent() {
        let container = AdaptiveChromeSurfaceView(style: .floating, cornerRadius: 16, borderWidth: 1)
        container.translatesAutoresizingMaskIntoConstraints = false

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 20, weight: .semibold)
        timeLabel.textColor = WarmPalette.ink
        timeLabel.alignment = .center
        timeLabel.setContentHuggingPriority(.required, for: .horizontal)

        pauseButton.target = self
        pauseButton.action = #selector(pauseTapped)
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        stopButton.target = self
        stopButton.action = #selector(stopTapped)

        let stack = NSStackView(views: [timeLabel, pauseButton, cancelButton, stopButton])
        stack.orientation = .horizontal
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10)
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            pauseButton.widthAnchor.constraint(equalToConstant: 34),
            cancelButton.widthAnchor.constraint(equalToConstant: 34),
            stopButton.widthAnchor.constraint(equalToConstant: 46),
            pauseButton.heightAnchor.constraint(equalToConstant: 30),
            cancelButton.heightAnchor.constraint(equalToConstant: 30),
            stopButton.heightAnchor.constraint(equalToConstant: 30),
        ])

        panel.contentView = container
        panel.setContentSize(container.fittingSize)
    }

    /// HUD 面板的 windowNumber，供 RecordingController 传入 SCContentFilter
    /// 排除列表，避免录制区域覆盖屏幕顶部中央时 HUD 入镜。
    var windowNumber: Int { panel.windowNumber }

    func show(on screen: NSScreen? = nil) {
        let target = screen ?? NSScreen.main ?? NSScreen.screens.first
        guard let target else { return }
        let size = panel.frame.size
        let origin = NSPoint(
            x: target.visibleFrame.midX - size.width / 2,
            y: target.visibleFrame.maxY - size.height - 24
        )
        panel.setFrameOrigin(origin)
        panel.orderFrontRegardless()
    }

    func update(elapsedSeconds: Int) {
        // P2: >1h 切 HH:MM:SS（原 %02d:%02d 的分钟数溢出为 3 位数，
        // "120:30" 与 UI 等宽字体布局不符）。
        if elapsedSeconds >= 3600 {
            timeLabel.stringValue = String(
                format: "%02d:%02d:%02d",
                elapsedSeconds / 3600,
                (elapsedSeconds % 3600) / 60,
                elapsedSeconds % 60
            )
        } else {
            timeLabel.stringValue = String(
                format: "%02d:%02d",
                elapsedSeconds / 60,
                elapsedSeconds % 60
            )
        }
    }

    /// Keeps the pause button glyph in sync with the engine's paused state.
    func setPaused(_ paused: Bool) {
        isPaused = paused
        pauseButton.setSymbol(paused ? "play.fill" : "pause.fill")
    }

    func dismiss() {
        panel.orderOut(nil)
    }

    @objc private func pauseTapped() {
        onPauseToggle?()
    }

    @objc private func cancelTapped() {
        onCancel?()
    }

    @objc private func stopTapped() {
        onStop?()
    }
}

/// macOS-style pill button. `fillColor == nil` renders a secondary style
/// (translucent neutral background + adaptive glyph) for the cancel action.
@MainActor
private final class HUDColorButton: NSButton {
    private let fillColor: NSColor?

    init(symbolName: String, fillColor: NSColor?, toolTip: String) {
        self.fillColor = fillColor
        super.init(frame: .zero)
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryPushIn)
        imagePosition = .imageOnly
        setSymbol(symbolName)
        contentTintColor = fillColor == nil ? WarmPalette.ink : .white
        self.toolTip = toolTip
        wantsLayer = true
        // 透明面板上按钮自带轻阴影，保证悬浮感与可读性。
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.28
        layer?.shadowRadius = 4
        layer?.shadowOffset = CGSize(width: 0, height: 1)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setSymbol(_ name: String) {
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return }
        image = img.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let rect = bounds.insetBy(dx: 1, dy: 1)

        if let fillColor {
            // 彩色主按钮：系统色填充，按下加深。
            let fill = isHighlighted
                ? fillColor.blended(withFraction: 0.3, of: .black) ?? fillColor
                : fillColor
            fill.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        } else {
            // 次级按钮：中性半透明背景（明暗自适应）。
            let highlight = isHighlighted
                ? NSColor.labelColor.withAlphaComponent(0.22)
                : NSColor.labelColor.withAlphaComponent(0.12)
            highlight.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }

        super.draw(dirtyRect)
    }
}
