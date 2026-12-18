import CoreGraphics
import SwiftUI

private nonisolated func bounded(_ value: Double, _ range: ClosedRange<Double>, fallback: Double = 1) -> Double {
    value.isFinite ? min(range.upperBound, max(range.lowerBound, value)) : fallback
}

nonisolated struct ScrollProfile: Codable, Equatable, Sendable {
    var enabled = false
    var smooth = true
    var accelerated = true
    var reverseVertical = false
    var reverseHorizontal = false
    enum Horizontal: String, Codable, CaseIterable, Sendable {
        case scroll = "水平滚动", vertical = "垂直滚动", zoom = "应用缩放", action = "执行动作"
    }
    var horizontalMode = Horizontal.scroll
    var wheelLeft = MouseAction.back
    var wheelRight = MouseAction.forward
    var verticalSlider = false
    var horizontalSlider = false
    var invertSliderY = false
    var invertSliderX = false
    var horizontalGain = 1.0
    var duration = 12
    var brake = 4
    var filter = 0.0
    var horizontalModifier = CGEventFlags.maskShift.rawValue
    var zoomModifier: UInt64 = 0
    var gainModifier: UInt64 = 0
    var reverseShift = false
    var reverseZoom = false
    var modifierGain = 3.0
    struct SideKeys: Codable, Equatable, Sendable {
        var vertical: UInt64 = 0
        var zoom: UInt64 = 0
        var gain: UInt64 = 0
        var multiplier = 3.0
        var reverseVertical = false
        var reverseZoom = false
    }
    // Older profiles applied temporary gain to both axes. Materialize a copy
    // before either wheel is edited so future changes stay independent.
    private var sideKeys: SideKeys? = SideKeys()
    var thumb: SideKeys {
        get { sideKeys ?? SideKeys(gain: gainModifier, multiplier: modifierGain) }
        set { sideKeys = newValue }
    }
    mutating func migrateSideKeys() {
        if sideKeys == nil { sideKeys = thumb }
    }
    func overridesHorizontalAction(_ flags: CGEventFlags) -> Bool {
        flags.matches(thumb.vertical) || (smooth && flags.matches(thumb.zoom))
    }
    var pointerEnabled = false
    var pointerSpeed = 1.0
    var pointerAcceleration = 0.0
    var pointerModifier: UInt64 = 0
    var pointerModifierGain = 0.5

    // Speed has different units in the two modes. Preserve all four settings
    // independently when the user toggles acceleration or smoothing.
    private var lineSpeed = 3.0
    private var acceleratedLineSpeed = 3.0
    private var pixelSpeed = 6.0
    private var acceleratedPixelSpeed = 6.0
    private var lineAcceleration = 0.6
    private var pixelAcceleration = 0.6

    var speed: Double {
        get {
            if smooth { return accelerated ? acceleratedPixelSpeed : pixelSpeed }
            return accelerated ? acceleratedLineSpeed : lineSpeed
        }
        set {
            if smooth {
                if accelerated { acceleratedPixelSpeed = newValue } else { pixelSpeed = newValue }
            } else {
                if accelerated { acceleratedLineSpeed = newValue } else { lineSpeed = newValue }
            }
        }
    }

    var acceleration: Double {
        get { smooth ? pixelAcceleration : lineAcceleration }
        set { if smooth { pixelAcceleration = newValue } else { lineAcceleration = newValue } }
    }

    init() {}

    func pointerGain(dx: Double, dy: Double, flags: CGEventFlags) -> Double {
        let speed = bounded(pointerSpeed, 0.2...4)
        let boost = bounded(pointerAcceleration, 0...2) * min(hypot(dx, dy) / 24, 1)
        let factor = flags.matches(pointerModifier) ? bounded(pointerModifierGain, 0.1...4) : 1
        return min(6, speed * (1 + boost) * factor)
    }
}

extension CGEventFlags {
    nonisolated func matches(_ mask: UInt64) -> Bool {
        guard mask != 0, rawValue & mask == mask else { return false }
        return ModifierBits.groups.allSatisfy { group in
            mask & group.both == 0 || (rawValue ^ mask) & group.both == 0
        }
    }
}

/// Unit-area wheel impulse. The first part has constant speed and the tail
/// decelerates linearly. Integrate elapsed time so missed frames lose no travel.
nonisolated struct ScrollCurve {
    let frames: Double
    let brake: Double
    let filter: Double

    init(_ profile: ScrollProfile) {
        frames = bounded(Double(profile.duration), 1...60)
        brake = bounded(Double(profile.brake), 1...frames)
        filter = bounded(profile.filter, 0...1, fallback: 0)
    }

    var duration: Double { frames / 60 }
    var distance: Double { (frames + brake) / 2 }

    func progress(_ elapsed: Double) -> Double {
        let frame = max(0, elapsed * 60)
        if frame >= frames { return 1 }
        let tail = max(0, frame - brake)
        let integral = frame - (tail > 0 ? tail * tail / (2 * (frames - brake)) : 0)
        return min(1, integral / distance)
    }
}

