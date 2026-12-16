import SwiftUI
import Combine
import IOKit.hid

// Receiver register layout cross-checked against Solaar's public HID++ 1.0
// protocol definitions (receiver.py, notifications.py, hidpp10_constants.py).
// Slot zero requests automatic allocation. This implementation never issues
// the unpair operation or a request addressing an existing device slot.
nonisolated struct ReceiverPairing {
    enum Family: String, CaseIterable, Sendable {
        case bolt = "Bolt", unifying = "优联"
        var pids: [Int] { self == .bolt ? [0xC548] : [0xC52B, 0xC532] }
    }
    enum State: Equatable {
        case count, flags, enabling, searching, confirm, pairing, verifying, done
    }
    struct Candidate {
        var name: String?
        var address: [UInt8]?
        var keyboard = false
        var authentication: UInt8 = 0
    }

    let family: Family
    private(set) var state = State.count
    private(set) var message = "读取接收器容量…"
    private(set) var prompt = ""
    private var before: UInt8 = 0
    private var restore: [UInt8]?
    private var collecting: [UInt16: Candidate] = [:]
    private var candidate: Candidate?
    private var discoveryOpen = false
    private var pairOpen = false

    init(_ family: Family) { self.family = family }
    typealias Frame = [UInt8]
    static let countRequest: Frame = [0x10, 255, 0x81, 2, 0, 0, 0]
    static let cancelDiscovery: Frame = [0x10, 255, 0x80, 0xC0, 30, 2, 0]

    static func normalize(_ bytes: Frame, id: UInt32) -> Frame? {
        guard id == 0x10 || id == 0x11 else { return nil }
        let size = id == 0x10 ? 7 : 20
        let f = bytes.count == size - 1 ? [UInt8(id)] + bytes : bytes
        guard f.count == size, f[0] == id, f[1] == 255 else { return nil }
        return f
    }

    mutating func stop(_ reason: String = "已停止配对") -> [Frame] {
        guard state != .done else { return [] }
        var frames: [Frame] = []
        if pairOpen {
            frames.append(family == .unifying ? [16,255,128,178,2,0,0] :
                          [17,255,130,193,2] + Frame(repeating: 0, count: 15))
        }
        if discoveryOpen { frames.append(Self.cancelDiscovery) }
        if let restore { frames.append(restore) }
        state = .done
        message = reason
        prompt = ""
        candidate = nil
        collecting.removeAll()
        return frames
    }

    private mutating func begin() -> [Frame] {
        state = .searching
        if family == .unifying {
            pairOpen = true
            message = "优联正在配对。现在打开目标设备的电源。"
            return [[16,255,128,0xB2,1,0,30]]
        }
        discoveryOpen = true
        message = "正在搜索 Bolt 设备，请长按目标设备的配对键至指示灯快闪。"
        return [[16,255,128,0xC0,30,1,0]]
    }

    mutating func confirm() -> [Frame] {
        guard state == .confirm, let target = candidate, let address = target.address,
              address.count == 6, discoveryOpen else { return [] }
        state = .pairing
        pairOpen = true
        message = "正在等待设备验证…"
        var command: Frame = [0x11,255,0x82,0xC1,1,0]
        command.append(contentsOf: address)
        command += [target.authentication, target.keyboard ? 20 : 10]
        command += Frame(repeating: 0, count: 6)
        return [command]
    }

    private mutating func discovery(_ f: Frame) {
        guard state == .searching, f.count == 20 else { return }
        let key = UInt16(f[3]) | UInt16(f[4]) << 8
        guard collecting[key] != nil || collecting.count < 16 else { return }
        var part = collecting[key] ?? Candidate()
        switch f[5] {
        case 0:
            guard (1...2).contains(f[7]), f[10...15].contains(where: { $0 != 0 }) else { return }
            part.keyboard = f[7] == 1
            part.address = Array(f[10...15])
            part.authentication = f[18]
        case 1:
            guard (1...13).contains(f[6]), let name = String(bytes: f[7..<(7+Int(f[6]))], encoding: .utf8),
                  name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return }
            part.name = name
        default: return
        }
        collecting[key] = part
        if let name = part.name, part.address != nil {
            candidate = part
            state = .confirm
            message = "发现 \(part.keyboard ? "键盘" : "鼠标")「\(name)」。请核对设备后确认。"
        }
    }

    private mutating func verify() -> [Frame] {
        pairOpen = false
        prompt = ""
        state = .verifying
        message = "正在核实已配对设备数量…"
        return [Self.countRequest]
    }

    mutating func receive(_ f: Frame) -> [Frame] {
        guard state != .done, let id = f.first, Self.normalize(f, id: UInt32(id)) == f else { return [] }
        if f[2] == 0x8F, [0,2,0xB2,0xC0,0xC1].contains(f[4]) {
            return stop("接收器拒绝请求（错误 \(f[5])），请检查设备兼容性。")
        }
        switch (f[2], f[3]) {
        case (0x81,2):
            if state == .verifying {
                return stop(f[5] == before + 1 ? "已确认新增设备，请刷新硬件列表。" : "未确认新增设备，请检查连接。")
            }
            guard state == .count else { return [] }
            guard f[5] < 6, f[6] != 5 else { return stop("接收器已满或没有剩余配对次数。") }
            before = f[5]
            state = .flags
            message = "读取配对通知设置…"
            return [[16,255,129,0,0,0,0]]
        case (0x81,0) where state == .flags:
            if f[5] & 9 == 9 { return begin() }
            restore = [16,255,128,0,f[4],f[5],f[6]]
            state = .enabling
            return [[16,255,128,0,f[4],f[5] | 9,f[6]]]
        case (0x80,0) where state == .enabling: return begin()
        case (0x4A,_) where family == .unifying && state == .searching:
            if f[4] != 0 { return stop("优联配对失败（错误 \(f[4])）。") }
            if f[3] & 1 == 0 { return verify() }
        case (0x53,_) where discoveryOpen:
            if f[3] != 0 || f[4] != 0 {
                discoveryOpen = false
                if !pairOpen && state != .verifying { return stop("搜索已结束，未完成配对。") }
            }
        case (0x4F,_) where discoveryOpen: discovery(f)
        case (0x54,_) where state == .pairing:
            if f[4] != 0 { return stop("Bolt 配对失败（错误 \(f[4])）。") }
            if f[3] == 2, f.count == 20, (1...6).contains(f[11]) { return verify() }
        case (0x4D,_) where state == .pairing && f.count == 20:
            guard let candidate, f[4...9].allSatisfy({ (48...57).contains($0) }) else { return [] }
            let code = String(decoding: f[4...9], as: UTF8.self)
            if candidate.authentication & 1 != 0 {
                prompt = "在待配对键盘上输入 \(code)，然后按回车。"
            } else if let n = Int(code), n < 1024 {
                let buttons = (0..<10).reversed().map { n & (1 << $0) == 0 ? "左" : "右" }
                prompt = "依次单击 " + buttons.joined(separator: " · ") + "，再同时按左右键。"
            }
        default: break
        }
        return []
    }
}

