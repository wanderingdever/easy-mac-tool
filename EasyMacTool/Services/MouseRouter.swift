import AppKit

/// A press owns the rule snapshot from mouse down through release.
nonisolated struct MouseGesture {
    let button: Int
    let rules: [MouseRule]
    let origin: CGPoint
    let began: Double
    var dx = 0.0
    var dy = 0.0
    var consumed = false
    var scrolling = false
    var rawMotion = false
    var flags: CGEventFlags = []
    var held = false
    var nextTick: Double = 0
    var pan: Bool { rules.contains(where: \.isPan) }
    var phased: Bool { rules.contains { $0.action == .twoFingerScroll } }
    var tracksMotion: Bool { pan || rules.contains { $0.trigger.isDirection } }

    mutating func move(_ x: Double, _ y: Double, threshold: Double) -> MouseRule? {
        guard tracksMotion, !held else { return nil }
        if pan { consumed = true; return nil }
        dx += x
        dy += y
        guard max(abs(dx),abs(dy)) >= threshold else { return nil }
        let direction: MouseTrigger = abs(dx) > abs(dy) ? (dx > 0 ? .right : .left) : (dy > 0 ? .down : .up)
        guard let rule = rules.first(where: { $0.trigger == direction }) else { return nil }
        consumed = true
        dx = 0
        dy = 0
        held = !rule.repeating
        return rule
    }

    mutating func tick(at now: Double, delay: Double, interval: Double) -> MouseRule? {
        guard !held, !pan, (!consumed || nextTick > 0), now - began >= delay,
              now >= nextTick, let rule = rules.first(where: { $0.trigger == .hold }) else { return nil }
        consumed = true
        held = !rule.repeating
        nextTick = now + interval
        return rule
    }
}

nonisolated final class InputHealthMonitor: @unchecked Sendable {
    struct Stats: Sendable {
        var heart = 0.0
        var timeouts = 0
        var events = 0
        var movements = 0
        var matches = 0
        var lastButton: Int?
        var peak = 0.0
    }
    private let lock = NSLock()
    private var value = Stats()
    var stats: Stats { lock.withLock { value } }
    func update(_ action: (inout Stats) -> Void) { lock.withLock { action(&value) } }
}