/// Confined to the event tap run loop. Synthetic events are never fed back
/// into the engine. No sleeps, preference reads or synchronous main-queue work.
nonisolated final class ScrollEngine: @unchecked Sendable {
    static let marker: Int64 = 0x45415354
    private struct Pulse {
        var start: Double
        var delta: SIMD2<Double>
        var sent: Double = 0
        var filtered: Double = 0
        var age: Double = 0

        mutating func advance(to now: Double, curve: ScrollCurve) -> SIMD2<Double> {
            let elapsed = max(age, now - start)
            let target = curve.progress(elapsed)
            let progress: Double
            if curve.filter > 0, target < 1 {
                // First-order low-pass with elapsed-time compensation. Ease
                // the delay out as the impulse ends, preserving total travel.
                let tau = min(0.05, curve.duration * 0.25) * curve.filter
                let alpha = 1 - exp(-(elapsed - age) / tau)
                filtered += (target - filtered) * alpha
                progress = filtered + (target - filtered) * target * target
            } else {
                progress = target
            }
            defer { age = elapsed; sent = progress }
            return delta * (progress - sent)
        }
    }
    private var pulses: [Pulse] = []
    private var curve = ScrollCurve(ScrollProfile())
    private var remainder = SIMD2<Double>.zero
    private var flags: CGEventFlags = []
    private var lastMotion = SIMD2<Double>.zero
    private var lastTime: Double?
    private var lastProfile: ScrollProfile?
    private var panning = false
    private var zoomRemainder = 0.0
    private var timer: Timer?
    private let post: (CGEvent) -> Void
    private let clock: () -> Double

    init(post: @escaping (CGEvent) -> Void = { $0.post(tap: .cgSessionEventTap) },
         clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.post = post
        self.clock = clock
    }

    func reset() {
        timer?.invalidate()
        timer = nil
        pulses.removeAll(keepingCapacity: true)
        remainder = .zero
        lastMotion = .zero
        lastTime = nil
        lastProfile = nil
        panning = false
        zoomRemainder = 0
    }

    func handle(_ event: CGEvent, profile p: ScrollProfile) -> Bool {
        guard event.getIntegerValueField(.eventSourceUserData) != Self.marker else { return false }
        if let previous = lastProfile, previous != p { reset() }
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            if p.pointerEnabled { adjustPointer(event, p) }
            return false
        case .scrollWheel: break
        default: return false
        }
        guard p.enabled,
              event.getIntegerValueField(.scrollWheelEventIsContinuous) == 0,
              event.getIntegerValueField(.scrollWheelEventScrollPhase) == 0,
              event.getIntegerValueField(.scrollWheelEventMomentumPhase) == 0 else {
            reset()
            return false
        }

        var y = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
        var x = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
        guard x != 0 || y != 0 else { return false }
        var outputFlags = event.flags
        let gain: Double
        if y == 0 {
            let side = p.thumb
            if outputFlags.matches(side.gain) {
                outputFlags.subtract(CGEventFlags(rawValue: side.gain))
                gain = bounded(side.multiplier, 0.1...10)
            } else { gain = 1 }
            x *= bounded(p.horizontalGain, 0.2...10)
            if p.smooth, outputFlags.matches(side.zoom) {
                reset()
                return zoom(x * gain * (side.reverseZoom ? -1 : 1))
            }
            if outputFlags.matches(side.vertical) {
                outputFlags.subtract(CGEventFlags(rawValue: side.vertical))
                y = x * (side.reverseVertical ? -1 : 1)
                x = 0
            } else {
                if p.reverseHorizontal { x.negate() }
                switch p.horizontalMode {
                case .scroll: break
                case .vertical: y = x; x = 0
                case .zoom: reset(); return zoom(x * gain)
                case .action: return false // InputRouter dispatches the selected action
                }
            }
        } else {
            gain = modifierGain(&outputFlags, p)
            if p.smooth, outputFlags.matches(p.zoomModifier) {
                reset()
                return zoom(y * gain * (p.reverseZoom ? -1 : 1))
            }
            if outputFlags.matches(p.horizontalModifier) {
                x = (x + y) * (p.reverseShift ? -1 : 1)
                y = 0
                outputFlags.subtract(CGEventFlags(rawValue: p.horizontalModifier))
            } else {
                if p.reverseVertical { y.negate() }
                if p.reverseHorizontal { x.negate() }
            }
            x *= bounded(p.horizontalGain, 0.2...10)
        }
        let motion = SIMD2(x, y)
        let rate = begin(motion, flags: outputFlags, profile: p, pan: false)
        let boost = p.accelerated ? 1 + rate * bounded(p.acceleration, 0...3) : 1
        let scale = bounded(p.speed, 1...30) * gain * boost
        if p.smooth {
            enqueue(motion * (scale * curve.distance))
            return true
        }
        return emit(motion * scale, pixel: false)
    }

    /// A bound pan action supplies signed pixel deltas even when wheel
    /// processing is disabled. Inertial movement drains on the same run loop.
    func pan(deltaX: Double, deltaY: Double, flags: CGEventFlags, profile p: ScrollProfile, inertia: Bool) {
        guard deltaX.isFinite, deltaY.isFinite, deltaX != 0 || deltaY != 0 else { return }
        var outputFlags = flags
        let gain = modifierGain(&outputFlags, p)
        let motion = SIMD2(deltaX, deltaY) * gain
        _ = begin(motion, flags: outputFlags, profile: p, pan: true)
        if p.smooth, outputFlags.matches(p.zoomModifier) {
            zoomRemainder += motion.y * (p.reverseZoom ? -1 : 1)
            if abs(zoomRemainder) >= 40 {
                _ = zoom(zoomRemainder / 40)
                zoomRemainder = zoomRemainder.truncatingRemainder(dividingBy: 40)
            }
        } else if inertia {
            enqueue(motion)
        } else {
            _ = emit(motion, pixel: true)
        }
    }

    private func adjustPointer(_ event: CGEvent, _ p: ScrollProfile) {
        guard event.getIntegerValueField(.mouseEventSubtype) == 0 else { return }
        let dx = event.getDoubleValueField(.mouseEventDeltaX)
        let dy = event.getDoubleValueField(.mouseEventDeltaY)
        guard dx != 0 || dy != 0 else { return }
        let gain = p.pointerGain(dx: dx, dy: dy, flags: event.flags)
        guard gain != 1 else { return }
        let point = event.location
        event.location = CGPoint(x: point.x + dx * (gain - 1), y: point.y + dy * (gain - 1))
        event.setDoubleValueField(.mouseEventDeltaX, value: dx * gain)
        event.setDoubleValueField(.mouseEventDeltaY, value: dy * gain)
    }

    private func modifierGain(_ flags: inout CGEventFlags, _ p: ScrollProfile) -> Double {
        guard flags.matches(p.gainModifier) else { return 1 }
        flags.subtract(CGEventFlags(rawValue: p.gainModifier))
        return bounded(p.modifierGain, 0.1...10)
    }

    private func begin(_ motion: SIMD2<Double>, flags newFlags: CGEventFlags,
                       profile p: ScrollProfile, pan: Bool) -> Double {
        let now = clock()
        if panning != pan || flags != newFlags || lastProfile != p {
            reset()
        }
        // A small diagonal wobble must not cancel the other axis of a pan.
        for axis in 0..<2 where motion[axis] * lastMotion[axis] < 0 {
            for index in pulses.indices { pulses[index].delta[axis] = 0 }
            remainder[axis] = 0
            zoomRemainder = 0
            lastTime = nil
        }
        let elapsed = lastTime.map { now - $0 } ?? 1
        lastTime = now
        if motion.x != 0 { lastMotion.x = motion.x }
        if motion.y != 0 { lastMotion.y = motion.y }
        lastProfile = p
        panning = pan
        flags = newFlags
        curve = ScrollCurve(p)
        return max(0, 1 - max(0, elapsed) / 0.15)
    }

    private func enqueue(_ motion: SIMD2<Double>) {
        guard let now = lastTime else { return }
        // Coalesce a high-rate mouse's samples into at most one pulse per
        // output frame. Cap memory even if a timer is starved.
        if let last = pulses.last, (now - last.start < 1 / 120.0 && last.sent == 0) || pulses.count >= 128 {
            pulses[pulses.count - 1].delta += motion
        } else {
            pulses.append(Pulse(start: now, delta: motion))
        }
        guard timer == nil else { return }
        let timer = Timer(timeInterval: 1 / 120.0, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.tick()
        }
        self.timer = timer
        RunLoop.current.add(timer, forMode: .common)
    }

    func tick() {
        let now = clock()
        guard let lastTime, now - lastTime < curve.duration + 0.25 else { reset(); return }
        var movement = SIMD2<Double>.zero
        for index in pulses.indices {
            movement += pulses[index].advance(to: now, curve: curve)
        }
        pulses.removeAll { $0.sent >= 1 }
        _ = emit(movement, pixel: true)
        if pulses.isEmpty {
            timer?.invalidate()
            timer = nil
        }
    }

    private func emit(_ motion: SIMD2<Double>, pixel: Bool) -> Bool {
        let total = motion + remainder
        let x = bounded(total.x.rounded(.toNearestOrEven), -32767...32767, fallback: 0)
        let y = bounded(total.y.rounded(.toNearestOrEven), -32767...32767, fallback: 0)
        remainder = SIMD2(total.x - total.x.rounded(.toNearestOrEven), total.y - total.y.rounded(.toNearestOrEven))
        guard x != 0 || y != 0 else { return true }
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: pixel ? .pixel : .line,
                                  wheelCount: 2, wheel1: Int32(y), wheel2: Int32(x), wheel3: 0) else { return false }
        send(event, flags: flags)
        return true
    }

    // Use standard application zoom shortcuts. Do not generate private
    // trackpad gestures or modify the user's system accessibility zoom.
    private func zoom(_ steps: Double) -> Bool {
        let code: CGKeyCode = steps > 0 ? 24 : 27
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { return false }
        for _ in 0..<Int(bounded(abs(steps).rounded(), 1...4)) {
            send(down, flags: .maskCommand)
            send(up, flags: .maskCommand)
        }
        return true
    }

    private func send(_ event: CGEvent, flags: CGEventFlags) {
        event.flags = flags
        event.setIntegerValueField(.eventSourceUserData, value: Self.marker)
        post(event)
    }
}

