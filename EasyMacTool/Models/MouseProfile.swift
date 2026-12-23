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
    // Missing in legacy profiles. Mouse bindings never inherit keyboard release settings.
    var panelRelease: ShortcutConfig.ReleaseBehavior?
    var panelBehavior: ShortcutConfig.ReleaseBehavior {
        get { panelRelease ?? .hold }
        set { panelRelease = newValue }
    }

    var panelTitle: String { panelBehavior == .hold ? "窗口面板 · 保持打开" : "窗口面板 · 聚焦" }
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
        if action == .openFolder && (!app.hasPrefix("/") || app.contains("\0")) { return false }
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
        let decoder = JSONDecoder()
        if let value = try? decoder.decode(Self.self, from: data), value.isValid {
            return value.migratingScroll()
        }
        // 旧版本存下的配置可能缺少后来新增的字段，直接解码会整份失败。
        // 以当前默认结构为模板补齐缺失键（用户已存的值始终优先），再按同样
        // 的规则校验，保证升级不会把原本能用的配置丢掉。
        let stored = try JSONSerialization.jsonObject(with: data)
        guard let root = stored as? [String: Any], root["version"] as? Int == 1,
              root["global"] is [String: Any] else { throw CocoaError(.fileReadCorruptFile) }
        let payload = try JSONSerialization.data(withJSONObject: Self.merged(Self.shape, stored))
        let value = try decoder.decode(Self.self, from: payload)
        guard value.isValid else { throw CocoaError(.fileReadCorruptFile) }
        return value.migratingScroll()
    }

    private func migratingScroll() -> Self {
        var value = self
        value.global.scroll.migrateSideKeys()
        for index in value.exceptions.indices { value.exceptions[index].scroll.migrateSideKeys() }
        return value
    }

    private var isValid: Bool {
        let profiles = [global] + exceptions
        return version == 1 && (4...160).contains(distance)
            && (0.15...2).contains(delay) && (0.04...1).contains(interval)
            && profiles.count < 512 && Set(profiles.map(\.id)).count == profiles.count
            && profiles.allSatisfy { $0.rules.count <= 512 && Set($0.rules.map(\.id)).count == $0.rules.count }
    }

    /// 补齐缺失字段用的模板：每个结构至少放一个元素，这样旧数组里的元素
    /// 也能按同样形状继承新增字段。
    private static var shape: Any {
        var value = Self()
        value.global.rules = [MouseRule()]
        value.exceptions = [value.global]
        return (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(value))) ?? [:]
    }

    /// base 提供默认值，overlay 提供用户数据；对象递归合并，数组按首元素作模板。
    private static func merged(_ base: Any, _ overlay: Any) -> Any {
        if let base = base as? [String: Any], let overlay = overlay as? [String: Any] {
            var result = base
            if base["id"] != nil { result["id"] = UUID().uuidString }
            // Template elements describe a shape only. They must never turn
            // into extra exceptions or button mappings in a partial profile.
            for key in ["exceptions", "rules"] where base[key] != nil && overlay[key] == nil { result[key] = [] }
            if overlay["sideKeys"] == nil { result.removeValue(forKey: "sideKeys") }
            for (key, value) in overlay { result[key] = merged(result[key] ?? value, value) }
            return result
        }
        if let base = base as? [Any], let overlay = overlay as? [Any], let template = base.first {
            return overlay.map { merged(template, $0) }
        }
        return overlay
    }
}
