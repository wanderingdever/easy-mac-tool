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
        var wheelHID = 0
        var wheelQuartz = 0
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
    private var radial: RadialPress?
    private var keyboardTrigger = RadialKeyTrigger.none
    private var lastKeyboardModifiers: UInt64 = 0
    private var modifierSnapshot: UInt64 = 0
    private var activeKeyboard: RadialKeyTrigger?
    private var radialKeyUps = Set<CGKeyCode>()
    // After a stationary modifier-click, the modifier can keep the menu open.
    private var retainedMenu: (drag: RadialDrag, since: Double)?
    private let onRadial: @MainActor @Sendable (RadialInput) -> Void
    private var presses = [Int:MouseGesture]()
    private var downs = [Int:CGEvent]()
    private var physical: [Int:PhysicalButtonProbe] = [:]
    private var held = Set<Int>()
    private var capturedKeys = Set<UInt16>()
    private var diverted = Set<Int>()
    private var substitutions: [UInt16:UInt16] = [:]
    private let deliver: (@Sendable (MouseRule) -> Void)?
    private let replay: (CGEvent) -> Void
    init(deliver: (@Sendable (MouseRule) -> Void)? = nil,
         onRadial: @escaping @MainActor @Sendable (RadialInput) -> Void = { RadialLayoutController.shared.receive($0) },
         replay: @escaping (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) }) {
        self.onRadial = onRadial
        self.deliver = deliver
        self.replay = replay
    }
    private var lastFocus = 0.0
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    func configure(_ settings: MouseConfiguration, profile: InputProfile) {
        lock.withLock {
            pending = Snapshot(settings: settings, profile: profile, generation: pending.generation &+ 1)
        }
    }
    // Invoked only on the event thread. A captured key stays balanced even
    // when the user releases its modifier first or changes the binding.
    func setKeyboardTrigger(_ value: RadialKeyTrigger) {
        guard keyboardTrigger != value else { return }
        cancelKeyboardMenu()
        keyboardTrigger = value
    }

    private func cancelKeyboardMenu() {
        guard activeKeyboard != nil else { return }
        activeKeyboard = nil
        sendRadial(.cancel)
    }

    func routeKeyboardMenu(_ type: CGEventType, _ event: CGEvent, allowStart: Bool) -> Bool {
        let code = CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyUp {
            guard radialKeyUps.remove(code) != nil else { return false }
            if activeKeyboard?.keyCode == code {
                activeKeyboard = nil
                sendRadial(.keyboardRelease)
            }
            return true
        }
        if type == .keyDown && radialKeyUps.contains(code) { return true }
        let flags = event.flags.rawValue
        let pressed = flags & ModifierBits.deviceMask & ~lastKeyboardModifiers
        if type == .flagsChanged { lastKeyboardModifiers = flags & ModifierBits.deviceMask }
        guard !keyboardTrigger.isNone else { return false }
        sync()
        if let active = activeKeyboard {
            if type == .flagsChanged && flags & active.modifiersRaw != active.modifiersRaw {
                activeKeyboard = nil
                sendRadial(.keyboardRelease)
            } else if type == .keyDown {
                cancelKeyboardMenu()
                if code == 53 { radialKeyUps.insert(code); return true }
            }
            return false
        }
        guard allowStart, radial == nil, retainedMenu == nil,
              ModifierBits.matches(keyboardTrigger.modifiersRaw, flags) else { return false }
        if let key = keyboardTrigger.keyCode {
            guard type == .keyDown, key == code, event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
                  !AppSettings.isReservedSystemCombo(keyCode: code, modifiers: event.flags) else { return false }
            radialKeyUps.insert(code)
        } else {
            // Releasing Shift after a Command-Shift shortcut must not
            // re-open a menu bound to the still-held Command key.
            guard type == .flagsChanged, pressed & keyboardTrigger.modifiersRaw != 0 else { return false }
        }
        activeKeyboard = keyboardTrigger
        sendRadial(.keyboardShow)
        return keyboardTrigger.keyCode != nil
    }

    private func sendRadial(_ event: RadialInput) {
        let token = current.generation
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.lock.withLock({ self.pending.generation == token }) else {
                self.onRadial(.cancel)
                return
            }
            self.onRadial(event)
        }
    }

    private func cancelRetainedMenu() {
        guard retainedMenu != nil else { return }
        retainedMenu = nil
        sendRadial(.cancel)
    }

    func modifiersChanged(_ flags: CGEventFlags, at point: CGPoint) {
        sync()
        modifierSnapshot = flags.rawValue & ModifierBits.deviceMask
        if radial?.wheelUp != nil { radial?.wheelUp?.flags = flags }
        guard let menu = retainedMenu else { return }
        let required = menu.drag.rule.modifiers
        guard flags.rawValue & required != required else { return }
        retainedMenu = nil
        sendRadial(.release(menu.drag.location ?? point))
    }

    private func cancelRadial() {
        guard radial != nil else { return }
        radial = nil
        sendRadial(.cancel)
    }

    private func advanceRadial(down: UInt64 = 0, up: UInt64 = 0) {
        guard radial?.advance(down: down, up: up) == true, let radial else { return }
        health.update { $0.matches &+= 1 }
        scroll.reset()
        sendRadial(.show(radial.button, radial.drag))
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
        lastKeyboardModifiers = 0
        radialKeyUps.removeAll()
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
        modifierSnapshot = 0
        cancelKeyboardMenu()
        cancelRetainedMenu()
        cancelRadial()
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
        if let menu = retainedMenu, time - menu.since > 30 { cancelRetainedMenu() }
        for button in Array(presses.keys) {
            guard var press = presses[button] else { continue }
            if button == 2, let up = radial?.wheelUp {
                // Allow Quartz to supply the original up edge. If it never
                // arrives, finish at the HID time, not the end of the grace period.
                if DispatchTime.now().uptimeNanoseconds >= up.time + 40_000_000 {
                    finishWheelUp(up.time, at: up.location)
                }
                continue
            }
            physical[button]?.sample()
            if time - press.began > 30 || physical[button]?.released == true {
                clear(button)
                continue
            }
            if radial?.button == button {
                if !press.consumed { advanceRadial() }
                continue
            }
            if let rule = press.tick(at: time, delay: current.settings.delay, interval: current.settings.interval) {
                presses[button] = press
                fire(rule, at: press.origin)
            }
        }
        if presses.isEmpty && retainedMenu == nil { repeatTimer?.invalidate(); repeatTimer = nil }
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
        if radial?.button == button { cancelRadial() }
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
        if button == 2 {
            wheelButton(down, at: point, flags: flags)
            return
        }
        guard let down else { clear(button); return }
        if down {
            _ = begin(button, at: point, flags: flags, event: nil)
        } else { _ = end(button, at: point, event: nil, releaseFlags: flags) }
    }

    private func wheelButton(_ down: Bool?, at point: CGPoint, flags: CGEventFlags) {
        if down == true {
            health.update { $0.wheelHID &+= 1 }
            if let up = radial?.wheelUp { finishWheelUp(up.time, at: up.location) }
            if radial?.button != 2 {
                // Only supplement a matching radial binding. Other clicks, chords
                // and unassigned buttons are owned exclusively by Quartz.
                guard !held.contains(2), radial == nil,
                      matching(2, flags: flags).contains(where: { $0.action == .radialMenu }) else { return }
                _ = begin(2, at: point, flags: flags, event: nil)
            }
            guard radial?.button == 2 else { return }
            radial?.hasWheelHID = true
            physical[2] = nil
        } else if radial?.hasWheelHID == true {
            guard down != nil else { clear(2); return }
            if downs[2] != nil {
                radial?.wheelUp = (DispatchTime.now().uptimeNanoseconds, point, flags)
            } else {
                // A late HID pair can follow a complete Quartz click. Never
                // replay or dispatch a second short click from HID alone.
                advanceRadial()
                if radial?.presented == true { _ = end(2, at: point, event: nil, releaseFlags: flags) }
                else { clear(2) }
            }
        }
    }

    private func finishWheelUp(_ time: UInt64, at point: CGPoint) {
        guard let up = downs[2]?.copy() else { clear(2); return }
        if let flags = radial?.wheelUp?.flags { up.flags = flags }
        up.type = .otherMouseUp
        up.timestamp = time
        up.location = point
        _ = end(2, at: point, event: up)
    }

    // Some mouse/HID sources carry only the generic flags. Fill a missing
    // side from flagsChanged, never overriding explicit mouse device bits.
    private func mouseModifiers(_ flags: CGEventFlags) -> UInt64 {
        var mods = flags.intersection(MouseRule.mask).rawValue
        if modifierSnapshot != 0 {
            for group in ModifierBits.groups where mods & group.mask == group.generic {
                mods |= modifierSnapshot & group.both
            }
        }
        return mods
    }

    private func matching(_ button: Int, flags: CGEventFlags) -> [MouseRule] {
        let mods = mouseModifiers(flags)
        var candidates = current.profile.rules.filter {
            $0.trigger != .key && $0.button == button && ModifierBits.matches($0.modifiers, mods, includeFn: true) && ($0.chord.map(held.contains) ?? true)
        }
        if radial != nil {
            candidates.removeAll { $0.action == .radialMenu }
        }
        if candidates.contains(where: { $0.chord != nil }) {
            candidates.removeAll { $0.chord == nil }
        }
        return candidates
    }

    private func begin(_ button: Int, at point: CGPoint, flags: CGEventFlags, event: CGEvent?) -> Bool {
        cancelRetainedMenu()
        cancelKeyboardMenu()
        if button == 2, let event {
            health.update { $0.wheelQuartz &+= 1 }
            if let up = radial?.wheelUp { finishWheelUp(up.time, at: up.location) }
            if radial?.hasWheelHID == true {
                // Attach the native event to the same press for short-click replay.
                // Preserve the timer and drag origin if HID arrived first.
                if downs[2] == nil { downs[2] = event.copy() }
                return true
            }
        }
        clear(button)
        health.update { $0.lastButton = button }
        let candidates = matching(button, flags: flags)
        held.insert(button)
        for c in candidates.compactMap(\.chord) { presses[c]?.consumed = true }
        guard !candidates.isEmpty else { return false }
        // Keep ordinary primary-button drags working for wheel-only bindings.
        let passthrough = button <= 1 && candidates.allSatisfy { [.wheelUp,.wheelDown].contains($0.trigger) }
        if let event, !passthrough {
            guard let copy = event.copy() else { return false }
            downs[button] = copy
        }
        if let rule = candidates.first(where: { $0.action == .radialMenu }) {
            radial = RadialPress(rule: rule, origin: point)
            sendRadial(.began(button))
            if rule.trigger == .click { advanceRadial() }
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

    private func end(_ button: Int, at point: CGPoint, event: CGEvent?, releaseFlags: CGEventFlags = []) -> Bool {
        defer { clear(button, cancelled:false) }
        guard var press = presses[button], downs[button] != nil || diverted.contains(button) else { return false }
        if press.consumed { return true }
        if radial?.button == button {
            advanceRadial(down: downs[button]?.timestamp ?? 0, up: event?.timestamp ?? 0)
            let finished = radial
            radial = nil
            if let finished, finished.presented {
                // A diverted Logitech button can leave the system cursor stationary.
                let location = press.rawMotion ? (finished.drag.location ?? point) : point
                let drag = finished.drag
                let required = drag.rule.modifiers
                let flags = event?.flags ?? releaseFlags
                if drag.rule.trigger == .click, required != 0,
                   mouseModifiers(flags) & required == required,
                   hypot(location.x - drag.origin.x, location.y - drag.origin.y) < RadialSelection.deadZone {
                    drag.move(to: location)
                    retainedMenu = (drag, now)
                } else {
                    sendRadial(.release(location))
                }
                return true
            }
            sendRadial(.click)
        } else if let rule = press.tick(at: now, delay: current.settings.delay, interval: current.settings.interval) {
            fire(rule, at: point)
            return true
        }
        if let rule = press.rules.first(where: { $0.trigger == .click && !$0.isPan }) {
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
        guard current.active, diverted.contains(5), var press = presses[5] else { return }
        if let radial, radial.button == 5 {
            let last = press.rawMotion ? (radial.drag.location ?? radial.drag.origin) : radial.drag.origin
            press.rawMotion = true
            presses[5] = press
            radial.drag.move(to: CGPoint(x: last.x + dx, y: last.y + dy))
            return
        }
        guard press.tracksMotion else { return }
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
        if radial?.button == button {
            if !press.rawMotion { radial?.drag.move(to: event.location) }
        } else if press.tracksMotion && !press.rawMotion {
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
        if retainedMenu != nil {
            cancelRetainedMenu()
            if code == 53 { capturedKeys.insert(code); return true }
        }
        if let target = substitutions[code] {
            event.setIntegerValueField(.keyboardEventKeycode, value: Int64(target))
            return false
        }
        guard current.active else { return false }
        let flags = event.flags.intersection(MouseRule.mask).rawValue
        guard let rule = current.profile.rules.first(where: {
            $0.trigger == .key && $0.source == code && ModifierBits.matches($0.modifiers, flags, includeFn: true)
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
        // Prevent incidental MagSpeed ticks from scrolling, zooming or changing
        // foreground apps during selection. Leave ordinary wheel use alone.
        if type == .scrollWheel && (radial != nil || retainedMenu != nil || activeKeyboard != nil) { return true }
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
            if let menu = retainedMenu {
                menu.drag.move(to: event.location)
                return false
            }
            if let radial {
                if presses[radial.button]?.rawMotion != true { radial.drag.move(to: event.location) }
                return false
            }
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
                let horizontal = delta == 0 && x != 0
                let override = horizontal ? wheel.overridesHorizontalAction(event.flags)
                    : event.flags.matches(wheel.horizontalModifier) || (wheel.smooth && event.flags.matches(wheel.zoomModifier))
                if !override && (horizontal ? wheel.horizontalSlider : wheel.verticalSlider) {
                    let positive = (x == 0 ? delta : x) > 0
                    if slider.adjust(event, time: start, up: positive != (horizontal ? wheel.invertSliderX : wheel.invertSliderY)) { return true }
                }
                if horizontal && !override && wheel.horizontalMode == .action {
                    fire(MouseRule(action: (x > 0) != wheel.reverseHorizontal ? wheel.wheelLeft : wheel.wheelRight), at: event.location)
                    return true
                }
            }
        case .leftMouseDown,.rightMouseDown,.otherMouseDown,.leftMouseUp,.rightMouseUp,.otherMouseUp,
             .otherMouseDragged,.leftMouseDragged,.rightMouseDragged:
            let b = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            guard (0...31).contains(b) else { return false }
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
