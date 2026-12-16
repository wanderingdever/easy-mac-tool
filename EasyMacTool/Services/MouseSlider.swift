import AppKit

/// Hover probes and AX actions may block in another process. Never put either
/// on the event thread. A cache miss preserves ordinary scrolling.
nonisolated final class MouseSlider: @unchecked Sendable {
    private let work = DispatchQueue(label: "com.easy.EasyMacTool.slider")
    private let lock = NSLock()
    private var target: AXUIElement?
    private var location = CGPoint.zero
    private var fresh = 0.0
    private var pending = false
    private var epoch: UInt = 0
    private var queued = 0

    func reset() {
        lock.withLock {
            target = nil
            fresh = 0
            epoch &+= 1
        }
    }

    func hover(_ point: CGPoint, time: Double) {
        let ticket: UInt? = lock.withLock {
            guard !pending, time - fresh > 0.08 else { return nil }
            pending = true
            return epoch
        }
        guard let ticket else { return }
        work.async { [weak self] in
            guard let self else { return }
            let system = AXUIElementCreateSystemWide()
            AXUIElementSetMessagingTimeout(system, 0.1)
            var element: AXUIElement?
            var slider: AXUIElement?
            if AXUIElementCopyElementAtPosition(system,Float(point.x),Float(point.y),&element) == .success {
                for _ in 0..<3 {
                    guard let item = element else { break }
                    AXUIElementSetMessagingTimeout(item, 0.1)
                    var value: CFTypeRef?
                    if AXUIElementCopyAttributeValue(item,kAXRoleAttribute as CFString,&value) == .success,
                       value as? String == kAXSliderRole { slider = item; break }
                    guard AXUIElementCopyAttributeValue(item,kAXParentAttribute as CFString,&value) == .success,
                          let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { break }
                    element = unsafeDowncast(value, to: AXUIElement.self)
                }
            }
            lock.withLock {
                pending = false
                guard epoch == ticket else { return }
                location = point
                target = slider
                fresh = time
            }
        }
    }

    func adjust(_ event: CGEvent, time: Double, up: Bool) -> Bool {
        let point = event.location
        let ticket: UInt? = lock.withLock {
            guard target != nil, queued < 4, time - fresh < 1.5,
                  abs(point.x-location.x) < 6, abs(point.y-location.y) < 6 else { return nil }
            queued += 1
            return epoch
        }
        guard let ticket else { hover(point,time: time); return false }
        let y = Int32(clamping:event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
        let x = Int32(clamping:event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
        let flags = event.flags
        work.async { [weak self] in
            guard let self else { return }
            defer { lock.withLock { queued -= 1 } }
            guard let item = lock.withLock({ ticket == epoch ? target : nil }) else { return }
            let action = up ? kAXIncrementAction : kAXDecrementAction
            let result = AXUIElementPerformAction(item, action as CFString)
            if result != .success, let fallback = CGEvent(scrollWheelEvent2Source: nil,units:.line,wheelCount:2,
                                                          wheel1:y,wheel2:x,wheel3:0) {
                fallback.flags = flags
                fallback.setIntegerValueField(.eventSourceUserData,value:HotkeyManager.syntheticMarker)
                fallback.post(tap:.cgSessionEventTap)
            }
        }
        return true
    }
}
