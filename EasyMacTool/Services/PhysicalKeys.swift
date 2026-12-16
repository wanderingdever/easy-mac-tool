import Combine
import CryptoKit
import Foundation
import IOKit.hidsystem
import SwiftUI

/// The USB keyboard usage page from Apple TN2450. Only physical usages are
/// stored here, never the characters produced by the current keyboard layout.
nonisolated struct PhysicalKeyRule: Codable, Equatable, Sendable {
    var from: Int
    var to: Int
    var swap: Bool

    static let names: [Int: String] = {
        var result = [Int: String]()
        for (offset, key) in "ABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890".enumerated() {
            result[4 + offset] = String(key)
        }
        for (offset, key) in ["Return", "Esc", "退格", "Tab", "空格", "-", "=", "[", "]", "反斜杠",
                              "非美式 #", ";", "单引号", "反引号", ",", ".", "/", "Caps Lock"].enumerated() {
            result[40 + offset] = key
        }
        for n in 1...12 {
            result[57 + n] = "F\(n)"
            result[103 + n] = "F\(n + 12)"
        }
        for (offset, key) in ["Print Screen", "Scroll Lock", "Pause", "Insert", "Home", "Page Up",
                              "向前删除", "End", "Page Down", "→", "←", "↓", "↑",
                              "数字锁", "小键盘 /", "小键盘 *", "小键盘 -", "小键盘 +", "小键盘 Enter"].enumerated() {
            result[70 + offset] = key
        }
        for (offset, key) in "1234567890.".enumerated() { result[89 + offset] = "小键盘 \(key)" }
        result[100] = "非美式反斜杠"
        result[101] = "菜单"
        result[103] = "小键盘 ="
        for (offset, key) in ["左 Control", "左 Shift", "左 Option", "左 Command",
                              "右 Control", "右 Shift", "右 Option", "右 Command"].enumerated() {
            result[224 + offset] = key
        }
        return result
    }()
    static let codes = names.keys.sorted()
    var label: String { "\(Self.names[from] ?? "?") \(swap ? "⇄" : "→") \(Self.names[to] ?? "?")" }
}

nonisolated enum PhysicalMapError: String, Error, LocalizedError {
    case invalid = "按键无效或重复。每个物理键只能参与一条规则。"
    case unknown = "无法确认当前系统映射，已停止操作。请检查系统权限及键盘连接。"
    case changed = "其他工具已更改映射。为保护现有设置，本次操作已取消。"
    case conflict = "所选键已被其他工具映射，请改用其他按键。"
    case rejected = "系统未接受按键替换，请检查输入监控权限。"
    case unverified = "写入后无法确认结果。请尝试撤销，如有残留请重新连接键盘或重启。"
    case offline = "键盘已断开或无法唯一识别，未更改设置。"
    var errorDescription: String? { rawValue }
}

