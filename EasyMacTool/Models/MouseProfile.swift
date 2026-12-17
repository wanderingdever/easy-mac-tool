import AppKit

nonisolated enum MouseTrigger: String, Codable, CaseIterable, Sendable {
    case click = "单击", hold = "长按", up = "上滑", down = "下滑", left = "左滑", right = "右滑"
    case wheelUp = "按住上滚", wheelDown = "按住下滚", key = "键盘"
    var isDirection: Bool { [.up,.down,.left,.right].contains(self) }
}

nonisolated struct MouseRule: Identifiable, Codable, Equatable, Sendable {
    static let mask = CGEventFlags(rawValue: ModifierBits.deviceMask | ModifierBits.fn)
    var id = UUID()
    var button = 3
    var chord: Int?
    var modifiers: UInt64 = 0
    var trigger: MouseTrigger = .click
    var source: UInt16 = 0
    var action: MouseAction = .back
    var key: UInt16 = 48
    var flags = CGEventFlags.maskAlternate.rawValue
    var app = ""
    var repeating = false
    var focus = false
    var enabled = true
    var bidirectional = false
    var radialDelayMS: Int?
    var radialDelay: Int { trigger == .click ? 0 : min(1500, max(100, radialDelayMS ?? 180)) }

    static func controlMiddleMenu(side: UInt64 = 0) -> Self {
        MouseRule(button: 2, modifiers: CGEventFlags.maskControl.rawValue | side, trigger: .click, action: .radialMenu)
    }

    static func radialMenu() -> Self {
        MouseRule(button: 2, trigger: .hold, action: .radialMenu)
    }

    // Keep the native shortcut in the existing JSON format so backups and
    // older builds can still open all rules.
    var switchesApplications: Bool {
        action == .shortcut && key == 48 && flags == CGEventFlags.maskCommand.rawValue
    }

    mutating func useSystemAppSwitcher() {
        action = .shortcut
        key = 48
        flags = CGEventFlags.maskCommand.rawValue
        repeating = false
        bidirectional = false
    }

    var isPan: Bool { action == .pan || action == .twoFingerScroll }
    func overlaps(_ other: Self) -> Bool {
        guard ModifierBits.overlaps(modifiers, other.modifiers) else { return false }
        if trigger == .key || other.trigger == .key {
            return trigger == other.trigger && source == other.source
        }
        guard button == other.button && chord == other.chord else { return false }
        if isPan || other.isPan { return true }
        // Only a delayed menu leaves room for a separate short click.
        if action == .radialMenu || other.action == .radialMenu {
            let (menu, peer) = action == .radialMenu ? (self, other) : (other, self)
            return !(menu.trigger == .hold && peer.trigger == .click && peer.action != .radialMenu)
        }
        return trigger == other.trigger
    }
    var valid: Bool {
        if let chord, chord == button || !(0...31).contains(chord) { return false }
        if action == .radialMenu {
            return (trigger == .click || trigger == .hold) && (1...31).contains(button)
        }
        if action == .launch && app.trimmingCharacters(in: .whitespaces).isEmpty { return false }
        if action == .shortcut && key > 127 { return false }
        if trigger == .key { return source <= 127 && !isPan }
        if isPan && trigger != .click { return false }
        if !(0...31).contains(button) { return false }
        if button == 0 && chord == nil && ![.wheelUp,.wheelDown].contains(trigger) { return false }
        return true
    }
}

nonisolated struct InputProfile: Codable, Equatable, Sendable, Identifiable {
    var id = UUID()
    var bundle = ""
    var disabled = false
    var inheritButtons = true
    var inheritKeys = true
    var inheritScroll = true
    var rules: [MouseRule] = []
    var scroll = ScrollProfile()
    var focusLeft = false
    var focusRight = false
    var focusWheel = false
    var resolvedRules: [MouseRule] {
        var result = rules.filter { $0.enabled && $0.valid }
        for rule in result where rule.bidirectional && rule.trigger == .key &&
            rule.action == .shortcut && rule.modifiers == 0 && rule.flags == 0 {
            var reverse = rule
            reverse.source = rule.key
            reverse.key = rule.source
            if !result.contains(where: { $0.overlaps(reverse) }) { result.append(reverse) }
        }
        return result
    }
}

nonisolated struct MouseConfiguration: Codable, Equatable, Sendable {
    var version = 1
    var enabled = false
    var global = InputProfile()
    var exceptions: [InputProfile] = []
    var distance = 28.0
    var delay = 0.5
    var interval = 0.1
    var lockCursor = true
    var inertia = true
    var invertPan = false

    var hasThumbRules: Bool {
        ([global] + exceptions).contains { profile in
            !profile.disabled && profile.rules.contains {
                $0.enabled && $0.valid && $0.trigger != .key && ($0.button == 5 || $0.chord == 5)
            }
        }
    }

    func resolve(_ bundle: String) -> InputProfile {
        var p = exceptions.first { !$0.bundle.isEmpty && $0.bundle == bundle } ?? global
        if p.id != global.id {
            if p.inheritScroll { p.scroll = global.scroll }
            p.rules += global.rules.filter { base in
                (base.trigger == .key ? p.inheritKeys : p.inheritButtons) &&
                    !p.rules.contains(where: { $0.overlaps(base) })
            }
        }
        p.rules = p.resolvedRules
        return p
    }

    mutating func migrateRadialMenu(enabled: Bool) {
        let rule = MouseRule.radialMenu()
        guard enabled, global.rules.count < 512,
              !global.rules.contains(where: { $0.overlaps(rule) }) else { return }
        global.rules.insert(rule, at: 0)
    }

    // Only the old unmodified global thumb swipe used the same action for
    // window selection and app switching. Leave imports and explicit edits alone.
    mutating func migrateThumbSwipe() -> Bool {
        guard let index = global.rules.firstIndex(where: {
            $0.button == 5 && $0.trigger == .right && $0.action == .switcher &&
                $0.chord == nil && $0.modifiers == 0 && $0.enabled
        }) else { return false }
        global.rules[index].useSystemAppSwitcher()
        return true
    }

    static func decode(_ data: Data) throws -> Self {
        let value = try JSONDecoder().decode(Self.self, from: data)
        let profiles = [value.global] + value.exceptions
        guard value.version == 1, (4...160).contains(value.distance),
              (0.15...2).contains(value.delay), (0.04...1).contains(value.interval),
              profiles.count < 512, Set(profiles.map(\.id)).count == profiles.count,
              profiles.allSatisfy({ $0.rules.count <= 512 && Set($0.rules.map(\.id)).count == $0.rules.count }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }
}