// The manager is activated only for an explicit UI session. Keep all C
// callbacks and state transitions on the same queue until cancellation drains.
private nonisolated final class PairingSession: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.easy.EasyMacTool.pairing")
    private let notify: @MainActor @Sendable (ReceiverPairing.State, String, String) -> Void
    private var controller: ReceiverPairing
    private var manager: IOHIDManager?
    private var device: IOHIDDevice?
    private var timerID = 0

    init(_ family: ReceiverPairing.Family,
         notify: @escaping @MainActor @Sendable (ReceiverPairing.State, String, String) -> Void) {
        controller = ReceiverPairing(family)
        self.notify = notify
    }

    func start() {
        queue.async { [self] in
            let m = IOHIDManagerCreate(kCFAllocatorDefault, 0)
            manager = m
            let filters = controller.family.pids.map { [kIOHIDVendorIDKey: 0x046D, kIOHIDProductIDKey: $0] }
            IOHIDManagerSetDeviceMatchingMultiple(m, filters as CFArray)
            let context = Unmanaged.passUnretained(self).toOpaque()
            IOHIDManagerRegisterDeviceMatchingCallback(m, { ptr, result, _, device in
                guard let ptr, result == 0 else { return }
                Unmanaged<PairingSession>.fromOpaque(ptr).takeUnretainedValue().found(device)
            }, context)
            IOHIDManagerRegisterDeviceRemovalCallback(m, { ptr, _, _, device in
                guard let ptr else { return }
                let session = Unmanaged<PairingSession>.fromOpaque(ptr).takeUnretainedValue()
                if let target = session.device, CFEqual(device, target) {
                    session.device = nil
                    session.finish("接收器已断开，请重新连接。")
                }
            }, context)
            IOHIDManagerRegisterInputReportCallback(m, { ptr, result, sender, type, id, report, length in
                guard let ptr, result == 0, type == kIOHIDReportTypeInput, (6...20).contains(length) else { return }
                let session = Unmanaged<PairingSession>.fromOpaque(ptr).takeUnretainedValue()
                guard let target = session.device, sender == Unmanaged.passUnretained(target).toOpaque(),
                      let frame = ReceiverPairing.normalize(Array(UnsafeBufferPointer(start: report, count: length)), id: id) else { return }
                session.received(frame)
            }, context)
            IOHIDManagerSetDispatchQueue(m, queue)
            IOHIDManagerSetCancelHandler(m) { [self] in manager = nil; device = nil }
            let result = IOHIDManagerOpen(m, 0)
            IOHIDManagerActivate(m)
            guard result == 0 else { finish("无法打开接收器，请检查输入监控权限。"); return }
            queue.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.controller.state == .count else { return }
                guard self.device != nil else { self.finish("未找到对应的 USB 接收器。"); return }
                self.timeout(4)
                self.send([ReceiverPairing.countRequest])
            }
        }
    }

    private func found(_ d: IOHIDDevice) {
        func prop(_ key: String) -> Any? { IOHIDDeviceGetProperty(d, key as CFString) }
        guard controller.state != .done,
              prop(kIOHIDTransportKey) as? String == "USB",
              (prop(kIOHIDPrimaryUsagePageKey) as? Int ?? 0) >= 0xFF00,
              (prop(kIOHIDMaxOutputReportSizeKey) as? Int ?? 0) >= 20 else { return }
        guard device == nil else { finish("检测到多个匹配接口，请仅保留一个接收器。"); return }
        device = d
    }

    private func timeout(_ seconds: Int) {
        timerID += 1
        let generation = timerID
        queue.asyncAfter(deadline: .now() + .seconds(seconds)) { [weak self] in
            guard let self, self.timerID == generation else { return }
            self.finish("配对超时，请关闭其他配对软件后重试。")
        }
    }

    func stop() { queue.async { [self] in finish("已停止配对") } }
    func confirm() {
        queue.async { [self] in
            let commands = controller.confirm()
            if !commands.isEmpty { timeout(30); send(commands) }
        }
    }

    private func received(_ f: [UInt8]) {
        guard timerID != 0, controller.state != .done else { return }
        let old = controller.state
        let prompt = controller.prompt
        let commands = controller.receive(f)
        guard old != controller.state || !commands.isEmpty || prompt != controller.prompt else { return }
        if controller.state == .searching && old != .searching { timeout(30) }
        if controller.state == .verifying && old != .verifying { timeout(4) }
        send(commands)
    }

    private func finish(_ reason: String) {
        guard controller.state != .done else { return }
        let commands = controller.stop(reason)
        send(commands)
    }

    private func send(_ commands: [[UInt8]]) {
        var message = controller.message
        if let device {
            for frame in commands {
                let result = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(frame[0]), frame, frame.count)
                if result != 0 {
                    if controller.state != .done { finish("接收器通信失败，请检查权限或重新插拔。"); return }
                    message += " 停止或恢复设置未获确认，请重新插拔接收器。"
                }
            }
        }
        if controller.state == .done, let manager {
            IOHIDManagerCancel(manager)
            IOHIDManagerClose(manager, 0)
        }
        let status = controller.state, prompt = controller.prompt
        DispatchQueue.main.async { [notify, message] in notify(status, message, prompt) }
    }
}