/// All mutable press, timer and scroll state stays on HotkeyManager's event thread.
nonisolated final class InputRouter: @unchecked Sendable {
    struct Snapshot: Sendable {
        var settings = MouseConfiguration()
        var profile = InputProfile()
        var radial = false
        var generation = 0
        var active: Bool { settings.enabled && !profile.disabled }
    }
    let health = InputHealthMonitor()
    private let lock = NSLock()
    private var pending = Snapshot()
    private var current = Snapshot()
    private let scroll = ScrollEngine()
    private let slider = MouseSlider()
    private var heartbeat: Timer?
    private var repeatTimer: Timer?
    private var presses = [Int:MouseGesture]()
    private var downs = [Int:CGEvent]()
    private var physical: [Int:PhysicalButtonProbe] = [:]
    private var held = Set<Int>()
    private var capturedKeys = Set<UInt16>()
    private var diverted = Set<Int>()
    private var substitutions: [UInt16:UInt16] = [:]
    private let deliver: (@Sendable (MouseRule) -> Void)?
    private let replay: (CGEvent) -> Void
    init(deliver: (@Sendable (MouseRule) -> Void)? = nil, replay: @escaping (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) }) {
        self.deliver = deliver
        self.replay = replay
    }
    private var lastFocus = 0.0
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    func configure(_ settings: MouseConfiguration, profile: InputProfile, radial: Bool) {
        lock.withLock {
            pending = Snapshot(settings: settings, profile: profile, radial: radial, generation: pending.generation &+ 1)
        }
    }
    private func sync() {
        let next = lock.withLock { pending }
        if next.generation != current.generation {
            reset()
            current = next
        }
    }
    func attach() {
        sync()
        health.update { $0.heart = now }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.sync()
            self.health.update { $0.heart = self.now }
        }
        heartbeat = timer
        RunLoop.current.add(timer, forMode: .common)
    }
    func detach() {
        heartbeat?.invalidate()
        heartbeat = nil
        reset()
        capturedKeys.removeAll()
        for code in Set(substitutions.values) {
            if let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
                up.setIntegerValueField(.eventSourceUserData, value: HotkeyManager.syntheticMarker)
                replay(up)
            }
        }
        substitutions.removeAll()
        health.update { $0.heart = 0 }
    }
    func reset() {
        for press in presses.values where press.scrolling { phase(.cancelled, dx: 0, dy: 0) }
        repeatTimer?.invalidate()
        repeatTimer = nil
        scroll.reset()
        slider.reset()
        presses.removeAll()
        downs.removeAll()
        physical.removeAll()
        held.removeAll()
        diverted.removeAll()
    }

    private func fire(_ rule: MouseRule, at point: CGPoint) {
        health.update { $0.matches &+= 1 }
        if let deliver { deliver(rule); return }
        let token = current.generation
        DispatchQueue.main.async { [weak self] in
            guard let self, self.lock.withLock({ self.pending.generation == token }),
                  !HotkeyManager.shared.isRecording else { return }
            MouseCenter.shared.perform(rule, at: point)
        }
    }

    private func watch() {
        guard repeatTimer == nil else { return }
        let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in self?.tick() }
        repeatTimer = timer
        RunLoop.current.add(timer, forMode: .common)
    }
    private func tick() {
        sync()
        let time = now
        for button in Array(presses.keys) {
            guard var press = presses[button] else { continue }
            physical[button]?.sample()
            if time - press.began > 30 || physical[button]?.released == true {
                clear(button)
                continue
            }
            if let rule = press.tick(at: time, delay: current.settings.delay, interval: current.settings.interval) {
                presses[button] = press
                fire(rule, at: press.origin)
            }
        }
        if presses.isEmpty { repeatTimer?.invalidate(); repeatTimer = nil }
    }

    private func phase(_ value: CGScrollPhase, dx: Double, dy: Double) {
        guard let event = CGEvent(scrollWheelEvent2Source:nil,units:.pixel,wheelCount:2,
                                  wheel1:Int32(max(-32767,min(32767,dy))),wheel2:Int32(max(-32767,min(32767,dx))),wheel3:0) else { return }
        event.setIntegerValueField(.scrollWheelEventScrollPhase,value:Int64(value.rawValue))
        event.setIntegerValueField(.scrollWheelEventIsContinuous,value:1)
        event.setIntegerValueField(.eventSourceUserData,value:HotkeyManager.syntheticMarker)
        replay(event)
    }

    private func clear(_ button: Int, cancelled: Bool = true) {
        if presses[button]?.scrolling == true { phase(cancelled ? .cancelled : .ended, dx:0,dy:0) }
        held.remove(button)
        presses[button] = nil
        downs[button] = nil
        physical[button] = nil
        diverted.remove(button)
    }

    func vendor(_ button: Int, down: Bool?, point: CGPoint, flags: CGEventFlags) {
        sync()
        guard current.active else { return }
        guard let down else { clear(button); return }
        if down {
            _ = begin(button, at: point, flags: flags, event: nil)
        } else { _ = end(button, at: point, event: nil) }
    }

    private func begin(_ button: Int, at point: CGPoint, flags: CGEventFlags, event: CGEvent?) -> Bool {
        clear(button)
        health.update { $0.lastButton = button }
        let mods = flags.intersection(MouseRule.mask).rawValue
        var candidates = current.profile.rules.filter {
            $0.trigger != .key && $0.button == button && $0.modifiers == mods && ($0.chord.map(held.contains) ?? true)
        }
        held.insert(button)
        if candidates.contains(where: { $0.chord != nil }) {
            candidates.removeAll { $0.chord == nil }
            for c in candidates.compactMap(\.chord) { presses[c]?.consumed = true }
        }
        guard !candidates.isEmpty else { return false }
        // Keep ordinary primary-button drags working for wheel-only bindings.
        let passthrough = button <= 1 && candidates.allSatisfy { [.wheelUp,.wheelDown].contains($0.trigger) }
        if let event, !passthrough {
            guard let copy = event.copy() else { return false }
            downs[button] = copy
        }
        if event == nil { diverted.insert(button) }
        if heartbeat != nil, event != nil, let b = CGMouseButton(rawValue: UInt32(button)) {
            physical[button] = PhysicalButtonProbe(button: b)
            physical[button]?.sample()
        }
        presses[button] = MouseGesture(button: button, rules: candidates, origin: point, began: now, flags: flags)
        watch()
        return !passthrough
    }

    private func end(_ button: Int, at point: CGPoint, event: CGEvent?) -> Bool {
        defer { clear(button, cancelled:false) }
        guard var press = presses[button], downs[button] != nil || diverted.contains(button) else { return false }
        if press.consumed { return true }
        if let rule = press.tick(at: now, delay: current.settings.delay, interval: current.settings.interval)
            ?? press.rules.first(where: { $0.trigger == .click && !$0.isPan }) {
            fire(rule, at: point)
        } else if let first = downs[button], let last = event?.copy() {
            guard let down = MouseReplay.tagged(first), let up = MouseReplay.tagged(last) else { return false }
            replay(down)
            replay(up)
        }
        return true
    }

    func vendorMotion(_ dx: Double, _ dy: Double) {
        sync()
        guard current.active, diverted.contains(5), var press = presses[5], press.tracksMotion else { return }
        if !press.rawMotion {
            press.rawMotion = true
            press.dx = 0
            press.dy = 0
        }
        let flags = press.flags
        applyMotion(&press, dx: dx, dy: dy, flags: flags)
        presses[5] = press
    }

    private func applyMotion(_ press: inout MouseGesture, dx: Double, dy: Double, flags: CGEventFlags) {
        if press.pan {
            let sign = current.settings.invertPan ? -1.0 : 1.0
            if press.phased {
                phase(press.scrolling ? .changed : .began, dx:sign*dx, dy:sign*dy)
                press.scrolling = true
            } else {
                scroll.pan(deltaX: sign*dx, deltaY: sign*dy, flags: flags,
                           profile: current.profile.scroll, inertia: current.settings.inertia)
            }
        }
        if let rule = press.move(dx, dy, threshold: current.settings.distance) { fire(rule, at: press.origin) }
    }

    private func move(_ event: CGEvent, button: Int) -> Bool {
        guard var press = presses[button], downs[button] != nil || diverted.contains(button) else { return false }
        if press.tracksMotion && !press.rawMotion {
            let dx = Double(event.getIntegerValueField(.mouseEventDeltaX))
            let dy = Double(event.getIntegerValueField(.mouseEventDeltaY))
            applyMotion(&press, dx: dx, dy: dy, flags: event.flags)
            presses[button] = press
            if current.settings.lockCursor { event.location = press.origin }
        }
        event.type = .mouseMoved
        event.setIntegerValueField(.mouseEventButtonNumber, value: 0)
        return false
    }

    func keyUp(_ event: CGEvent) -> Bool {
        let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        if let target = substitutions.removeValue(forKey: code) {
            event.setIntegerValueField(.keyboardEventKeycode, value: Int64(target))
            return false
        }
        return capturedKeys.remove(code) != nil
    }

    func keyDown(_ event: CGEvent) -> Bool {
        sync()
        let code = UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        if let target = substitutions[code] {
            event.setIntegerValueField(.keyboardEventKeycode, value: Int64(target))
            return false
        }
        guard current.active else { return false }
        let flags = event.flags.intersection(MouseRule.mask).rawValue
        guard let rule = current.profile.rules.first(where: {
            $0.trigger == .key && $0.source == code && $0.modifiers == flags
        }) else { return false }
        if rule.action == .shortcut && rule.modifiers == 0 && rule.flags == 0 {
            substitutions[code] = rule.key
            event.setIntegerValueField(.keyboardEventKeycode, value: Int64(rule.key))
            health.update { $0.matches &+= 1 }
            return false
        }
        capturedKeys.insert(code)
        if rule.repeating || event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { fire(rule, at: event.location) }
        return true
    }

    func route(_ type: CGEventType, _ event: CGEvent) -> Bool {
        sync()
        guard current.active else { return false }
        let marker = event.getIntegerValueField(.eventSourceUserData)
        guard marker != HotkeyManager.syntheticMarker && marker != 0x6361_7063_0001 else { return false }
        let start = now
        defer {
            let ms = (now - start)*1000
            health.update { $0.events &+= 1; $0.peak = max($0.peak,ms) }
        }
        let p = current.profile
        if (type == .leftMouseDown && p.focusLeft) || (type == .rightMouseDown && p.focusRight) ||
            (type == .scrollWheel && p.focusWheel && start - lastFocus > 0.25) {
            lastFocus = start
            let location = event.location
            DispatchQueue.main.async { MouseCenter.raise(at: location) }
        }
        switch type {
        case .mouseMoved:
            health.update { $0.movements &+= 1 }
            if p.scroll.enabled && (p.scroll.verticalSlider || p.scroll.horizontalSlider) { slider.hover(event.location, time: start) }
            if let button = diverted.first(where: { presses[$0]?.tracksMotion == true }) { return move(event, button: button) }
        case .scrollWheel:
            let delta = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
            let discrete = event.getIntegerValueField(.scrollWheelEventIsContinuous) == 0 &&
                event.getIntegerValueField(.scrollWheelEventScrollPhase) == 0 &&
                event.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0
            if discrete && delta != 0 {
                for button in presses.keys.sorted() {
                    if let rule = presses[button]?.rules.first(where: { $0.trigger == (delta > 0 ? .wheelUp : .wheelDown) }) {
                        presses[button]?.consumed = true
                        fire(rule, at: event.location)
                        return true
                    }
                }
            }
            let wheel = p.scroll
            if wheel.enabled && discrete {
                let x = event.getIntegerValueField(.scrollWheelEventDeltaAxis2)
                let shift = wheel.horizontalModifier != 0 && event.flags.rawValue & wheel.horizontalModifier == wheel.horizontalModifier
                let horizontal = shift || (delta == 0 && x != 0)
                if horizontal ? wheel.horizontalSlider : wheel.verticalSlider {
                    let positive = (x == 0 ? delta : x) > 0
                    if slider.adjust(event, time: start, up: positive != (horizontal ? wheel.invertSliderX : wheel.invertSliderY)) { return true }
                }
                if x != 0 && delta == 0 && !shift && wheel.horizontalMode == .action {
                    fire(MouseRule(action: (x > 0) != wheel.reverseHorizontal ? wheel.wheelLeft : wheel.wheelRight), at: event.location)
                    return true
                }
            }
        case .leftMouseDown,.rightMouseDown,.otherMouseDown,.leftMouseUp,.rightMouseUp,.otherMouseUp,
             .otherMouseDragged,.leftMouseDragged,.rightMouseDragged:
            let b = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            guard (0...31).contains(b), !(b == 2 && current.radial) else { return false }
            switch type {
            case .leftMouseDown,.rightMouseDown,.otherMouseDown: return begin(b, at: event.location, flags: event.flags, event: event)
            case .leftMouseUp,.rightMouseUp,.otherMouseUp: return end(b, at: event.location, event: event)
            default:
                if presses[b] != nil { return move(event, button: b) }
            }
        default: return false
        }
        return scroll.handle(event, profile: p.scroll)
    }
}

