import AppKit
import Combine
import SwiftUI

/// Use the same coordinates for pointer events and intercepted drags.
struct RadialSelection {
    nonisolated static let deadZone: CGFloat = 20
    let center: CGPoint
    let drag: RadialDrag?
    private(set) var didMove = false

    init(center: CGPoint, drag: RadialDrag? = nil) {
        self.drag = drag
        self.center = drag.map { Self.appKitPoint($0.origin) } ?? center
    }

    static func appKitPoint(_ location: CGPoint) -> CGPoint {
        CGPoint(x: location.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - location.y)
    }

    mutating func update(at location: CGPoint? = nil) -> WindowLayoutAction {
        // Some drivers send ordinary mouse moves instead of middle drags.
        // Use the system pointer until an actual drag sample is available.
        let point = location ?? drag?.location.map { Self.appKitPoint($0) } ?? NSEvent.mouseLocation
        let dx = point.x - center.x
        let dy = point.y - center.y
        guard hypot(dx, dy) >= Self.deadZone else { return .fullScreen }
        didMove = true
        return RadialSector.sector(forAngleDegrees: atan2(dy, dx) * 180 / .pi).action
    }
}

/// Keyboard and mouse sessions share the same panel, selection and commit path.
@MainActor
final class RadialLayoutController: ObservableObject {
    static let shared = RadialLayoutController()
    /// Whether the radial overlay is currently on screen.
    @Published private(set) var isActive = false
    /// The currently highlighted layout action (nil = nothing selected).
    @Published private(set) var activeAction: WindowLayoutAction? = nil
    private var movementTimer: Timer?
    private var mousePending = false
    private let panelSize = CGSize(width: 150, height: 150)
    private var selection = RadialSelection(center: .zero)
    /// 呼出时鼠标所在屏幕；径向布局作用到此屏幕（与菜单同屏）。
    private var activeScreen: NSScreen?
    private var panelFrame: CGRect = .zero
    private var panel: NSPanel?
    private var hostingView: NSHostingView<RadialOverlayView>?

    private init() {}

    /// Called by AppCoordinator before a discrete layout shortcut fires, so a
    /// held radial session doesn't also apply a stale sector on release.
    func clearActiveAction() {
        mousePending = false
        tearDown()
    }

    func receive(_ update: RadialInput) {
        switch update {
        case .keyboardShow:
            arm(drag: nil)
        case .keyboardRelease:
            guard isActive else { return }
            handleMouseMove()
            commit()
        case .began:
            mousePending = true
        case .show(_, let drag):
            guard mousePending else { return }
            arm(drag: drag)
            if isActive { MouseCenter.shared.radialOpened(drag.rule) }
        case .release(let location):
            mousePending = false
            guard isActive else { return }
            handleMouseMove(to: RadialSelection.appKitPoint(location))
            commit()
        case .click, .cancel:
            mousePending = false
            if isActive { tearDown() }
        }
    }

    private func handleMouseMove(to location: CGPoint? = nil) {
        guard isActive else { return }
        let action = selection.update(at: location)
        if activeAction != action { activeAction = action }
    }

    /// Opens the radial menu in a small panel centered on the current mouse
    /// position, clamped to screen bounds.
    private func arm(drag: RadialDrag?) {
        guard !isActive, !HotkeyManager.shared.isRecording else { return }
        guard AccessibilityChecker.isTrusted else {
            AccessibilityChecker.request([.accessibility])
            ToastWindow.show(message: "径向窗口布局需要辅助功能权限", duration: 3)
            return
        }
        selection = RadialSelection(center: NSEvent.mouseLocation, drag: drag)
        let location = selection.center
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(location) })
            ?? nearestScreen(to: location)
            ?? NSScreen.main else { return }
        activeAction = .fullScreen
        activeScreen = screen
        // 以鼠标为几何中心，夹紧在屏幕内
        let half = CGPoint(x: panelSize.width / 2, y: panelSize.height / 2)
        var origin = CGPoint(x: location.x - half.x, y: location.y - half.y)
        origin.x = min(max(origin.x, screen.frame.minX), screen.frame.maxX - panelSize.width)
        origin.y = min(max(origin.y, screen.frame.minY), screen.frame.maxY - panelSize.height)
        panelFrame = CGRect(origin: origin, size: panelSize)
        setupPanel()
        present()
        handleMouseMove()
        let timer = Timer(timeInterval: 1 / Double(max(60, screen.maximumFramesPerSecond)), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleMouseMove() }
        }
        movementTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func commit() {
        let action = selection.didMove ? activeAction : nil
        let screen = activeScreen
        tearDown()
        if let action, let screen {
            Task { _ = await WindowLayoutManager.shared.apply(action, screen: screen) }
        }
    }

    /// 鼠标在屏幕缝隙（dead zone，两屏交界处）时，按距离选最近的屏，
    /// 避免误落到主屏（与切换器/剪贴板的多屏兜底策略一致）。
    private func nearestScreen(to point: CGPoint) -> NSScreen? {
        guard !NSScreen.screens.isEmpty else { return nil }
        var best: (screen: NSScreen, distance: CGFloat)?
        for screen in NSScreen.screens {
            let rect = screen.frame
            // 鼠点到 rect 最近点的距离（在 rect 内则距离为 0）
            let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
            let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
            let distance = sqrt(dx * dx + dy * dy)
            if best == nil || distance < best!.distance {
                best = (screen, distance)
            }
        }
        return best?.screen
    }

    // MARK: - Panel lifecycle

    private func setupPanel() {
        if panel == nil {
            let p = NSPanel(
                contentRect: .zero,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.level = .screenSaver
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            p.hidesOnDeactivate = false
            p.worksWhenModal = true
            p.isReleasedWhenClosed = false
            p.ignoresMouseEvents = true
            panel = p
        }
        panel?.setFrame(panelFrame, display: false)
    }

    private func present() {
        guard let panel else { return }
        if hostingView == nil {
            let hosting = NSHostingView(rootView: RadialOverlayView(controller: self))
            hosting.wantsLayer = true
            hosting.layer?.isOpaque = false
            hosting.layer?.backgroundColor = nil
            hosting.autoresizingMask = [.width, .height]  // 跟随面板尺寸变化
            hostingView = hosting
            panel.contentView = hosting
        }
        // 确保面板始终是我们期望的小面板 frame（夹紧在屏幕内、以鼠标为中心）。
        panel.setFrame(panelFrame, display: true)
        panel.orderFrontRegardless()
        isActive = true
    }

    private func tearDown() {
        movementTimer?.invalidate()
        movementTimer = nil
        selection = RadialSelection(center: .zero)
        activeScreen = nil
        isActive = false
        activeAction = nil
        panel?.orderOut(nil)
    }
}