@MainActor private final class ReceiverController: ObservableObject {
    @Published var message = "仅支持 Bolt C548 和优联 C52B、C532。"
    @Published var prompt = ""
    @Published var family = ReceiverPairing.Family.bolt
    @Published var confirm = false
    @Published var state = ReceiverPairing.State.done
    private(set) var session: PairingSession?
    var running: Bool { state != .done }

    func start(_ family: ReceiverPairing.Family) {
        guard !running else { return }
        state = .count
        message = "正在查找 USB 接收器…"
        session = PairingSession(family) { [weak self] state, message, prompt in
            guard let self else { return }
            self.message = message
            self.prompt = prompt
            self.state = state
            if state == .done { session = nil }
        }
        session?.start()
    }
    deinit { session?.stop() }
}

struct ReceiverPairingView: View {
    @StateObject private var controller = ReceiverController()
    private var family: ReceiverPairing.Family { controller.family }

    var body: some View {
        InputSettingsSection(title: "USB 接收器配对 · 实验性", icon: "antenna.radiowaves.left.and.right") {
            Picker("接收器", selection: $controller.family) {
                ForEach(ReceiverPairing.Family.allCases, id: \.self) { family in
                    Text(family.rawValue).tag(family)
                }
            }
            .disabled(controller.running)
            Text(controller.message)
            if !controller.prompt.isEmpty {
                Text(controller.prompt).font(.body.monospacedDigit()).privacySensitive()
            }
            HStack {
                if controller.running {
                    if controller.state == .confirm {
                        Button("确认配对此设备") { controller.session?.confirm() }
                    }
                    Button("停止") { controller.session?.stop() }
                } else {
                    Button(family == .bolt ? "搜索 Bolt 设备" : "开始优联配对") { controller.confirm = true }
                }
            }
            Text("配对期间请仅插入一个目标接收器，关闭其他配对工具，暂停调整硬件。使用设备的空闲频道，以免替换设备原有连接。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .alert(family == .bolt ? "开始搜索 Bolt 设备？" : "打开优联配对窗口？", isPresented: $controller.confirm) {
            Button("取消", role: .cancel) {}
            Button("开始") { controller.start(family) }
        } message: {
            Text(family == .bolt
                ? "将临时启用接收器通知，搜索 30 秒。确认设备名称后才会发起配对。"
                : "请先关闭目标设备。优联在接下来 30 秒内可直接配对附近首次上线的兼容设备，无法预选。请确认周围没有其他设备在配对。")
        }
        .onDisappear { controller.session?.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            controller.session?.stop()
        }
    }
}
