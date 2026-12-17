import AppKit

/// The input router owns one press. Only its position sample crosses threads.
nonisolated final class RadialDrag: @unchecked Sendable {
    let origin: CGPoint
    let rule: MouseRule
    private let lock = NSLock()
    private var latest: CGPoint?

    init(origin: CGPoint, rule: MouseRule = .radialMenu()) {
        self.origin = origin
        self.rule = rule
    }

    func move(to point: CGPoint) {
        lock.withLock { latest = point }
    }

    var location: CGPoint? { lock.withLock { latest } }
}

nonisolated enum RadialInput: Sendable {
    case began(Int), show(Int, RadialDrag), release(CGPoint), click, cancel
    case keyboardShow, keyboardRelease
}

/// Driven by the same timer and up/cancel edges as other mouse bindings.
/// Use the monotonic clock for live holds, and OS timestamps for buffered pairs.
nonisolated struct RadialPress {
    let button: Int
    let drag: RadialDrag
    let start: UInt64
    let threshold: UInt64
    private(set) var presented = false
    // The same physical press can arrive on either input queue first.
    var hasWheelHID = false
    var wheelUp: (time: UInt64, location: CGPoint, flags: CGEventFlags)?

    init(rule: MouseRule, origin: CGPoint, start: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        button = rule.button
        drag = RadialDrag(origin: origin, rule: rule)
        self.start = start
        threshold = UInt64(rule.radialDelay) * 1_000_000
    }

    mutating func advance(now: UInt64 = DispatchTime.now().uptimeNanoseconds,
                          down: UInt64 = 0, up: UInt64 = 0) -> Bool {
        guard !presented, now >= start else { return false }
        let elapsed = down > 0 && up > down && up - down < 60_000_000_000 ? up - down : now - start
        guard elapsed >= threshold else { return false }
        presented = true
        return true
    }
}