nonisolated struct PhysicalKeyPair: Equatable, Hashable, Sendable {
    let src: UInt64
    let dst: UInt64

    static let sourceKey = "HIDKeyboardModifierMappingSrc"
    static let destinationKey = "HIDKeyboardModifierMappingDst"
    var property: [String: NSNumber] {
        [Self.sourceKey: NSNumber(value: src), Self.destinationKey: NSNumber(value: dst)]
    }

    static func expand(_ rules: [PhysicalKeyRule]) throws -> [Self] {
        var used = Set<Int>()
        var result: [Self] = []
        for rule in rules {
            guard PhysicalKeyRule.names[rule.from] != nil, PhysicalKeyRule.names[rule.to] != nil,
                  used.insert(rule.from).inserted, used.insert(rule.to).inserted else {
                throw PhysicalMapError.invalid
            }
            let a = 0x700000000 | UInt64(rule.from)
            let b = 0x700000000 | UInt64(rule.to)
            result.append(Self(src: a, dst: b))
            if rule.swap { result.append(Self(src: b, dst: a)) }
        }
        return result
    }

    /// A nil property can also mean the service could not be read. Only
    /// accept it after a separate successful per-service hidutil null result.
    static func decode(_ raw: Any?, confirmedEmpty: Bool = false) throws -> [Self] {
        if raw == nil, confirmedEmpty { return [] }
        guard let rows = raw as? [[String: NSNumber]] else { throw PhysicalMapError.unknown }
        var seen = Set<UInt64>()
        return try rows.map { row in
            guard row.count == 2, let src = row[sourceKey], let dst = row[destinationKey],
                  CFGetTypeID(src) != CFBooleanGetTypeID(), CFGetTypeID(dst) != CFBooleanGetTypeID(),
                  let a = UInt64(src.stringValue), let b = UInt64(dst.stringValue),
                  a > 0, b > 0, seen.insert(a).inserted else { throw PhysicalMapError.unknown }
            return Self(src: a, dst: b)
        }
    }

    static func confirmsEmpty(_ output: String, registryID: UInt64) -> Bool {
        let rows = output.split(whereSeparator: \.isNewline).map { $0.split(whereSeparator: \.isWhitespace) }
        let keys = rows.filter { $0.count >= 2 && $0[1] == "UserKeyMapping" &&
            UInt64($0[0].lowercased().replacingOccurrences(of: "0x", with: ""), radix: 16) == registryID }
        return keys.count == 1 && keys[0].count == 3 && keys[0][2] == "(null)"
    }

    /// Only replace pairs we successfully installed on this exact service.
    /// Preserve unrelated additions, their order, and all non-keyboard usages.
    static func merge(current: [Self], owned: [Self], requested: [Self]) throws -> [Self] {
        let mine = Set(owned)
        guard mine.isSubset(of: Set(current)) else { throw PhysicalMapError.changed }
        let foreign = current.filter { !mine.contains($0) }
        let occupied = Set(foreign.flatMap { [$0.src, $0.dst] })
        guard requested.allSatisfy({ !occupied.contains($0.src) && !occupied.contains($0.dst) }) else {
            throw PhysicalMapError.conflict
        }
        return foreign + requested
    }
}

private nonisolated struct KeyboardIdentity: Identifiable, Equatable, Sendable {
    let id: UInt64
    let key: String
    let label: String
    let vendor: Int
    let product: Int
    let temporary: Bool

    /// Read only. Do not infer a missing property from an empty process
    /// response or from a null row belonging to a different keyboard.
    func confirmEmpty() async -> Bool {
        await Task.detached(priority: .utility) {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/hidutil")
            process.arguments = ["property", "--matching",
                                 "{\"VendorID\":\(vendor),\"ProductID\":\(product)}",
                                 "--get", "UserKeyMapping"]
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return false }
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
                if process.isRunning { process.terminate() }
            }
            guard let data = try? pipe.fileHandleForReading.readToEnd(),
                  let text = String(data: data, encoding: .utf8) else { return false }
            process.waitUntilExit()
            return process.terminationReason == .exit && process.terminationStatus == 0 &&
                PhysicalKeyPair.confirmsEmpty(text, registryID: id)
        }.value
    }
}

@MainActor
private struct PhysicalService {
    let identity: KeyboardIdentity
    let service: IOHIDServiceClient
    // Keep the system client alive for the lifetime of its services.
    let client: IOHIDEventSystemClient