/// WindowServer can block a button-state query indefinitely. One outstanding
/// query across all presses bounds both the thread count and the queue length.
nonisolated final class PhysicalButtonProbe: @unchecked Sendable {
    private static let slot = DispatchSemaphore(value: 1)
    private static let io = DispatchQueue(label: "com.easy.EasyMacTool.button-state")
    private let button: CGMouseButton
    private let lock = NSLock()
    private var seen = false
    private var missing = 0
    init(button: CGMouseButton) { self.button = button }
    var released: Bool { lock.withLock { missing >= 2 } }
    func sample() {
        guard Self.slot.wait(timeout: .now()) == .success else { return }
        Self.io.async { [weak self] in
            defer { Self.slot.signal() }
            guard let self else { return }
            observe(CGEventSource.buttonState(.hidSystemState, button: button))
        }
    }
    func observe(_ down: Bool) {
        lock.withLock {
            if down { seen = true; missing = 0 }
            else if seen { missing += 1 }
        }
    }
}

/// A copy can retain a third-party source tag that Quartz refuses to change.
/// Only replay a verified event, rebuilding that rare case from its mouse data.
nonisolated enum MouseReplay {
    static func tagged(_ edge: CGEvent) -> CGEvent? {
        let marker = HotkeyManager.syntheticMarker
        edge.setIntegerValueField(.eventSourceUserData, value: marker)
        if edge.getIntegerValueField(.eventSourceUserData) == marker { return edge }
        let number = edge.getIntegerValueField(.mouseEventButtonNumber)
        guard (0...31).contains(number), let button = CGMouseButton(rawValue: UInt32(number)),
              let fresh = CGEvent(mouseEventSource: nil, mouseType: edge.type,
                                  mouseCursorPosition: edge.location, mouseButton: button) else { return nil }
        fresh.timestamp = edge.timestamp
        fresh.flags = edge.flags
        fresh.setIntegerValueField(.mouseEventButtonNumber, value: number)
        fresh.setIntegerValueField(.mouseEventClickState, value: edge.getIntegerValueField(.mouseEventClickState))
        fresh.setIntegerValueField(.eventSourceUserData, value: marker)
        return fresh.getIntegerValueField(.eventSourceUserData) == marker ? fresh : nil
    }
}