struct MouseScrollSettingsView: View {
    @Binding var profile: ScrollProfile

    var body: some View {
        InputSettingsSection(title: "滚轮", icon: "scroll") {
            SettingsToggleRow(title: "接管物理滚轮", isOn: $profile.enabled)
            Text("保留触控板、带惯性的滚动和连续像素输入。部分鼠标的高分辨率模式也会产生连续输入。")
                .font(.caption).foregroundStyle(.secondary)
            if profile.enabled {
                SettingsToggleRow(title: "平滑滚动", isOn: $profile.smooth)
                SettingsToggleRow(title: "滚动加速", isOn: $profile.accelerated)
                slider(profile.smooth ? "速度（像素 / 基准帧）" : "速度（行 / 格）", $profile.speed, 1...30, step: 1)
                if profile.accelerated {
                    slider("加速强度", $profile.acceleration, 0...3, step: 0.05)
                }
                if profile.smooth {
                    smoothing
                }
            }
        }
        if profile.enabled {
            InputSettingsSection(title: "主滚轮 · 垂直", icon: "arrow.up.arrow.down") {
                SettingsToggleRow(title: "反转垂直滚动", isOn: $profile.reverseVertical)
                SettingsToggleRow(title: "滚轮调整指针下的辅助功能滑块", isOn: $profile.verticalSlider)
                if profile.verticalSlider { SettingsToggleRow(title: "反转滑块调整方向", isOn: $profile.invertSliderY) }
                modifier("切换为水平滚动", $profile.horizontalModifier)
                if profile.horizontalModifier != 0 {
                    SettingsToggleRow(title: "反转修饰键水平滚动", isOn: $profile.reverseShift)
                }
                wheelModifiers(zoom: $profile.zoomModifier, reverse: $profile.reverseZoom,
                               gain: $profile.gainModifier, multiplier: $profile.modifierGain,
                               axis: profile.horizontalModifier)
            }
            InputSettingsSection(title: "横滚轮 · 拇指轮", icon: "arrow.left.arrow.right") {
                SettingsToggleRow(title: "反转水平滚动", isOn: $profile.reverseHorizontal)
                slider("水平速度倍率", $profile.horizontalGain, 0.2...10, step: 0.1)
                Picker("水平滚轮 / 拇指轮", selection: $profile.horizontalMode) {
                    ForEach(ScrollProfile.Horizontal.allCases, id: \.self) { Text($0.rawValue) }
                }
                if profile.horizontalMode == .action {
                    wheelAction("向左", $profile.wheelLeft)
                    wheelAction("向右", $profile.wheelRight)
                }
                SettingsToggleRow(title: "横滚调整辅助功能滑块", isOn: $profile.horizontalSlider)
                if profile.horizontalSlider { SettingsToggleRow(title: "反转横滚调整方向", isOn: $profile.invertSliderX) }
                modifier("切换为垂直滚动", $profile.thumb.vertical)
                if profile.thumb.vertical != 0 {
                    SettingsToggleRow(title: "反转修饰键垂直滚动", isOn: $profile.thumb.reverseVertical)
                }
                wheelModifiers(zoom: $profile.thumb.zoom, reverse: $profile.thumb.reverseZoom,
                               gain: $profile.thumb.gain, multiplier: $profile.thumb.multiplier,
                               axis: profile.thumb.vertical)
            }
        }
        InputSettingsSection(title: "指针", icon: "cursorarrow") {
            SettingsToggleRow(title: "调整指针移动和拖动", isOn: $profile.pointerEnabled)
            Text("在系统移动速度的基础上调整，可能同时影响触控板指针。关闭后立即恢复系统行为。")
                .font(.caption).foregroundStyle(.secondary)
            if profile.pointerEnabled {
                slider("速度倍率", $profile.pointerSpeed, 0.2...4, step: 0.05)
                slider("加速强度", $profile.pointerAcceleration, 0...2, step: 0.05)
                modifier("临时变速", $profile.pointerModifier)
                if profile.pointerModifier != 0 {
                    slider("临时速度倍率", $profile.pointerModifierGain, 0.1...4, step: 0.1)
                }
            }
        }
    }

