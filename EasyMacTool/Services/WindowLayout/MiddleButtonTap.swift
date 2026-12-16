import AppKit

nonisolated struct MiddleButtonGesture {
    static let threshold: UInt64 = 180_000_000
    enum Result: Equatable { case pass, click, finish, cancel }
    private(set) var started: UInt64?
    private(set) var presented = false

    mutating func begin(_ time: UInt64) {
        started = time
        presented = false
    }

    mutating func advance(_ time: UInt64) -> Bool {
        guard let started, !presented, time >= started, time - started >= Self.threshold else { return false }
        presented = true
        return true
    }

    mutating func release(_ time: UInt64) -> Result {
        guard let started else { return .pass }
        defer { self = Self() }
        guard time >= started else { return .cancel }
        if presented { return .finish }
        return time - started < Self.threshold ? .click : .cancel
    }
}

/// Gesture state and CGEvents belong exclusively to the event tap's run loop.
/// Configuration and the per-press pointer sample cross threads under locks.
nonisolated final class MiddleButtonTap: @unchecked Sendable {
    /// One sample per press. The tap can run much faster than the display, so
    /// keep just the latest point, including motion during the hold threshold.
    final class Drag: @unchecked Sendable {
        let origin: CGPoint
        private let lock = NSLock()
        private var latest: CGPoint?

        init(origin: CGPoint) { self.origin = origin }

        fileprivate func move(to point: CGPoint) {
            lock.withLock { latest = point }
        }

        var location: CGPoint? { lock.withLock { latest } }
    }

    enum Update: Sendable {
        case button(Int, Bool), show(Drag), release(CGPoint, Int), click(Int), cancel(String)
    }
    private let lock = NSLock()
    private let replay: (CGEvent) -> Void
    private let deliver: @MainActor @Sendable (Update) -> Void
    private var keyboardActive = false
    private var enabled = false
    private var generation = 0
    private var session = 0
    private var gesture = MiddleButtonGesture()
    private var down: CGEvent?
    private var drag: Drag?
    private var timer: Timer?
    private var probe: PhysicalButtonProbe?

    init(replay: @escaping (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) },
         deliver: @escaping @MainActor @Sendable (Update) -> Void = { RadialLayoutController.shared.receive($0) }) {
        self.replay = replay
        self.deliver = deliver
    }

    func setKeyboardActive(_ active: Bool) {
        lock.withLock { keyboardActive = active }
    }

    func configure(enabled: Bool) {
        lock.withLock {
            self.enabled = enabled
            generation &+= 1
        }
    }

    private func send(_ update: Update) {
        let token = session
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lock.withLock({ self.generation == token && self.enabled }) else { return }
            self.deliver(update)
        }
    }

    func reset(_ reason: String) {
        if gesture.started != nil { send(.cancel(reason)) }
        timer?.invalidate()
        timer = nil
        gesture = MiddleButtonGesture()
        down = nil
        drag = nil
        probe = nil
    }

    private func tick() {
        guard let drag, lock.withLock({ enabled && generation == session }) else {
            reset("监听设置已改变")
            return
        }
        let now = DispatchTime.now().uptimeNanoseconds
        probe?.sample()
        if probe?.released == true { reset("未收到松开事件，已恢复监听"); return }
        if let started = gesture.started, now > started, now - started > 60_000_000_000 {
            reset("中键按住超时，已恢复监听")
            return
        }
        if gesture.advance(now) { send(.show(drag)) }
    }

    func consume(_ type: CGEventType, _ event: CGEvent, recording: Bool) -> Bool {
        guard event.getIntegerValueField(.eventSourceUserData) != HotkeyManager.syntheticMarker else { return false }
        let (active, token, keyboard) = lock.withLock { (enabled, generation, keyboardActive) }
        if token != session || recording {
            reset("监听已暂停")
            session = token
        }
        guard active, !recording else { return false }
        let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
        guard button == 2 else {
            if type != .otherMouseDragged { send(.button(button, type == .otherMouseDown)) }
            return false
        }
        switch type {
        case .otherMouseDown:
            reset("上次中键未松开，已重新开始")
            guard !keyboard, let copy = event.copy() else { return false }
            down = copy
            drag = Drag(origin: copy.location)
            // A synthesized CGEvent may carry timestamp zero or a foreign time
            // base. Timer deadlines must always use our own monotonic clock.
            gesture.begin(DispatchTime.now().uptimeNanoseconds)
            if !Thread.isMainThread {
                probe = PhysicalButtonProbe(button: .center)
                probe?.sample()
            }
            send(.button(button, true))
            let timer = Timer(fire: Date(timeIntervalSinceNow: 0.18), interval: 0.05, repeats: true) { [weak self] _ in
                self?.tick()
            }
            self.timer = timer
            RunLoop.current.add(timer, forMode: .common)
            return true
        case .otherMouseDragged:
            guard let drag else { return false }
            drag.move(to: event.location)
            // Keep ordinary pointer motion alive for AppKit without sending a
            // middle-button drag to an app that never received its mouse-down.
            event.type = .mouseMoved
            event.setIntegerValueField(.mouseEventButtonNumber, value: 0)
            return false
        case .otherMouseUp:
            guard let down, let drag else {
                if !keyboard { send(.button(button, false)) }
                return false
            }
            defer { reset("") }
            let now = DispatchTime.now().uptimeNanoseconds
            let start = gesture.started ?? now
            let measured = now - min(now, start)
            let edgeDelta = event.timestamp - min(event.timestamp, down.timestamp)
            // Use the OS edge interval for a quick pair delivered together,
            // but never turn a menu that was already shown into a click.
            let elapsed = !gesture.presented && down.timestamp > 0 && edgeDelta > 0 && edgeDelta < 60_000_000_000
                ? edgeDelta : measured
            let duration = Int(elapsed / 1_000_000)
            if gesture.advance(start + elapsed) { send(.show(drag)) }
            switch gesture.release(start + elapsed) {
            case .click:
                // Preserve coordinates, flags and click count. Never feed replay back into the gesture.
                guard let up = event.copy() else {
                    if let tagged = MouseReplay.tagged(down) { replay(tagged) }
                    send(.cancel("无法复制中键松开事件，已放行"))
                    return false
                }
                guard let first = MouseReplay.tagged(down), let last = MouseReplay.tagged(up) else {
                    send(.cancel("无法标记回放事件，已取消"))
                    return false
                }
                replay(first)
                replay(last)
                send(.click(duration))
            case .finish: send(.release(event.location, duration))
            case .cancel: send(.cancel("事件时间异常"))
            case .pass: return false
            }
            return true
        default: return false
        }
    }
}