    static func keyboards() throws -> [PhysicalService] {
        let client = IOHIDEventSystemClientCreateSimpleClient(nil)
        guard let services = IOHIDEventSystemClientCopyServices(client) as? [IOHIDServiceClient] else {
            throw PhysicalMapError.unknown
        }
        return services.compactMap { service -> PhysicalService? in
            guard IOHIDServiceClientConformsTo(service, 1, 6) != 0,
                  let id = IOHIDServiceClientGetRegistryID(service) as? NSNumber else { return nil }
            func value(_ key: String) -> Any? { IOHIDServiceClientCopyProperty(service, key as CFString) }
            guard let vendor = (value("VendorID") as? NSNumber)?.intValue, vendor > 0,
                  let product = (value("ProductID") as? NSNumber)?.intValue, product > 0 else { return nil }
            let transport = value("Transport") as? String ?? ""
            guard transport.lowercased() != "virtual" else { return nil }
            let name = value("Product") as? String ?? "键盘"
            let serial = (value("SerialNumber") as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let location = (value("LocationID") as? NSNumber)?.uint64Value ?? 0
            let builtIn = (value("Built-In") as? NSNumber)?.boolValue == true
            let key: String
            if builtIn { key = "internal" }
            else if !serial.isEmpty && serial.contains(where: { $0 != "0" }) { key = "serial:\(serial)" }
            else if location != 0 { key = "port:\(location)" }
            else { key = "service:\(id)" }
            let fingerprint = "\(vendor):\(product):\(transport):\(key)"
            let digest = Data(SHA256.hash(data: Data(fingerprint.utf8))).base64EncodedString()
            let label = "\(name) · \(transport) · \(String(id.uint64Value, radix: 16).suffix(6))"
            let device = KeyboardIdentity(id: id.uint64Value, key: digest, label: label,
                                          vendor: vendor, product: product, temporary: key.hasPrefix("service:"))
            return PhysicalService(identity: device, service: service, client: client)
        }
    }

    var raw: Any? { IOHIDServiceClientCopyProperty(service, "UserKeyMapping" as CFString) }

    func write(_ pairs: [PhysicalKeyPair], replacing previous: [PhysicalKeyPair], confirmedEmpty: Bool) throws {
        guard try PhysicalKeyPair.decode(raw, confirmedEmpty: confirmedEmpty) == previous else {
            throw PhysicalMapError.changed
        }
        guard IOHIDServiceClientSetProperty(service, "UserKeyMapping" as CFString,
                                             pairs.map(\.property) as CFArray) else {
            throw PhysicalMapError.rejected
        }
    }
}

@MainActor
final class PhysicalKeyManager: ObservableObject {
    static let shared = PhysicalKeyManager()
    private let storage = "input.physical-keyboards.v1"
    @Published fileprivate private(set) var devices = [KeyboardIdentity]()
    @Published fileprivate private(set) var plans = [String: [PhysicalKeyRule]]()
    @Published fileprivate private(set) var running = false
    @Published fileprivate private(set) var message = ""
    @Published fileprivate private(set) var busy = false
    private var applied = [UInt64: [PhysicalKeyPair]]()
    private var task: Task<Void, Never>?
    private var poll: Timer?

    private init() {
        if let data = UserDefaults.standard.data(forKey: storage) {
            do {
                let saved = try JSONDecoder().decode([String: [PhysicalKeyRule]].self, from: data)
                for rules in saved.values { _ = try PhysicalKeyPair.expand(rules) }
                plans = saved
            } catch { message = "无法读取已保存的物理键规则，已停止自动应用。" }
        }
    }

