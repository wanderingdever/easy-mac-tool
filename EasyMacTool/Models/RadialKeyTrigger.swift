import CoreGraphics
import Foundation

/// Older settings contain only modifiersRaw. An optional key also supports
/// bare keys, including A (key code zero), without changing those bindings.
nonisolated struct RadialKeyTrigger: Codable, Hashable, Sendable {
    var modifiersRaw: UInt64
    var keyCode: CGKeyCode?

    var isNone: Bool { keyCode == nil && modifiersRaw == 0 }
    var displayString: String {
        if let keyCode { return KeyComboFormatter.format(keyCode: keyCode, modifiers: CGEventFlags(rawValue: modifiersRaw)) }
        return isNone ? "未设置" : ModifierBits.describe(raw: modifiersRaw)
    }
    static let none = RadialKeyTrigger(modifiersRaw: 0)
}

/// Device flags from IOKit's ev_keymap.h, shared by NSEvent and CGEvent.
/// A generic flag without device bits is an existing either-side binding.
nonisolated enum ModifierBits {
    struct Group: Sendable {
        let name: String
        let symbol: String
        let generic: UInt64
        let left: UInt64
        let right: UInt64
        var both: UInt64 { left | right }
        var mask: UInt64 { generic | both }
        var choices: [(String, UInt64)] {
            [("不限左右", generic), ("左", generic | left), ("右", generic | right), ("左右同时", mask)]
        }
    }
    static let leftControl: UInt64 = 0x1, rightControl: UInt64 = 0x2000
    static let leftShift: UInt64 = 0x2, rightShift: UInt64 = 0x4
    static let leftCommand: UInt64 = 0x8, rightCommand: UInt64 = 0x10
    static let leftAlternate: UInt64 = 0x20, rightAlternate: UInt64 = 0x40
    static let groups = [
        Group(name: "Control", symbol: "⌃", generic: CGEventFlags.maskControl.rawValue, left: leftControl, right: rightControl),
        Group(name: "Option", symbol: "⌥", generic: CGEventFlags.maskAlternate.rawValue, left: leftAlternate, right: rightAlternate),
        Group(name: "Shift", symbol: "⇧", generic: CGEventFlags.maskShift.rawValue, left: leftShift, right: rightShift),
        Group(name: "Command", symbol: "⌘", generic: CGEventFlags.maskCommand.rawValue, left: leftCommand, right: rightCommand)
    ]
    static let genericMask = groups.reduce(UInt64(0)) { $0 | $1.generic }
    static let deviceMask = groups.reduce(UInt64(0)) { $0 | $1.mask }
    static let fn = CGEventFlags.maskSecondaryFn.rawValue
    static let nonShiftMask = groups.filter { $0.generic != CGEventFlags.maskShift.rawValue }.reduce(UInt64(0)) { $0 | $1.mask }

    static func matches(_ required: UInt64, _ actual: UInt64, includeFn: Bool = false) -> Bool {
        let mask = genericMask | (includeFn ? fn : 0)
        guard (required ^ actual) & mask == 0 else { return false }
        if required & (deviceMask & ~genericMask) == 0 { return true }
        return groups.allSatisfy { group in
            required & group.both == 0 || (required ^ actual) & group.both == 0
        }
    }

    /// Used for conflict checks. A generic Control overlaps either specific
    /// Control, but a left-only and a right-only shortcut can coexist.
    static func overlaps(_ a: UInt64, _ b: UInt64) -> Bool {
        guard (a ^ b) & (genericMask | fn) == 0 else { return false }
        return groups.allSatisfy { group in
            a & group.both == 0 || b & group.both == 0 || (a ^ b) & group.both == 0
        }
    }

    static func describe(raw: UInt64, full: Bool = false) -> String {
        var labels = [String]()
        for group in groups where raw & group.mask != 0 {
            let side = raw & group.both
            let prefix = side == group.left ? "左" : side == group.right ? "右" : side == group.both ? "左右" : ""
            labels.append(prefix + (full ? group.name : group.symbol))
        }
        if raw & fn != 0 { labels.append("fn") }
        return labels.joined(separator: full ? " + " : "")
    }
}

nonisolated extension CGEventFlags {
    func matchesShortcut(_ flags: CGEventFlags) -> Bool {
        ModifierBits.matches(rawValue, flags.rawValue)
    }
}
