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

    // A system-wide AX hit test calls SwiftUI synchronously on the caller's
    // queue for our own windows. Resolve the front surface first, then scope
    // the AX request to a different process. Never look through our overlays.
    static func externalOwner(at point: CGPoint, in windows: [[String: Any]], ownPID: pid_t) -> pid_t? {
        for window in windows {
            guard let raw = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw), bounds.contains(point),
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }
            guard let pid = (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid > 0, pid != ownPID else { return nil }
            // The Dock can own a display-sized transparent tracking window
            // above all ordinary apps. Ignore that surface, not the Dock bar.
            if (window[kCGWindowLayer as String] as? NSNumber)?.int32Value == CGWindowLevelForKey(.dockWindow) {
                var display = CGDirectDisplayID()
                var count: UInt32 = 0
                if CGGetDisplaysWithPoint(point, 1, &display, &count) == .success,
                   count == 1, bounds.contains(CGDisplayBounds(display)) { continue }
            }
            return pid
        }
        return nil
    }

    private static func probe(_ point: CGPoint) -> AXUIElement? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                      kCGNullWindowID) as? [[String: Any]],
              let pid = externalOwner(at: point, in: windows, ownPID: getpid()) else { return nil }
        let application = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(application, 0.1)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &element) == .success
        else { return nil }
        for _ in 0..<3 {
            var owner: pid_t = 0
            guard let item = element, AXUIElementGetPid(item, &owner) == .success, owner == pid else { return nil }
            AXUIElementSetMessagingTimeout(item, 0.1)
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(item, kAXRoleAttribute as CFString, &value) == .success,
               value as? String == kAXSliderRole { return item }
            guard AXUIElementCopyAttributeValue(item, kAXParentAttribute as CFString, &value) == .success,
                  let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            element = unsafeDowncast(value, to: AXUIElement.self)
        }
        return nil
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
            let slider = Self.probe(point)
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