    func start() {
        guard !running else { return }
        running = true
        reconnect()
        let timer = Timer(timeInterval: 4, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.running, !self.busy, !self.plans.isEmpty else { return }
                guard let list = try? PhysicalService.keyboards() else { return }
                if Set(list.map { $0.identity.id }) != Set(self.devices.map(\.id)) { self.reconnect() }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        poll = timer
    }

    func stop() {
        running = false
        poll?.invalidate()
        poll = nil
        task?.cancel()
        task = nil
        busy = false
        guard !applied.isEmpty else { return }
        do {
            let connected = try PhysicalService.keyboards()
            for keyboard in connected where applied[keyboard.identity.id] != nil {
                do { try replace(on: keyboard, with: [], confirmedEmpty: false) }
                catch { message = "撤销失败。\(error.localizedDescription)" }
            }
        } catch { message = error.localizedDescription }
    }

    func reconnect() {
        guard running, !busy else { return }
        do {
            let discovered = try PhysicalService.keyboards().map(\.identity).sorted { $0.label < $1.label }
            devices = discovered
            let ids = Set(discovered.map(\.id))
            applied = applied.filter { ids.contains($0.key) }
            let pending = discovered.filter { plans[$0.key] != nil && applied[$0.id] == nil }
            if !pending.isEmpty { schedule(pending, manual: nil) }
        } catch { message = error.localizedDescription }
    }

    fileprivate func hasRules(on device: KeyboardIdentity) -> Bool {
        plans[device.key] != nil || applied[device.id] != nil
    }

    fileprivate func save(_ rules: [PhysicalKeyRule], for device: KeyboardIdentity) {
        guard running, !busy else { return }
        schedule([device], manual: rules)
    }

    private func schedule(_ selected: [KeyboardIdentity], manual: [PhysicalKeyRule]?) {
        busy = true
        message = ""
        task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            defer { if !Task.isCancelled { busy = false } }
            for device in selected {
                guard running, !Task.isCancelled, let rules = manual ?? plans[device.key] else { return }
                do {
                    let requested = try PhysicalKeyPair.expand(rules)
                    let original = try unique(device)
                    let isNil = original.raw == nil
                    let empty: Bool
                    if isNil { empty = await device.confirmEmpty() } else { empty = false }
                    guard running, !Task.isCancelled else { return }
                    let service = try unique(device)
                    try replace(on: service, with: requested, confirmedEmpty: empty)
                    if manual != nil {
                        plans[device.key] = rules.isEmpty ? nil : rules
                        UserDefaults.standard.set(try JSONEncoder().encode(plans), forKey: storage)
                        message = rules.isEmpty ? "已撤销本工具的替换并删除规则。" : "已保存并验证 \(rules.count) 条规则。"
                    }
                } catch { message = "\(device.label)  \(error.localizedDescription)" }
            }
        }
    }

    private func unique(_ device: KeyboardIdentity) throws -> PhysicalService {
        let matches = try PhysicalService.keyboards().filter { $0.identity.key == device.key }
        guard matches.count == 1, let service = matches.first, service.identity.id == device.id else {
            throw PhysicalMapError.offline
        }
        return service
    }

    private func replace(on service: PhysicalService, with requested: [PhysicalKeyPair], confirmedEmpty: Bool) throws {
        let id = service.identity.id
        let owned = applied[id] ?? []
        let current = try PhysicalKeyPair.decode(service.raw, confirmedEmpty: confirmedEmpty)
        let next = try PhysicalKeyPair.merge(current: current, owned: owned, requested: requested)
        guard next != current else { return }
        try service.write(next, replacing: current, confirmedEmpty: confirmedEmpty)
        // Track only this app's new pairs for a subsequent guarded rollback,
        // even when the system accepts the setter but fails to return a value.
        applied[id] = requested.isEmpty ? nil : requested
        guard let readback = try? PhysicalKeyPair.decode(service.raw),
              Set(readback) == Set(next) else { throw PhysicalMapError.unverified }
    }
}

@MainActor
struct PhysicalKeyboardSettingsView: View {
    @ObservedObject private var manager = PhysicalKeyManager.shared
    @State private var selected: UInt64?
    @State private var from = 57
    @State private var to = 41
    @State private var swap = false
    @State private var draft: [PhysicalKeyRule] = []
    @State private var preview: Preview?

    private struct Preview: Identifiable {
        let id = UUID()
        let device: KeyboardIdentity
        let rules: [PhysicalKeyRule]
        var description: String {
            if rules.isEmpty { return "撤销 \(device.label) 上本工具的替换并删除已保存的规则。其他工具的映射将保留。" }
            let summary = rules.map(\.label).joined(separator: "、")
            return "\(device.label)\n\(summary)\n\n规则对所有应用和用户生效，保存后将在启动和设备重连时自动应用。暂停或正常退出时尝试恢复原设置。"
        }
    }

