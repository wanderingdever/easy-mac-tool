import AppKit
import Combine

/// Public-API trackpad swipe monitor. Uses global gesture events instead of a
/// private HID tap; suitable as a first implementation, with tuning knobs for
/// sensitivity if the system delivers smaller deltas.
@MainActor
final class TrackpadGestureMonitor {
    enum Direction {
        case left
        case right
    }

    private var monitor: Any?
    private var localMonitor: Any?
    private var gestureStarted = false
    private var onSwipe: (@MainActor (Direction) -> Void)?
    private var origin: CGPoint?
    private var subscription: AnyCancellable?

    func bind(to settings: AppSettings, onSwipe: @escaping @MainActor (Direction) -> Void) {
        subscription = settings.$windowSwitcherEnabled
            .combineLatest(settings.$trackpadSwipeEnabled)
            .map { $0 && $1 }
            .removeDuplicates()
            .sink { [weak self] enabled in
                if enabled { self?.start(onSwipe: onSwipe) }
                else { self?.stop() }
            }
    }

    var isRunning: Bool { monitor != nil || localMonitor != nil }

    private func start(onSwipe: @escaping @MainActor (Direction) -> Void) {
        stop()
        self.onSwipe = onSwipe
        // P2: global monitor 只在其他 app 前台时收到事件——本 app 自己的
        // 面板/窗口为 key 时（如切换器面板打开）三指滑动只走 local 派发。
        // 两种 monitor 都挂，行为一致；local 必须原样返回 event 放行。
        monitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.gesture, .beginGesture, .endGesture]
        ) { [weak self] event in
            guard let self else { return }
            Task { @MainActor [weak self] in
                self?.handle(event)
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.gesture, .beginGesture, .endGesture]
        ) { [weak self] event in
            guard let self else { return event }
            Task { @MainActor [weak self] in
                self?.handle(event)
            }
            return event
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
        }
        monitor = nil
        localMonitor = nil
        onSwipe = nil
        gestureStarted = false
        origin = nil
    }

    private func handle(_ event: NSEvent) {
        if event.type == .beginGesture {
            gestureStarted = true
            origin = nil
        } else if event.type == .endGesture {
            gestureStarted = false
            origin = nil
            return
        }
        guard gestureStarted else { return }
        let touches = event.allTouches().filter {
            $0.phase == .began || $0.phase == .moved || $0.phase == .stationary
        }
        // Gesture events are not scroll-wheel events. Measure displacement in
        // normalized touch coordinates, independent of device DPI.
        guard touches.count == 3 else {
            origin = nil
            if touches.count > 3 { gestureStarted = false }
            return
        }
        let center = touches.reduce(CGPoint.zero) { sum, touch in
            CGPoint(x: sum.x + touch.normalizedPosition.x / 3, y: sum.y + touch.normalizedPosition.y / 3)
        }
        guard let origin else { self.origin = center; return }
        guard let direction = Self.direction(from: origin, to: center) else { return }
        gestureStarted = false
        onSwipe?(direction)
    }

    static func direction(from start: CGPoint, to end: CGPoint) -> Direction? {
        let dx = end.x - start.x
        guard abs(dx) >= 0.05, abs(dx) > abs(end.y - start.y) else { return nil }
        return dx < 0 ? .left : .right
    }
}
