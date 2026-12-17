import SwiftUI
import UniformTypeIdentifiers

struct InputSettingsSection<Content: View>: View {
    let title: String
    let icon: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: title, systemImage: icon)
            SettingsCard(spacing: DesignTokens.Settings.sectionBodyGap) {
                content
            }
            .labeledContentStyle(InputValueStyle())
            .toggleStyle(.switch)
            .tint(DesignTokens.Aurora.controlOn)
            .controlSize(.small)
        }
    }
}

private struct InputValueStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer(minLength: 8)
            configuration.content.foregroundStyle(.secondary)
        }
    }
}

extension MouseRule {
    static func buttonName(_ number: Int, devices: [MouseHardware] = []) -> String {
        let names = ["左键", "右键", "中键 · 滚轮下压", "后退侧键", "前进侧键", "拇指键"]
        if names.indices.contains(number) { return "\(names[number]) (\(number))" }
        let assignments = devices.compactMap { device -> String? in
            guard let cid = device.assignments.first(where: { $0.value == number })?.key else { return nil }
            return "\(device.name) · \(String(format: "CID %04X", cid))"
        }
        let name = "扩展键 \(number)"
        return assignments.isEmpty ? name : name + " · " + assignments.joined(separator: "、")
    }

    var label: String {
        if trigger == .key { return KeyComboFormatter.format(keyCode: source, modifiers: CGEventFlags(rawValue: modifiers)) }
        var inputs = [String]()
        if modifiers != 0 { inputs.append(ModifierBits.describe(raw: modifiers, full: true)) }
        if let chord { inputs.append(Self.buttonName(chord)) }
        inputs.append(Self.buttonName(button))
        let method = action == .radialMenu && trigger == .click ? "按下即呼出" : trigger.rawValue
        return inputs.joined(separator: " + ") + " · " + method
    }
    var targetTitle: String {
        if action == .radialMenu && trigger == .hold { return "径向菜单 · \(radialDelay) ms" }
        if switchesApplications { return "切换应用（系统 ⌘Tab）" }
        if action == .shortcut { return KeyComboFormatter.format(keyCode: key, modifiers: CGEventFlags(rawValue: flags)) }
        if action == .launch { return app }
        return action.title
    }
}

struct MouseSettingsView: View {
    enum Page: String, CaseIterable {
        case buttons = "按键与手势", scroll = "滚动与指针", keyboard = "键盘", devices = "设备", apps = "应用", data = "诊断与备份"
    }
    @ObservedObject private var center = MouseCenter.shared
    @ObservedObject private var manager = DeviceManager.shared
    @State private var page: Page = .buttons
    @State private var selected: UUID?
    @State private var editing: MouseRule?
    @State private var confirmImport: MouseConfiguration?

