import AppKit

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
    private let minSwipeDelta: CGFloat = 5

    var isRunning: Bool { monitor != nil || localMonitor != nil }

    func start(onSwipe: @escaping @MainActor (Direction) -> Void) {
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
    }

    private func handle(_ event: NSEvent) {
        if event.type == .beginGesture {
            gestureStarted = true
            return
        }
        if event.type == .endGesture {
            gestureStarted = false
            return
        }
        guard gestureStarted, event.type == .gesture else { return }

        let touches = event.allTouches()
        let down = touches.filter {
            $0.phase == .began || $0.phase == .moved || $0.phase == .stationary
        }
        guard down.count >= 3 else { return }

        // P2 实机验证项：.gesture 事件的 scrollingDeltaX/Y 在部分系统版本上
        // 恒为 0（手势增量走 touches 位置差而非滚动轴）。若实机验证确认
        // 三指滑动无法触发切换器，应改为累加 touches 位置差判定方向；
        // 未验证前不盲改（错误的方向推导比不触发更糟）。
        let dx = event.scrollingDeltaX
        let dy = event.scrollingDeltaY
        if abs(dx) >= minSwipeDelta, abs(dx) > abs(dy) {
            onSwipe?(dx < 0 ? .left : .right)
            gestureStarted = false
        }
    }
}