    private func wheelAction(_ label: String, _ value: Binding<MouseAction>) -> some View {
        Picker(label, selection: value) {
            ForEach(MouseAction.allCases.filter { ![.shortcut,.launch,.openFolder,.pan,.twoFingerScroll,.radialMenu].contains($0) }, id: \.self) {
                Text($0.title)
            }
        }
    }
    @ViewBuilder private var smoothing: some View {
        Stepper("持续时间  \(profile.duration) 帧（\(Int(bounded(Double(profile.duration), 1...60) * 1000 / 60)) 毫秒）",
                value: $profile.duration, in: 1...60)
            .onChange(of: profile.duration) { _, duration in
                if profile.brake > duration { profile.brake = duration }
            }
        Stepper("从第 \(profile.brake) 帧开始减速", value: $profile.brake, in: 1...max(1, profile.duration))
        slider("平滑滤波", $profile.filter, 0...1, step: 0.05)
        Text("基准帧为 1/60 秒。切换平滑和加速时，分别保留四组速度设置。")
            .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private func wheelModifiers(zoom: Binding<UInt64>, reverse: Binding<Bool>,
                                             gain: Binding<UInt64>, multiplier: Binding<Double>, axis: UInt64) -> some View {
        if profile.smooth { modifier("应用缩放", zoom) }
        if profile.smooth && zoom.wrappedValue != 0 {
            SettingsToggleRow(title: "反转缩放方向", isOn: reverse)
            Text("通过 ⌘= 和 ⌘− 调整前台应用的缩放比例。")
                .font(.caption).foregroundStyle(DesignTokens.Aurora.muted)
        }
        modifier("临时变速", gain)
        if gain.wrappedValue != 0 { slider("临时速度倍率", multiplier, 0.1...10, step: 0.1) }
        let active = [axis, profile.smooth ? zoom.wrappedValue : 0, gain.wrappedValue].filter { $0 != 0 }
        if active.indices.contains(where: { i in active.prefix(i).contains { ModifierBits.overlaps($0, active[i]) } }) {
            Text("当前滚轮的修饰键重复，临时变速优先，其次是缩放和切换方向。")
                .font(.caption).foregroundStyle(.orange)
        }
    }

    private func slider(_ label: String, _ value: Binding<Double>,
                        _ range: ClosedRange<Double>, step: Double) -> some View {
        LabeledContent(label) {
            Slider(value: value, in: range, step: step)
                .accessibilityLabel(label)
                .frame(minWidth: 90, idealWidth: 160, maxWidth: 230)
            Text(value.wrappedValue, format: .number.precision(.fractionLength(0...2)))
                .monospacedDigit().frame(width: 48, alignment: .trailing)
        }
    }

    private func modifier(_ label: String, _ value: Binding<UInt64>) -> some View {
        Picker(label, selection: value) {
            Text("关闭").tag(UInt64(0))
            ForEach(ModifierBits.groups, id: \.generic) { group in
                ForEach(group.choices, id: \.1) { label, bits in
                    Text("\(group.symbol) \(group.name) · \(label)").tag(bits)
                }
            }
            Text("Fn").tag(CGEventFlags.maskSecondaryFn.rawValue)
            if value.wrappedValue.nonzeroBitCount > 1 && !ModifierBits.groups.contains(where: { $0.mask & value.wrappedValue == value.wrappedValue }) {
                Text("已导入的组合键").tag(value.wrappedValue)
            }
        }
    }
}