    private var profile: Binding<InputProfile> {
        Binding(get: {
            center.config.exceptions.first(where: { $0.id == selected }) ?? center.config.global
        }, set: { value in
            if let i = center.config.exceptions.firstIndex(where: { $0.id == value.id }) {
                center.config.exceptions[i] = value
            } else if center.config.global.id == value.id { center.config.global = value }
        })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Settings.contentSpacing) {
                InputSettingsSection(title: "通用", icon: "gear") {
                    SettingsToggleRow(title: "启用鼠标与键盘",
                        description: center.config.enabled ? center.status : "暂停自定义映射和滚动增强，保留已保存的规则。",
                        isOn: $center.config.enabled)
                    if center.config.enabled && !center.conflicts.isEmpty {
                        Label("同时运行的输入工具可能影响映射 · \(center.conflicts)", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    if !center.message.isEmpty {
                        HStack {
                            Text(center.message).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("关闭提示", systemImage: "xmark") { center.message = "" }
                                .labelStyle(.iconOnly).buttonStyle(.plain)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 12) {
                    Picker("设置类别", selection: $page) {
                        ForEach(Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: .infinity)
                    if page != .data && page != .devices {
                        HStack {
                            Text("应用范围").foregroundStyle(.secondary)
                            Spacer()
                            Picker("应用范围", selection: $selected) {
                                Text("全局配置").tag(nil as UUID?)
                                ForEach(center.config.exceptions) { Text($0.bundle).tag(Optional($0.id)) }
                            }.labelsHidden().fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: 260, alignment: .trailing).controlSize(.small)
                        }
                    }
                }
                pages
            }
            .padding(DesignTokens.Settings.contentPadding)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .background(DesignTokens.Aurora.pageBackground)
        .sheet(item: $editing) { rule in
            MouseRuleEditor(rule: rule, keyboard: rule.trigger == .key, existing: profile.wrappedValue.rules) { new in
                var p = profile.wrappedValue
                if let i = p.rules.firstIndex(where: { $0.id == new.id }) { p.rules[i] = new }
                else { p.rules.append(new) }
                profile.wrappedValue = p
            }
        }
        .alert("替换鼠标与键盘配置？", isPresented: Binding(get: { confirmImport != nil }, set: { if !$0 { confirmImport = nil } })) {
            Button("取消", role: .cancel) {}
            Button("导入") {
                if var item = confirmImport {
                    item.enabled = false
                    selected = nil
                    center.replace(item)
                }
            }
        } message: { Text("将备份当前配置，导入后保持暂停。请核对按键和动作后再启用。") }
    }

    @ViewBuilder private var pages: some View {
        switch page {
        case .buttons:
            bindings(false)
            gestures
        case .scroll:
            if selected != nil {
                SettingsCard {
                    SettingsToggleRow(title: "使用全局滚动和指针配置", isOn: profile.inheritScroll)
                }
            }
            if selected == nil || !profile.wrappedValue.inheritScroll {
                MouseScrollSettingsView(profile: profile.scroll)
            }
        case .keyboard:
            bindings(true)
            PhysicalKeyboardSettingsView()
        case .devices:
            MouseDeviceSettingsView()
            ReceiverPairingView()
        case .apps: apps
        case .data: diagnostics
        }
    }

    @ViewBuilder private func bindings(_ keyboard: Bool) -> some View {
        let rules = profile.wrappedValue.rules.filter { ($0.trigger == .key) == keyboard }
        InputSettingsSection(title: keyboard ? "键盘快捷键" : "自定义映射", icon: keyboard ? "keyboard" : "computermouse") {
            if selected != nil {
                SettingsToggleRow(title: "继承未覆盖的全局映射", isOn: keyboard ? profile.inheritKeys : profile.inheritButtons)
                SettingsRowDivider()
            }
            if rules.isEmpty {
                Text(keyboard ? "添加快捷键，将按键替换为其他按键或动作。" : "选择鼠标按键，为单击、长按或滑动指定动作。")
                    .foregroundStyle(.secondary)
            }
            ForEach(rules) { rule in
                mappingRow(rule)
                SettingsRowDivider()
            }
            HStack {
                Button(keyboard ? "添加键盘映射" : "添加按键或手势", systemImage: "plus") {
                    editing = keyboard ? MouseRule(trigger: .key, source: UInt16.max, action: .shortcut) : MouseRule()
                }
                if !keyboard {
                    Menu("径向菜单", systemImage: "circle.grid.cross") {
                        ForEach([ModifierBits.leftControl, ModifierBits.rightControl, 0], id: \.self) { side in
                            let preset = MouseRule.controlMiddleMenu(side: side)
                            Button(preset.label) { editing = preset }
                                .disabled(rules.contains { $0.overlaps(preset) })
                        }
                        Button("中键 · 长按呼出") { editing = .radialMenu() }
                            .disabled(rules.contains { $0.overlaps(.radialMenu()) })
                    }.fixedSize()
                }
                Spacer()
                if !keyboard, center.config.enabled, let b = center.stats.lastButton {
                    Text("最近按下 · \(MouseRule.buttonName(b, devices: manager.devices))").font(.caption).foregroundStyle(.secondary)
                }
            }
            if keyboard {
                Text("按物理键码匹配。双向替换仅适用于两个无修饰键的普通按键。已有全局快捷键优先。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if rules.contains(where: { $0.enabled && $0.action == .radialMenu }) {
                Text("移动选择布局，松开应用。长按模式保留短按功能，按下即呼出模式无需等待。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func mappingRow(_ rule: MouseRule) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Text(rule.label).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                Image(systemName: "arrow.right").foregroundStyle(DesignTokens.Aurora.tint).accessibilityHidden(true)
                Text(rule.targetTitle).foregroundStyle(.secondary).lineLimit(2).help(rule.targetTitle)
            }.opacity(rule.enabled ? 1 : 0.45)
            Spacer(minLength: 4)
            Button("编辑") { editing = rule }
            Button("删除", systemImage: "trash", role: .destructive) {
                profile.wrappedValue.rules.removeAll { $0.id == rule.id }
            }.labelStyle(.iconOnly).help("删除映射")
        }
        .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
    }

    private var gestures: some View {
        InputSettingsSection(title: "全局手势", icon: "hand.draw") {
            LabeledContent("触发距离") {
                Stepper("\(Int(center.config.distance)) 点", value: $center.config.distance, in: 4...160, step: 2)
            }
            LabeledContent("普通长按等待") {
                Stepper("\(Int((center.config.delay*1000).rounded())) ms", value: $center.config.delay, in: 0.15...2, step: 0.05)
            }
            LabeledContent("连发间隔") {
                Stepper("\(Int((center.config.interval*1000).rounded())) ms", value: $center.config.interval, in: 0.04...1, step: 0.01)
            }
            SettingsRowDivider()
            SettingsToggleRow(title: "滑动手势期间固定指针", isOn: $center.config.lockCursor)
            SettingsToggleRow(title: "拖动平移时保留惯性", isOn: $center.config.inertia)
            SettingsToggleRow(title: "反转拖动平移方向", isOn: $center.config.invertPan)
        }
    }

    private var apps: some View {
        InputSettingsSection(title: "按应用配置", icon: "rectangle.stack") {
            Button("添加应用…") {
                let dialog = NSOpenPanel()
                dialog.allowedContentTypes = [.applicationBundle]
                dialog.directoryURL = URL(fileURLWithPath: "/Applications")
                guard dialog.runModal() == .OK, let url = dialog.url, let id = Bundle(url: url)?.bundleIdentifier else { return }
                if let match = center.config.exceptions.first(where: { $0.bundle == id }) { selected = match.id; return }
                var item = InputProfile(bundle: id)
                item.scroll = center.config.global.scroll
                center.config.exceptions.append(item)
                selected = item.id
            }
            if let selected {
                SettingsToggleRow(title: "在此应用暂停增强", isOn: profile.disabled)
                Button("删除此应用配置", role: .destructive) {
                    self.selected = nil
                    center.config.exceptions.removeAll { $0.id == selected }
                }
            }
            Text("按前台应用匹配。选择配置后，可在其他页面分别编辑按键、键盘和滚动规则。").font(.caption).foregroundStyle(.secondary)
            SettingsToggleRow(title: "左键点击时激活指针下的应用", isOn: profile.focusLeft)
            SettingsToggleRow(title: "右键点击时激活指针下的应用", isOn: profile.focusRight)
            SettingsToggleRow(title: "滚动时激活指针下的应用", isOn: profile.focusWheel)
        }
    }

    private var diagnostics: some View {
        Group {
            InputSettingsSection(title: "配置管理", icon: "externaldrive") {
                HStack {
                    Button("导入 JSON…") { transfer(false) }
                    Button("导出 JSON…") { transfer(true) }
                    Button("恢复上一份配置") { selected = nil; center.restore() }.disabled(!center.canRestore)
                }
            }
            InputSettingsSection(title: "运行诊断", icon: "waveform.path.ecg") {
                LabeledContent("输入监听", value: center.status)
                LabeledContent("最近匹配的鼠标动作", value: center.lastMouseAction)
                LabeledContent("中键按下 · 罗技硬件 / macOS", value: "\(center.stats.wheelHID) / \(center.stats.wheelQuartz)")
                Text("按下滚轮本身查看计数。滚动和切换滚轮模式不会计入。")
                    .font(.caption).foregroundStyle(.secondary)
                Text(manager.summary).font(.caption)
                LabeledContent("前台应用", value: center.foreground)
                LabeledContent("指针移动事件速率", value: "\(center.eventRate) 次 / 秒")
                LabeledContent("鼠标事件 / 动作匹配", value: "\(center.stats.events) / \(center.stats.matches)")
                LabeledContent("系统暂停 / 主动重建", value: "\(center.stats.timeouts) / \(center.recoveryCount)")
                LabeledContent("鼠标处理峰值", value: String(format: "%.3f ms",center.stats.peak))
                Button("重建监听并重新连接设备") { center.rebuild() }.disabled(!center.config.enabled)
                Text("只统计事件数量和处理耗时，不保存键入内容。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private func transfer(_ export: Bool) {
        do {
            if export {
                let panel = NSSavePanel()
                panel.nameFieldStringValue = "EasyMacTool-Input.json"
                guard panel.runModal() == .OK, let url = panel.url else { return }
                try JSONEncoder().encode(center.config).write(to: url, options: .atomic)
            } else {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.json]
                guard panel.runModal() == .OK, let url = panel.url else { return }
                confirmImport = try MouseConfiguration.decode(Data(contentsOf: url))
            }
        } catch { center.message = error.localizedDescription }
    }
}

struct MouseRuleEditor: View {
    @ObservedObject private var manager = DeviceManager.shared
    @State private var showExtended = false
    @State var rule: MouseRule
    let keyboard: Bool
    let existing: [MouseRule]
    let save: (MouseRule) -> Void
    @State private var recording = false
    @Environment(\.dismiss) private var dismiss

    private var conflict: String? {
        if rule.chord == rule.button { return "组合鼠标键不能与主按键相同。" }
        if rule.action == .radialMenu && rule.button == 0 {
            return "请选择左键以外的鼠标按键呼出径向菜单。"
        }
        if !rule.valid { return "请检查按键、触发方式和动作。左键单独使用时只允许按住滚动。" }
        if keyboard, let reason = AppSettings.shared.shortcutConflictMessage(keyCode: rule.source, modifiers: CGEventFlags(rawValue: rule.modifiers)) { return reason }
        if existing.contains(where: { $0.id != rule.id && $0.overlaps(rule) }) { return "触发条件重复，或与径向菜单、平移手势冲突。" }
        return nil
    }
    private func recorder(_ source: Bool) -> some View {
        KeyRecorderView(shortcut: Binding(get: {
            CaptureShortcut(keyCode: source ? rule.source : rule.key, modifiers: CGEventFlags(rawValue: source ? rule.modifiers : rule.flags))
        }, set: { v in
            if source { rule.source = v.keyCode; rule.modifiers = v.modifiersRaw }
            else { rule.key = v.keyCode; rule.flags = v.modifiersRaw }
        }), isGlobalRecording: $recording, allowsBareKey: true)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Settings.contentSpacing) {
                    InputSettingsSection(title: "触发条件", icon: "cursorarrow.click") {
                        SettingsToggleRow(title: "启用这条规则", isOn: $rule.enabled)
                        if keyboard {
                            LabeledContent("按下") { recorder(true) }
                        } else {
                            mouseConditions
                        }
                    }
                    InputSettingsSection(title: "执行动作", icon: "bolt") {
                        Picker("动作", selection: $rule.action) {
                            ForEach(MouseAction.allCases.filter { !keyboard || ![.pan, .twoFingerScroll, .radialMenu].contains($0) }, id:\.self) { action in Text(action.title).tag(action) }
                        }
                        .onChange(of: rule.action) { _, action in
                            if action == .radialMenu {
                                if rule.trigger != .hold { rule.trigger = .click }
                                rule.repeating = false
                                rule.focus = false
                            }
                        }
                        if rule.action == .radialMenu {
                            if rule.trigger == .hold {
                                LabeledContent("呼出延迟") {
                                    Stepper("\(rule.radialDelay) ms", value: Binding(
                                        get: { rule.radialDelay }, set: { rule.radialDelayMS = $0 }
                                    ), in: 100...1500, step: 10)
                                }
                            }
                            Text(rule.trigger == .click && rule.modifiers != 0
                                ? "先按住修饰键，再按鼠标键立即呼出。可拖动后松开鼠标确认，也可点一下鼠标、移动选择后松开修饰键确认。"
                                : "移动选择布局后松开鼠标键。未移动直接松开会关闭菜单。")
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                        if rule.action == .shortcut || rule.action == .switcher {
                            if !rule.switchesApplications {
                                Button("改用 macOS 切换应用（⌘Tab）") { rule.useSystemAppSwitcher() }
                            } else {
                                Text("触发一次系统 ⌘Tab，切换到上一个应用。")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        if rule.action == .shortcut {
                            LabeledContent("发送") { recorder(false) }
                            if keyboard && rule.modifiers == 0 && rule.flags == 0 {
                                SettingsToggleRow(title: "双向替换", isOn: $rule.bidirectional)
                            }
                        }
                        if rule.action == .launch {
                            TextField("应用名称或标识符",text: $rule.app)
                        }
                        if rule.action != .radialMenu && (rule.trigger == .hold || rule.trigger.isDirection || keyboard) {
                            SettingsToggleRow(title: "允许连发", isOn: $rule.repeating)
                        }
                        if !keyboard && rule.action != .radialMenu { SettingsToggleRow(title: "执行前激活指针下的应用", isOn: $rule.focus) }
                    }
                }.padding(DesignTokens.Settings.contentPadding)
            }.background(DesignTokens.Aurora.pageBackground)
            if let conflict { Text(conflict).font(.caption).foregroundStyle(.orange) }
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("保存") { save(rule); dismiss() }.keyboardShortcut(.defaultAction).disabled(conflict != nil || recording)
            }.padding().background(DesignTokens.Aurora.pageBackground)
        }.frame(width: 560, height: 610)
    }

    private var visibleButtons: [Int] {
        let assigned = Set(manager.devices.flatMap { $0.assignments.values })
        return (0...31).filter { $0 <= 5 || showExtended || assigned.contains($0) || $0 == rule.button || $0 == rule.chord }
    }

    @ViewBuilder private var mouseConditions: some View {
        Picker("鼠标按键", selection: $rule.button) {
            ForEach(visibleButtons, id: \.self) { i in
                Text(MouseRule.buttonName(i, devices: manager.devices)).tag(i)
            }
        }
        Picker("触发方式", selection: $rule.trigger) {
            if rule.action == .radialMenu {
                Text("按下即呼出").tag(MouseTrigger.click)
                Text("长按呼出").tag(MouseTrigger.hold)
            } else {
                ForEach(MouseTrigger.allCases.filter { $0 != .key }, id: \.self) { Text($0.rawValue).tag($0) }
            }
        }
        Picker("先按住的鼠标键", selection: $rule.chord) {
            Text("无").tag(nil as Int?)
            ForEach(visibleButtons, id: \.self) { i in
                Text(MouseRule.buttonName(i, devices: manager.devices)).tag(Optional(i)).disabled(i == rule.button)
            }
        }
        VStack(alignment: .leading, spacing: 6) {
            Text("键盘修饰键")
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 6) {
                ForEach(ModifierBits.groups, id: \.generic) { group in
                    Picker("\(group.symbol) \(group.name)", selection: Binding(
                        get: { rule.modifiers & group.mask },
                        set: { rule.modifiers = (rule.modifiers & ~group.mask) | $0 }
                    )) {
                        Text("无").tag(UInt64(0))
                        ForEach(group.choices, id: \.1) { label, bits in
                            Text(label).tag(bits)
                        }
                    }
                }
                Toggle("fn", isOn: Binding(get: { rule.modifiers & ModifierBits.fn != 0 }, set: {
                    if $0 { rule.modifiers |= ModifierBits.fn } else { rule.modifiers &= ~ModifierBits.fn }
                })).toggleStyle(.checkbox)
            }
            Text("先按住选中的鼠标键和修饰键，再按主按键。多选时需同时按住。")
                .font(.caption).foregroundStyle(.secondary)
        }
        DisclosureGroup("扩展键 6–31", isExpanded: $showExtended) {
            Text("这些编号用于额外鼠标键或自定义分配。展开后可在上方选择。罗技设备可在「设备 → 可编程按键」分配，具体按键因设备而异。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
