import AppKit
import Combine
import SwiftUI
import os

/// Both triggers use the same AppKit coordinates, dead zone and sector mapping.
struct RadialSelection {
    let center: CGPoint
    let drag: MiddleButtonTap.Drag?
    private(set) var didMove = false

    init(center: CGPoint, drag: MiddleButtonTap.Drag? = nil) {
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
        guard hypot(dx, dy) >= 20 else { return .fullScreen }
        didMove = true
        return RadialSector.sector(forAngleDegrees: atan2(dy, dx) * 180 / .pi).action
    }
}

/// Drives the Loop-style radial window-layout interaction. The menu can be
/// summoned by either:
///   - holding the configured mouse button (default: middle button), or
///   - holding a configured modifier-hold shortcut (e.g. right Command).
/// While held, moving the mouse picks a sector (or the center for full screen);
/// releasing applies the layout.
///
/// The event tap owns mouse gestures. AppKit only observes the modifier shortcut.
@MainActor
final class RadialLayoutController: ObservableObject {
    static let shared = RadialLayoutController()
    nonisolated private static let logger = Logger(subsystem: "com.easymactool", category: "RadialLayout")

    /// Whether the radial overlay is currently on screen.
    @Published private(set) var isActive = false
    /// The currently highlighted layout action (nil = nothing selected).
    @Published private(set) var activeAction: WindowLayoutAction? = nil
    @Published private(set) var monitorsInstalled = false
    @Published private(set) var lastMiddleButtonPress: Date?

    private enum Trigger {
        case middleButton
        case keyboard
    }

    @Published private(set) var middleStatus = "等待中键事件"
    @Published private(set) var tapReady = false
    private var movementTimer: Timer?
    private var enabled = false
    private var middlePending = false
    private let panelSize = CGSize(width: 150, height: 150)
    private var keyTrigger: RadialKeyTrigger = .none
    private var monitors: [Any] = []
    private var activeTrigger: Trigger?
    private var selection = RadialSelection(center: .zero)
    /// 呼出时鼠标所在屏幕；径向布局作用到此屏幕（与菜单同屏）。
    private var activeScreen: NSScreen?
    private var panelFrame: CGRect = .zero
    private var panel: NSPanel?
    private var hostingView: NSHostingView<RadialOverlayView>?

    private init() {}

    /// Installs the monitors for the current trigger configuration.
    func start(keyTrigger: RadialKeyTrigger, reinstall: Bool = false) {
        guard reinstall || !monitorsInstalled || self.keyTrigger != keyTrigger else { return }
        stop()
        self.keyTrigger = keyTrigger
        enabled = true
        installMonitors()
        refreshTapStatus()
    }

    /// Removes the monitors and any active session.
    func stop() {
        enabled = false
        middlePending = false
        tapReady = false
        HotkeyManager.shared.middleButton.configure(enabled: false)
        tearDown()
        for monitor in monitors {
            NSEvent.removeMonitor(monitor)
        }
        monitors = []
        monitorsInstalled = false
    }

    /// Called by AppCoordinator before a discrete layout shortcut fires, so a
    /// held radial session doesn't also apply a stale sector on release.
    func clearActiveAction() {
        tearDown()
    }

    func refreshTapStatus() {
        let ready = enabled && HotkeyManager.shared.isTapHealthy && AccessibilityChecker.isTrusted
        guard ready != tapReady else { return }
        tapReady = ready
        HotkeyManager.shared.middleButton.configure(enabled: ready)
        if !ready { middlePending = false; tearDown() }
    }

    func receive(_ update: MiddleButtonTap.Update) {
        guard enabled else { return }
        switch update {
        case .button(let number, let pressed):
            let edge = pressed ? "按下" : "松开"
            middleStatus = "按钮 \(number) \(edge)"
            if number == 2 {
                middlePending = pressed
                if pressed { lastMiddleButtonPress = Date() }
            }
        case .show(let drag):
            arm(.middleButton, drag: drag)
            middleStatus = activeTrigger == .middleButton ? "按钮 2 长按中，已显示菜单" : "未显示，请检查权限或键盘触发状态"
        case .release(let location, let ms):
            middlePending = false
            guard activeTrigger == .middleButton else {
                middleStatus += " · 已松开 \(ms) ms"
                return
            }
            handleMouseMove(to: RadialSelection.appKitPoint(location))
            middleStatus = "按钮 2 松开 · \(ms) ms · " + (selection.didMove ? "已选择布局" : "未移动")
            commit()
        case .cancel(let reason):
            middlePending = false
            if activeTrigger == .middleButton { tearDown() }
            middleStatus = reason
        case .click(let ms):
            middlePending = false
            if activeTrigger == .middleButton { tearDown() }
            middleStatus = "按钮 2 松开 · \(ms) ms · 已补发短按"
        }
    }

    private func installMonitors() {
        guard !keyTrigger.isNone else { monitorsInstalled = true; return }
        let global = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            MainActor.assumeIsolated { self?.handle(event) }
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            self?.handle(event)
            return event
        }
        monitors = [global, local].compactMap { $0 }
        monitorsInstalled = monitors.count == 2
    }

    private func handle(_ event: NSEvent) {
        let held = UInt64(event.modifierFlags.rawValue) & ModifierBits.deviceMask
        let target = keyTrigger.modifiersRaw
        if activeTrigger == .keyboard {
            if held & target != target {
                handleMouseMove()
                commit()
            }
        } else if !middlePending, target != 0, held == target {
            arm(.keyboard)
        }
    }

    private func handleMouseMove(to location: CGPoint? = nil) {
        guard isActive else { return }
        let action = selection.update(at: location)
        if activeAction != action { activeAction = action }
    }

    /// Opens the radial menu in a small panel centered on the current mouse
    /// position, clamped to screen bounds.
    private func arm(_ trigger: Trigger, drag: MiddleButtonTap.Drag? = nil) {
        guard activeTrigger == nil, !HotkeyManager.shared.isRecording else { return }
        guard AccessibilityChecker.isTrusted else {
            if trigger == .middleButton {
                AccessibilityChecker.request([.accessibility])
                ToastWindow.show(message: "径向窗口布局需要辅助功能权限", duration: 3)
            }
            return
        }
        selection = RadialSelection(center: NSEvent.mouseLocation, drag: drag)
        let location = selection.center
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(location) })
            ?? nearestScreen(to: location)
            ?? NSScreen.main else { return }
        if trigger == .keyboard { HotkeyManager.shared.middleButton.setKeyboardActive(true) }
        activeTrigger = trigger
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
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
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
        if activeTrigger == .keyboard { HotkeyManager.shared.middleButton.setKeyboardActive(false) }
        activeTrigger = nil
        activeScreen = nil
        isActive = false
        activeAction = nil
        panel?.orderOut(nil)
    }
}