    private var device: KeyboardIdentity? { manager.devices.first { $0.id == selected } }
    private var newRule: PhysicalKeyRule { PhysicalKeyRule(from: from, to: to, swap: swap) }

    var body: some View {
        InputSettingsSection(title: "物理按键替换", icon: "keyboard") {
            Text("按键盘设置，先于应用快捷键生效。使用 USB 物理键位，与输入法无关。")
                .font(.caption).foregroundStyle(.secondary)
            if !manager.running {
                Text("启用输入管理后可设置键盘。").foregroundStyle(.secondary)
            } else {
                Group {
                    HStack {
                        Picker("键盘", selection: $selected) {
                            Text("选择设备").tag(UInt64?.none)
                            ForEach(manager.devices) { item in
                                Text(item.label).tag(Optional(item.id))
                            }
                        }
                        Button("刷新") { manager.reconnect() }
                    }
                    if let device {
                        editor(for: device)
                    }
                }.disabled(manager.busy)
            }
            if manager.busy {
                ProgressView("正在核对键盘映射…").controlSize(.small)
            }
            if !manager.message.isEmpty {
                Text(manager.message).font(.callout).textSelection(.enabled)
            }
        }
        .onChange(of: selected) { _, _ in load() }
        .onChange(of: manager.devices, initial: true) { _, list in
            if !list.contains(where: { $0.id == selected }) {
                selected = list.count == 1 ? list.first?.id : nil
                load()
            }
        }
        .onChange(of: manager.plans) { _, _ in load() }
        .alert(item: $preview) { choice in
            Alert(title: Text(choice.rules.isEmpty ? "撤销物理按键替换？" : "确认系统级替换？"),
                  message: Text(choice.description),
                  primaryButton: .default(Text(choice.rules.isEmpty ? "撤销" : "保存并应用")) {
                      manager.save(choice.rules, for: choice.device)
                  }, secondaryButton: .cancel(Text("取消")))
        }
    }

    private func load() { draft = device.flatMap { manager.plans[$0.key] } ?? [] }

    @ViewBuilder private func editor(for device: KeyboardIdentity) -> some View {
        if device.temporary {
            Text("设备未提供稳定标识。重新连接后可能需要重新配置。")
                .font(.caption).foregroundStyle(.orange)
        }
        HStack {
            keyPicker("原键", value: $from)
            Button(swap ? "⇄" : "→") { swap.toggle() }
                .help(swap ? "双向互换，点击切换为单向" : "单向替换，点击切换为互换")
                .accessibilityLabel(swap ? "双向互换" : "单向替换")
            keyPicker("目标键", value: $to)
            Button("添加") { draft.append(newRule) }
                .disabled((try? PhysicalKeyPair.expand(draft + [newRule])) == nil)
        }
        Text("点击箭头切换单向替换与双向互换。每个键只能参与一条规则。")
            .font(.caption).foregroundStyle(.secondary)
        ForEach(Array(draft.enumerated()), id: \.element.from) { index, rule in
            HStack {
                Text(rule.label)
                Spacer()
                Button("移除") { draft.remove(at: index) }
            }
        }
        HStack {
            Button("预览并应用") { preview = Preview(device: device, rules: draft) }
                .disabled(draft.isEmpty)
            Button("放弃编辑") { load() }
                .disabled(draft == (manager.plans[device.key] ?? []))
            Spacer()
            Button("撤销全部替换", role: .destructive) { preview = Preview(device: device, rules: []) }
                .disabled(!manager.hasRules(on: device))
        }
        Text("这里只撤销本工具添加的映射。应用异常退出后，若仍有残留，可重新连接键盘或重启。")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func keyPicker(_ label: String, value: Binding<Int>) -> some View {
        Picker(label, selection: value) {
            ForEach(PhysicalKeyRule.codes, id: \.self) { code in
                Text(PhysicalKeyRule.names[code] ?? "").tag(code)
            }
        }.labelsHidden().accessibilityLabel(label)
    }
}
