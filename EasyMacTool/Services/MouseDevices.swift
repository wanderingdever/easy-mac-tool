import SwiftUI
import Combine
import IOKit.hid

// HID++ 2.0 long reports. Each feature is looked up on every connection.
// Never assume that two mice have the same feature index.
nonisolated enum MouseHID {
    enum Feature: UInt16, CaseIterable {
        case controls = 0x1B04, dpi = 0x2201, wheel = 0x2121, thumb = 0x2150
        case smart = 0x2111, classic = 0x2110, battery = 0x1004, legacyBattery = 0x1000
        case extendedRate = 0x8061, rate = 0x8060, profiles = 0x8100
        case hosts = 0x1815, hostFn = 0x40A3, newFn = 0x40A2, standardFn = 0x40A0
        case backlight = 0x1982, pressure = 0x19C0, haptic = 0x19B0
        var lookup: [UInt8] { [UInt8(rawValue >> 8), UInt8(truncatingIfNeeded: rawValue)] }
    }

    static func wheelSwitch(_ value: IOHIDValue) -> (device: UInt, down: Bool)? {
        let element = IOHIDValueGetElement(value)
        guard IOHIDElementGetUsagePage(element) == 9, IOHIDElementGetUsage(element) == 3 else { return nil }
        let device = IOHIDElementGetDevice(element)
        guard IOHIDDeviceConformsTo(device, 1, 2) else { return nil }
        return (UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque()), IOHIDValueGetIntegerValue(value) != 0)
    }

    static func packet(_ address: UInt8, _ feature: UInt8, _ function: UInt8,
                       _ token: UInt8, _ parameters: [UInt8]) -> [UInt8] {
        var data = [UInt8](repeating: 0, count: 20)
        data[0] = 0x11
        data[1] = address
        data[2] = feature
        data[3] = function << 4 | (token & 15)
        for (i, value) in parameters.prefix(16).enumerated() { data[i + 4] = value }
        return data
    }

    static func word(_ bytes: [UInt8], _ index: Int) -> Int {
        Int(bytes[index]) << 8 | Int(bytes[index + 1])
    }

    static func dpiValues(_ bytes: [UInt8]) -> [Int] {
        var i = 1
        var values: [Int] = []
        while i + 1 < bytes.count {
            let value = word(bytes, i)
            i += 2
            if value == 0 { break }
            if value >= 0xE000 {
                let step = value & 0x1FFF
                guard step > 0, let last = values.last, i + 1 < bytes.count else { return [] }
                let end = word(bytes, i)
                guard end > last, end < 0xE000, (end - last) % step == 0 else { return [] }
                values.append(contentsOf: stride(from: last + step, through: end, by: step))
                i += 2
            } else {
                guard value > (values.last ?? 0) else { return [] }
                values.append(value)
            }
        }
        return values
    }

    // The same thumb key has more than one CID across firmware families.
    static func mappable(_ rows: [[UInt8]]) -> [Int] {
        let values = rows.compactMap { row -> Int? in
            guard row.count >= 5, row[4] & 0x20 != 0 else { return nil }
            let code = word(row, 0)
            // Never divert primary buttons, the wheel button or the dedicated gesture path.
            return [0,0x50,0x51,0x52,0xC3,0xD0].contains(code) ? nil : code
        }
        return Set(values).sorted()
    }

    static func gestureCID(_ rows: [[UInt8]]) -> UInt8? {
        for cid: UInt8 in [0xC3, 0xD0] {
            if rows.contains(where: { $0.count >= 5 && $0[0] == 0 && $0[1] == cid && $0[4] & 0x20 != 0 }) { return cid }
        }
        return nil
    }

    static func rateCodes(_ caps: [UInt8], extended: Bool) -> [Int] {
        guard caps.count >= 2 else { return [] }
        let mask = extended ? word(caps, 0) : Int(caps[0])
        return (0..<(extended ? 7 : 8)).compactMap {
            mask & (1 << $0) == 0 ? nil : $0 + (extended ? 0 : 1)
        }
    }

    static func backlightWrite(_ current: [UInt8], mode: Int, level: Int) -> [UInt8]? {
        guard current.count >= 12, (0...255).contains(level),
              mode == -1 || mode == Int((current[1] >> 3) & 3) ||
              (mode == 1 && current[2] & 8 != 0) || (mode == 3 && current[2] & 32 != 0) else { return nil }
        let options = mode == -1 ? current[1] : ((current[1] & ~0x18) | (UInt8(mode) << 3))
        let manual = options & 0x18 == 0x18
        return [mode == -1 ? 0 : 1, options, 255, manual ? UInt8(level) : 0] + Array(current[6...11])
    }

    static func forceRange(_ bytes: [UInt8]) -> ClosedRange<Int>? {
        guard bytes.count >= 8, word(bytes, 0) & 1 == 1 else { return nil }
        let min = word(bytes, 6), max = word(bytes, 4)
        return min < max ? min...max : nil
    }

    static func gesturePressed(_ report: [UInt8], index: UInt8, cid: UInt8 = 0xC3) -> Bool? {
        guard report.count == 20, report[0] == 0x11, index != 0,
              report[2] == index, report[3] == 0 else { return nil }
        return stride(from: 4, through: 10, by: 2).contains { word(report, $0) == Int(cid) }
    }

    static func matches(_ report: [UInt8], request: [UInt8]) -> Bool {
        guard request.count == 20, report.count == 20, report[0] == 0x11,
              request[1] == report[1] || (request[1] == 255 && report[1] == 0) else { return false }
        let offset = report[2] == 255 ? 3 : 2
        return report[offset] == request[2] && report[offset + 1] == request[3]
    }
}

nonisolated struct MouseHardware: Identifiable, Sendable {
    let id: UUID
    let name: String
    var status = "正在探测…"
    var battery: Int?
    var usesGesture = false
    var dpi: Int?
    var resolutions: [Int] = []
    var wheel: UInt8?
    var thumb: [UInt8]?
    var ratchet: Bool?
    var threshold: Int?
    var torque: Int?
    var enhanced = false
    var adjustableTorque = false
    var rates = [Int]()
    var rate: Int?
    var extendedRate = false
    var profile: Int?
    var profiles = [Int]()
    var fnSwapped: Bool?
    var backlight: [UInt8]?
    var maxBrightness: Int?
    var force: [Int: Int] = [:]
    var forceBounds: [Int: ClosedRange<Int>] = [:]
    var haptic: [UInt8]?
    var waveforms = [Int]()
    var programmable = [Int]()
    var assignments = [Int:Int]()
    var gestureCID: UInt8?
    var busy = false
}

nonisolated enum MouseControl: Sendable {
    case assign(Int,Int)
    case gesture(Bool), dpi(Int), highResolution(Bool), invertThumb(Bool)
    case ratchet(Bool), threshold(Int), torque(Int)
    case rate(Int), profile(Int), fn(Bool), backlight(mode: Int, level: Int)
    case pressure(Int, Int), haptic(Int), play(Int)
}

// Queue-confined HID state. The UI receives value snapshots only.
// HID++ feature IDs are documented in Solaar hidpp20_constants.py. Rate,
// Fn and profile layouts follow settings_templates.py, while keyboard delays
// and force thresholds use hidpp20.py. Haptic flag masks follow OpenLogi 19B0.
nonisolated final class LogiEndpoint: @unchecked Sendable {
    typealias Feature = MouseHID.Feature
    struct Request {
        let index: UInt8
        let function: UInt8
        let arguments: [UInt8]
        let completion: ([UInt8]?) -> Void
    }

    let write: ([UInt8]) -> Bool
    let address: UInt8
    let queue: DispatchQueue
    let update: (MouseHardware) -> Void
    let button: (Int,Bool?) -> Void
    var motion: ((Double, Double) -> Void)?
    var extraHeld = Set<Int>()
    var model: MouseHardware
    var indexes: [Feature: UInt8] = [:]
    var requests: [Request] = []
    var packet: [UInt8] = []
    var serial = 0
    var stopped = false
    var held = false
    var ownsGesture = false
    var supported = false
    var seenReply = false
    var retries = 0
    var activeHost: UInt8?
    var fnFeature: Feature?
    // The reporting bit is device-wide and has no owner identifier. A prior
    // diversion can be consumed without changing or later undoing it.
    var gesturePreference: Bool?
    var hasThumbRules: Bool
    private var wantsGesture: Bool { gesturePreference ?? hasThumbRules }
    var onPreference: (Bool) -> Void

    init(write: @escaping ([UInt8]) -> Bool, address: UInt8, queue: DispatchQueue, name: String,
         restore: Bool?, hasThumbRules: Bool, preference: @escaping (Bool) -> Void,
         update: @escaping (MouseHardware) -> Void, button: @escaping (Int,Bool?) -> Void) {
        self.write = write
        self.address = address
        self.queue = queue
        self.update = update
        self.button = button
        self.gesturePreference = restore
        self.hasThumbRules = hasThumbRules
        self.onPreference = preference
        model = MouseHardware(id: UUID(), name: name)
    }

    func probe() {
        for feature in Feature.allCases {
            send(0, 0, feature.lookup) { [weak self] data in
                guard let self else { return }
                if let index = data?.first, index != 0 {
                    indexes[feature] = index
                    supported = true
                    read(feature)
                }
            }
        }
    }

    func updateThumbRules(_ active: Bool) {
        guard hasThumbRules != active else { return }
        hasThumbRules = active
        if gesturePreference == nil, let cid = model.gestureCID, let index = indexes[.controls] {
            readGesture(index, cid)
        }
    }

    private func listen(_ enabled: Bool) {
        model.usesGesture = enabled
        if !enabled && held { held = false; button(5, nil) }
    }

    private func readGesture(_ index: UInt8, _ cid: UInt8, confirming: Bool? = nil) {
        send(index, 2, [0, cid]) { [weak self] data in
            guard let self else { return }
            guard let data, data.count >= 3, MouseHID.word(data, 0) == Int(cid) else {
                model.status = "无法读取拇指键状态，请重新连接"
                return
            }
            let reporting = data[2] & 1 != 0
            if !reporting { ownsGesture = false }
            listen(reporting && wantsGesture)
            if let confirming {
                model.status = reporting == confirming ? "已连接" : "拇指键设置未生效，请重新连接"
                if confirming == wantsGesture { return }
            }
            if wantsGesture != reporting && (wantsGesture || ownsGesture) {
                writeGesture(index, cid, enabled: wantsGesture)
            }
        }
    }

    private func writeGesture(_ index: UInt8, _ cid: UInt8, enabled: Bool) {
        model.busy = true
        model.status = "正在核对拇指键…"
        update(model)
        send(index, 3, [0, cid, enabled ? 3 : 2, 0, 0]) { [weak self] reply in
            guard let self else { return }
            if reply != nil { ownsGesture = enabled }
            readGesture(index, cid, confirming: enabled)
        }
    }

    private func readProfileHeader(_ index: UInt8, bank: UInt8 = 0, offset: UInt8 = 0) {
        guard offset < 60 else { return }
        send(index, 5, [bank, 0, 0, offset]) { [weak self] data in
            guard let self, let data else { return }
            if bank == 0 && offset == 0 && (data.prefix(4).allSatisfy { $0 == 0 } || data.prefix(4).allSatisfy { $0 == 255 }) {
                return readProfileHeader(index, bank: 1)
            }
            let slot = MouseHID.word(data, 0)
            guard slot != 0xFFFF else { return }
            if data[2] == 1, (1...15).contains(slot & 255), slot < 512, !model.profiles.contains(slot) {
                model.profiles.append(slot)
            }
            readProfileHeader(index, bank: bank, offset: offset + 4)
        }
    }

    func read(_ feature: Feature) {
        guard let index = indexes[feature] else { return }
        switch feature {
        case .controls:
            if let cid = model.gestureCID { return readGesture(index, cid) }
            send(index, 0) { [weak self] data in
                guard let self, let count = data?.first, count > 0 else { return }
                var rows: [[UInt8]] = []
                for position in 0..<min(count, 64) {
                    send(index, 1, [position]) { [weak self] row in
                        guard let self else { return }
                        if let row { rows.append(row) }
                        if position + 1 == min(count, 64) { model.programmable = MouseHID.mappable(rows) }
                        if position + 1 == min(count, 64), let cid = MouseHID.gestureCID(rows) {
                            model.gestureCID = cid
                            readGesture(index, cid)
                        }
                    }
                }
            }
        case .dpi:
            send(index, 1) { [weak self] in
                if let data = $0 { self?.model.resolutions = MouseHID.dpiValues(data) }
            }
            send(index, 2) { [weak self] in
                guard let data = $0 else { return }
                let current = MouseHID.word(data, 1)
                self?.model.dpi = current == 0 ? MouseHID.word(data, 3) : current
            }
        case .wheel:
            send(index, 1) { [weak self] in self?.model.wheel = $0?.first }
        case .thumb:
            send(index, 1) { [weak self] in self?.model.thumb = $0.map { Array($0.prefix(2)) } }
        case .smart, .classic:
            guard feature == .smart || indexes[.smart] == nil else { return }
            model.enhanced = feature == .smart
            if model.enhanced {
                send(index, 0) { [weak self] in self?.model.adjustableTorque = ($0?.first ?? 0) & 1 != 0 }
            }
            send(index, model.enhanced ? 1 : 0) { [weak self] data in
                guard let self, let data, [1, 2].contains(data[0]) else { return }
                model.ratchet = data[0] == 2
                model.threshold = min(50, max(1, Int(data[1])))
                if model.adjustableTorque { model.torque = Int(data[2]) }
            }
        case .extendedRate, .rate:
            guard feature == .extendedRate || indexes[.extendedRate] == nil else { return }
            let extended = feature == .extendedRate
            model.extendedRate = extended
            send(index, extended ? 1 : 0) { [weak self] data in
                self?.model.rates = MouseHID.rateCodes(data ?? [], extended: extended)
            }
            send(index, extended ? 2 : 1) { [weak self] data in
                if let byte = data?.first { self?.model.rate = Int(byte) }
            }
        case .profiles:
            send(index, 2) { [weak self] data in
                guard let self, let mode = data?.first else { return }
                if mode == 2 { model.profile = 0 }
                if mode == 1 {
                    send(index, 4) { [weak self] reply in
                        if let reply { self?.model.profile = MouseHID.word(reply, 0) }
                    }
                }
            }
            if model.profiles.isEmpty { readProfileHeader(index) }
        case .hosts:
            send(index, 0) { [weak self] data in
                if let data, data[3] < data[2] { self?.activeHost = data[3] }
            }
        case .hostFn, .newFn, .standardFn:
            let host = feature == .hostFn
            if host && indexes[.hosts] == nil { activeHost = 255 }
            if !host && indexes[.hostFn] != nil { return }
            if feature == .standardFn && indexes[.newFn] != nil { return }
            // For host-specific keyboards defer the request until hostsInfo has replied.
            if host && activeHost == nil {
                if let hosts = indexes[.hosts] {
                    send(hosts, 0) { [weak self] data in
                        guard let self, let data, data[3] < data[2] else { return }
                        activeHost = data[3]
                        read(.hostFn)
                    }
                }
                return
            }
            send(index, 0, host ? [activeHost ?? 255] : []) { [weak self] data in
                guard let self, let data else { return }
                let state = data[host ? 1 : 0]
                if state <= 1 { fnFeature = feature; model.fnSwapped = state == 1 }
            }
        case .backlight:
            send(index, 0) { [weak self] in self?.model.backlight = $0 }
            send(index, 2) { [weak self] in
                if let count = $0?.first, count > 1 { self?.model.maxBrightness = Int(count - 1) }
            }
        case .pressure:
            send(index, 0) { [weak self] info in
                guard let self, let count = info?.first else { return }
                for i in 0..<min(16, Int(count)) {
                    send(index, 1, [UInt8(i)]) { [weak self] data in
                        self?.model.forceBounds[i] = MouseHID.forceRange(data ?? [])
                    }
                    send(index, 2, [UInt8(i)]) { [weak self] data in
                        guard let self, let data else { return }
                        let force = MouseHID.word(data, 0)
                        if model.forceBounds[i]?.contains(force) == true { model.force[i] = force }
                    }
                }
            }
        case .haptic:
            send(index, 0) { [weak self] data in
                guard let data else { return }
                let mask = data[4...7].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
                self?.model.waveforms = (Array(0...14) + [27]).filter { mask & (1 << $0) != 0 }
            }
            send(index, 1) { [weak self] data in
                if let data, data[1] <= 100 { self?.model.haptic = data }
            }
        case .battery, .legacyBattery:
            guard feature == .battery || indexes[.battery] == nil else { return }
            send(index, feature == .battery ? 1 : 0) { [weak self] in
                if let value = $0?.first, value > 0, value <= 100 { self?.model.battery = Int(value) }
            }
        }
    }

    private func assign(_ cid: Int, to slot: Int) {
        guard let index = indexes[.controls], model.programmable.contains(cid),
              slot == 0 || (6...31).contains(slot), !model.assignments.values.contains(slot) else { return }
        let bytes = [UInt8(cid >> 8), UInt8(cid & 255)]
        model.busy = true
        model.status = "正在核对可编程键…"
        update(model)
        send(index, 2, bytes) { [weak self] reply in
            guard let self else { return }
            guard let reply, MouseHID.word(reply,0) == cid else { model.status = "无法读取按键状态"; return }
            if reply[2] & 1 != 0 && model.assignments[cid] == nil {
                model.status = "该按键由其他驱动使用"
                return
            }
            send(index, 3, bytes + [slot == 0 ? 2 : 3,0,0]) { [weak self] ack in
                guard let self else { return }
                guard ack != nil else { model.status = "未收到按键设置确认"; return }
                if let old = model.assignments[cid], extraHeld.remove(old) != nil { button(old,nil) }
                model.assignments[cid] = slot == 0 ? nil : slot
                model.status = "已连接"
            }
        }
    }

    func set(_ action: MouseControl) {
        guard !model.busy else { return }
        var feature: Feature = model.enhanced ? .smart : .classic
        var function: UInt8 = model.enhanced ? 2 : 1
        let args: [UInt8]
        switch action {
        case .assign(let cid, let number): return assign(cid, to: number)
        case .gesture(let value):
            guard let cid = model.gestureCID, let index = indexes[.controls] else { return }
            gesturePreference = value
            onPreference(value)
            if !value { listen(false) }
            model.busy = true
            update(model)
            return readGesture(index, cid)
        case .dpi(let value):
            guard model.resolutions.contains(value) else { return }
            feature = .dpi
            function = 3
            args = [0, UInt8(value >> 8), UInt8(value & 255)]
        case .highResolution(let enabled):
            guard let wheel = model.wheel else { return }
            feature = .wheel
            function = 2
            args = [enabled ? wheel | 2 : wheel & ~2]
        case .invertThumb(let enabled):
            guard var thumb = model.thumb else { return }
            feature = .thumb
            function = 2
            thumb[1] = enabled ? thumb[1] | 1 : thumb[1] & ~1
            args = thumb
        case .rate(let code):
            guard model.rates.contains(code) else { return }
            feature = model.extendedRate ? .extendedRate : .rate
            function = model.extendedRate ? 3 : 2
            args = [UInt8(code)]
        case .profile(let slot):
            guard let index = indexes[.profiles], slot == 0 || model.profiles.contains(slot) else { return }
            let old = model.profile
            model.busy = true
            model.status = "切换配置中…"
            update(model)
            send(index, 1, [slot == 0 ? 2 : 1]) { [weak self] reply in
                guard let self else { return }
                guard reply != nil, slot != 0 else { return profileUpdated(reply != nil) }
                send(index, 3, [UInt8(slot >> 8), UInt8(slot & 255)]) { [weak self] result in
                    guard let self else { return }
                    if result == nil && old == 0 {
                        send(index, 1, [2]) { [weak self] _ in self?.profileUpdated(false) }
                    } else { profileUpdated(result != nil) }
                }
            }
            return
        case .fn(let value):
            guard let fnFeature else { return }
            feature = fnFeature
            function = 1
            args = (feature == .hostFn ? [activeHost ?? 255] : []) + [value ? 1 : 0]
        case .backlight(let mode, let level):
            guard let state = model.backlight,
                  level == Int(state[5]) || (0...(model.maxBrightness ?? 0)).contains(level),
                  let data = MouseHID.backlightWrite(state, mode: mode, level: level) else { return }
            feature = .backlight
            function = 1
            args = data
        case .pressure(let i, let value):
            guard model.forceBounds[i]?.contains(value) == true else { return }
            feature = .pressure
            function = 3
            args = [UInt8(i), UInt8(value >> 8), UInt8(value & 255)]
        case .haptic(let value):
            guard let haptic = model.haptic, (0...100).contains(value) else { return }
            feature = .haptic
            function = 2
            args = [value == 0 ? haptic[0] & ~1 : haptic[0] | 1, value == 0 ? haptic[1] : UInt8(value)]
        case .play(let code):
            guard let haptic = model.haptic, haptic[0] & 1 != 0, model.waveforms.contains(code) else { return }
            feature = .haptic
            function = 4
            args = [UInt8(code)]
        case .ratchet(let enabled): args = [enabled ? 2 : 1, 0]
        case .threshold(let threshold):
            guard (1...50).contains(threshold) else { return }
            args = [0, threshold == 50 ? 255 : UInt8(threshold)]
        case .torque(let torque):
            guard model.adjustableTorque, (1...100).contains(torque) else { return }
            args = [0, 0, UInt8(torque)]
        }
        guard let index = indexes[feature] else { return }
        model.busy = true
        model.status = "写入并回读…"
        update(model)
        send(index, function, args) { [weak self] data in
            guard let self else { return }
            if data == nil { model.status = "设备未确认写入，请刷新" }
            else {
                model.status = "已连接"
            }
            read(feature)
        }
    }

    private func profileUpdated(_ success: Bool) {
        model.status = success ? "已连接" : "未能切换板载配置，请确认设备状态"
        read(.profiles)
        read(.dpi)
        read(.rate)
        read(.extendedRate)
        read(.controls)
    }

    func send(_ index: UInt8, _ function: UInt8, _ args: [UInt8] = [], _ completion: @escaping ([UInt8]?) -> Void) {
        requests.append(Request(index: index, function: function, arguments: args, completion: completion))
        pump()
    }

    func pump(retry: Bool = false) {
        guard !stopped, packet.isEmpty, let request = requests.first else { return }
        serial &+= 1
        let stamp = serial
        packet = MouseHID.packet(address, request.index, request.function, UInt8(8 + serial % 8), request.arguments)
        let sent = write(packet)
        queue.asyncAfter(deadline: .now() + (sent ? 0.55 : 0.1)) { [weak self] in
            guard let self, !self.stopped, self.serial == stamp, !self.packet.isEmpty else { return }
            if !retry && self.packet[2] == 0 {
                self.packet = []
                self.pump(retry: true)
            } else { self.finish(nil) }
        }
    }

    static func writeReport(_ bytes: [UInt8], to device: IOHIDDevice) -> Bool {
        // IOKit stores the raw pointer, including for kIOReturnAborted.
        // Balance ownership at asynchronous completion or immediate failure.
        let payload = NSData(data: Data(bytes))
        let retained = Unmanaged.passRetained(payload)
        let result = IOHIDDeviceSetReportWithCallback(
            device, kIOHIDReportTypeOutput, 0x11, payload.bytes.assumingMemoryBound(to: UInt8.self),
            payload.length, 400, { context, _, _, _, _, _, _ in
                if let context { Unmanaged<NSData>.fromOpaque(context).release() }
            }, retained.toOpaque())
        if result != 0 { retained.release() }
        return result == 0
    }

    func receive(_ data: [UInt8]) {
        guard !stopped, data.count == 20,
              data[1] == address || (address == 255 && data[1] == 0) else { return }
        if let index = indexes[.controls], data[2] == index && data[3] == 0 {
            let active = Set(stride(from: 4, through: 10, by: 2).compactMap { model.assignments[MouseHID.word(data,$0)] })
            for n in extraHeld.subtracting(active) { button(n,false) }
            for n in active.subtracting(extraHeld) { button(n,true) }
            extraHeld = active
        }
        // REPROG_CONTROLS_V4 raw XY reports can replace Quartz mouseMoved
        // during an existing diversion. Never enable this mode ourselves.
        if held, model.usesGesture, data[0] == 0x11, data[2] == indexes[.controls], data[3] == 0x10 {
            let dx = Int16(truncatingIfNeeded: MouseHID.word(data, 4))
            let dy = Int16(truncatingIfNeeded: MouseHID.word(data, 6))
            if dx != 0 || dy != 0 { motion?(Double(dx), Double(dy)) }
            return
        }
        if model.usesGesture, let cid = model.gestureCID, let index = indexes[.controls],
           let pressed = MouseHID.gesturePressed(data, index: index, cid: cid) {
            if pressed != held {
                held = pressed
                button(5,pressed)
            }
        } else if MouseHID.matches(data, request: packet) {
            seenReply = true
            finish(data[2] == 255 ? nil : Array(data.dropFirst(4)))
        }
    }

    func finish(_ data: [UInt8]?) {
        let request = requests.removeFirst()
        // A silent receiver slot or non-HID++ interface must not receive the
        // full probe sequence. One root query is enough to establish presence.
        if !seenReply, request.index == 0, data == nil { requests.removeAll() }
        request.completion(data)
        packet = []
        if requests.isEmpty { model.busy = false }
        if requests.isEmpty, model.status == "正在探测…" {
            model.status = supported ? "已连接" : "未收到支持的 HID++ 功能，请检查输入监控权限"
        }
        // Some BLE devices appear before their control endpoint can accept requests.
        if requests.isEmpty, !supported, address == 255, retries < 2 {
            retries += 1
            queue.asyncAfter(deadline: .now() + Double(2 * retries)) { [weak self] in
                guard let self, !self.stopped, !self.supported else { return }
                self.model.status = "正在探测…"
                self.probe()
            }
        }
        if requests.isEmpty { update(model) }
        pump()
    }

    func stop(removed: Bool) {
        stopped = true
        for slot in extraHeld { button(slot,nil) }
        if !removed, let index = indexes[.controls] {
            for cid in model.assignments.keys {
                _ = write(MouseHID.packet(address,index,3,7,[UInt8(cid >> 8),UInt8(cid & 255),2,0,0]))
            }
        }
        if !removed, ownsGesture, let cid = model.gestureCID, let index = indexes[.controls] {
            _ = write(MouseHID.packet(address, index, 3, 7, [0, cid, 2, 0, 0]))
        }
        if held { held = false; button(5,nil) }
    }
}



private nonisolated final class MouseTransport: @unchecked Sendable {
    private static let io = DispatchQueue(label: "com.easy.EasyMacTool.logitech", qos: .userInitiated)
    private let queue = MouseTransport.io
    private var hasThumbRules = false
    private var closing = false
    private var manager: IOHIDManager?
    private var endpoints: [UInt: [LogiEndpoint]] = [:]
    private let notify: @MainActor @Sendable ([MouseHardware], String) -> Void
    private let motion: @MainActor @Sendable (Double, Double) -> Void
    private let output: @MainActor @Sendable (Int,Bool?) -> Void
    private var status = "正在等待罗技 HID++ 设备"
    private var pressed = [Int:Set<UUID>]()
    private var wheelDevice: UInt?

    // HID Button 3 is the wheel switch. Neither the scroll axis nor the
    // MagSpeed mode switch should feed a middle-button mapping.
    private func wheel(_ device: UInt, down: Bool?) {
        guard !closing else { return }
        if down == true {
            guard wheelDevice == nil else { return }
            wheelDevice = device
        } else {
            guard wheelDevice == device else { return }
            wheelDevice = nil
        }
        DispatchQueue.main.async { [output] in output(2, down) }
    }

    init(notify: @escaping @MainActor @Sendable ([MouseHardware], String) -> Void,
         motion: @escaping @MainActor @Sendable (Double, Double) -> Void,
         output: @escaping @MainActor @Sendable (Int,Bool?) -> Void) {
        self.notify = notify
        self.motion = motion
        self.output = output
    }

    func start() {
        queue.async { [self] in
            let m = IOHIDManagerCreate(kCFAllocatorDefault, 0)
            manager = m
            IOHIDManagerSetDeviceMatching(m, [kIOHIDVendorIDKey: 0x046D] as CFDictionary)
            let context = Unmanaged.passUnretained(self).toOpaque()
            IOHIDManagerRegisterDeviceMatchingCallback(m, { context, result, _, device in
                guard result == 0, let context else { return }
                Unmanaged<MouseTransport>.fromOpaque(context).takeUnretainedValue().add(device)
            }, context)
            IOHIDManagerRegisterDeviceRemovalCallback(m, { context, _, _, device in
                guard let context else { return }
                let owner = Unmanaged<MouseTransport>.fromOpaque(context).takeUnretainedValue()
                let key = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
                owner.wheel(key, down: nil)
                owner.endpoints.removeValue(forKey: key)?.forEach { $0.stop(removed: true) }
                owner.publish()
            }, context)
            // Observe the standard button without diverting it or changing
            // the device's HID++ reporting mode. Also works without HID++.
            IOHIDManagerSetInputValueMatching(m, [
                kIOHIDElementUsagePageKey: 9, kIOHIDElementUsageKey: 3
            ] as CFDictionary)
            IOHIDManagerRegisterInputValueCallback(m, { context, result, _, value in
                guard result == 0, let context else { return }
                guard let edge = MouseHID.wheelSwitch(value) else { return }
                let owner = Unmanaged<MouseTransport>.fromOpaque(context).takeUnretainedValue()
                owner.wheel(edge.device, down: edge.down)
            }, context)
            IOHIDManagerRegisterInputReportCallback(m, { context, result, sender, type, reportID, buffer, size in
                guard result == 0, let sender, let context, type == kIOHIDReportTypeInput,
                      reportID == 0x11, size == 20 || size == 19 else { return }
                let owner = Unmanaged<MouseTransport>.fromOpaque(context).takeUnretainedValue()
                guard let matches = owner.endpoints[UInt(bitPattern: sender)] else { return }
                var bytes = Array(UnsafeBufferPointer(start: buffer, count: size))
                if size == 19 { bytes.insert(0x11, at: 0) }
                for endpoint in matches { endpoint.receive(bytes) }
            }, context)
            IOHIDManagerSetDispatchQueue(m, queue)
            // The C context is borrowed. Keep it alive through the last queued callback.
            IOHIDManagerSetCancelHandler(m) { [self] in manager = nil }
            if IOHIDManagerOpen(m, 0) != 0 {
                status = "无法打开 HID，请检查系统设置中的输入监控权限"
            }
            IOHIDManagerActivate(m)
            publish()
        }
    }

    private func publish() {
        let devices = endpoints.values.flatMap { $0 }.filter { $0.supported || $0.address == 255 }
            .map(\.model).sorted { $0.name < $1.name }
        let message = devices.isEmpty ? status : "HID++ 设备 \(devices.count) 台"
        DispatchQueue.main.async { [notify] in notify(devices, message) }
    }

    private func add(_ device: IOHIDDevice) {
        let key = UInt(bitPattern: Unmanaged.passUnretained(device).toOpaque())
        guard !closing, endpoints[key] == nil else { return }
        func property(_ name: String) -> Any? { IOHIDDeviceGetProperty(device, name as CFString) }
        let size = property(kIOHIDMaxOutputReportSizeKey) as? Int ?? 0
        let usage = property(kIOHIDPrimaryUsagePageKey) as? Int ?? 0
        let product = property(kIOHIDProductIDKey) as? Int ?? 0
        let name = property(kIOHIDProductKey) as? String ?? "Logitech"
        let transport = property(kIOHIDTransportKey) as? String ?? ""
        let receiver = [0xC52B, 0xC532, 0xC548].contains(product)
        let pairs = property(kIOHIDDeviceUsagePairsKey) as? [[String: Any]] ?? []
        let hasVendorCollection = pairs.contains {
            let page = $0[kIOHIDDeviceUsagePageKey] as? Int ?? 0
            return page == 0xFF00 || page == 0xFF43
        }
        guard size >= 20, usage == 0xFF00 || usage == 0xFF43 || hasVendorCollection ||
                name.contains("MX Master") || name.contains("MX Keys") else { return }
        let slots: [UInt8] = receiver ? [1, 2, 3, 4, 5, 6] : [255]
        let serial = property(kIOHIDSerialNumberKey) as? String
        endpoints[key] = slots.map { slot in
            let id = UUID()
            let preference = "mouse.gesture.\(product).\(serial ?? name).\(slot)"
            // A receiver's slot can be reassigned to an unrelated mouse.
            let endpoint = LogiEndpoint(write: { LogiEndpoint.writeReport($0, to: device) }, address: slot, queue: queue,
                name: receiver ? "\(name) · 通道 \(slot)" : "\(name) · \(transport)",
                restore: receiver ? nil : UserDefaults.standard.object(forKey: preference) as? Bool,
                hasThumbRules: hasThumbRules,
                preference: { value in
                    if !receiver { UserDefaults.standard.set(value, forKey: preference) }
                },
                update: { [weak self] _ in self?.publish() },
                button: { [weak self] slot, down in
                    guard let self else { return }
                    let old = pressed[slot]?.isEmpty == false
                    if down == true { pressed[slot, default: []].insert(id) } else { pressed[slot]?.remove(id) }
                    let next = pressed[slot]?.isEmpty == false
                    if old != next { DispatchQueue.main.async { [output] in output(slot,down) } }
                })
            endpoint.motion = { [weak self] x, y in
                guard let self, pressed[5]?.contains(id) == true else { return }
                DispatchQueue.main.async { [motion] in motion(x, y) }
            }
            return endpoint
        }
        publish()
        endpoints[key]?.forEach { $0.probe() }
    }

    func updateThumbRules(_ active: Bool) {
        queue.async { [self] in
            guard !closing, active != hasThumbRules else { return }
            hasThumbRules = active
            endpoints.values.joined().forEach { $0.updateThumbRules(active) }
        }
    }

    func control(_ id: UUID, _ action: MouseControl) {
        queue.async { [self] in
            endpoints.values.joined().first { $0.model.id == id }?.set(action)
        }
    }

    func stop() {
        queue.async { [self] in
            guard let manager else { return }
            closing = true
            endpoints.values.joined().forEach { $0.stop(removed: false) }
            endpoints.removeAll()
            IOHIDManagerCancel(manager)
            IOHIDManagerClose(manager, 0)
        }
    }
}

@MainActor final class DeviceManager: ObservableObject {
    static let shared = DeviceManager()
    @Published private(set) var summary = "设备监听已暂停"
    @Published private(set) var devices: [MouseHardware] = []
    var onButton: (@MainActor (Int, Bool?) -> Void)?
    var hasThumbRules = false {
        didSet { if oldValue != hasThumbRules { transport?.updateThumbRules(hasThumbRules) } }
    }
    private var transport: MouseTransport?
    private var held = Set<Int>()
    private var generation: UInt = 0
    var active: Bool { transport != nil }

    func start() {
        guard transport == nil else { return }
        summary = "正在连接…"
        let stamp = generation
        let worker = MouseTransport(notify: { [weak self] devices, status in
            guard let self, generation == stamp else { return }
            self.devices = devices
            self.summary = status
        }, motion: { [weak self] x, y in
            guard let self, generation == stamp, held.contains(5) else { return }
            HotkeyManager.shared.vendorMotion(x, y)
        }, output: { [weak self] slot, down in
            guard let self, generation == stamp else { return }
            if down == true { held.insert(slot) } else { held.remove(slot) }
            onButton?(slot, down)
        })
        transport = worker
        worker.updateThumbRules(hasThumbRules)
        worker.start()
    }

    func stop() {
        generation &+= 1
        transport?.stop()
        transport = nil
        for slot in held { onButton?(slot,nil) }
        held.removeAll()
        devices = []
        summary = "设备监听已暂停"
    }

    func reconnect() {
        guard transport != nil else { return }
        stop()
        start()
    }

    func set(_ action: MouseControl, for id: UUID) { transport?.control(id, action) }
}

struct MouseDeviceSettingsView: View {
    @ObservedObject private var manager = DeviceManager.shared

    var body: some View {
        InputSettingsSection(title: "罗技硬件", icon: "computermouse") {
            HStack {
                Label(manager.summary, systemImage: "computermouse")
                Spacer()
                Button("重新连接") { manager.reconnect() }
                    .disabled(!manager.active)
            }
            Text("启用鼠标增强后，若无法读取设备，请在「系统设置 → 隐私与安全性 → 输入监控」允许 EasyMacTool，然后重新连接。")
                .font(.caption).foregroundStyle(.secondary)
        }
        ForEach(manager.devices) { device in
            MouseHardwareControls(device: device)
        }
    }
}

private struct MouseHardwareControls: View {
    let device: MouseHardware
    private func set(_ action: MouseControl) { DeviceManager.shared.set(action, for: device.id) }

    var body: some View {
        InputSettingsSection(title: device.name, icon: "dot.radiowaves.left.and.right") {
            HStack {
                Text(device.status)
                Spacer()
                if let level = device.battery { Label("\(level)%", systemImage: "battery.75percent") }
            }.foregroundStyle(.secondary)
            if device.gestureCID != nil {
                SettingsRowDivider()
                SettingsToggleRow(title: "拇指手势键 · 5 号键",
                    description: device.usesGesture
                        ? "正在接收拇指键事件。可在「按键与手势」设置单击和滑动动作。"
                        : "有启用的 5 号键规则时自动接收。手动选择优先，直连设备会记住选择。",
                    isOn: Binding(get: { device.usesGesture }, set: { set(.gesture($0)) }))
            }
            if !device.programmable.isEmpty {
                DisclosureGroup("可编程按键 · 本次连接") {
                    Text("先在按键与手势中为 6–31 号键创建规则。分配后该物理键的原有功能会暂停，断开时清除分配。").font(.caption).foregroundStyle(.secondary)
                    ForEach(device.programmable, id: \.self) { cid in
                        Picker(String(format:"CID %04X",cid),selection:Binding(
                            get: { device.assignments[cid] ?? 0 }, set: { set(.assign(cid,$0)) })) {
                            Text("设备默认").tag(0)
                            ForEach(6...31,id:\.self) { n in
                                Text("\(n) 号键").tag(n).disabled(device.assignments.values.contains(n) && device.assignments[cid] != n)
                            }
                        }
                    }
                }
            }
            if let dpi = device.dpi {
                if device.resolutions.isEmpty {
                    LabeledContent("当前 DPI", value: String(dpi))
                } else {
                    let values = device.resolutions
                    let index = values.firstIndex(of: dpi) ?? 0
                    Stepper("DPI　\(dpi)", value: Binding(get: { index },
                        set: { i in if values.indices.contains(i) { set(.dpi(values[i])) } }),
                        in: 0...(values.count - 1))
                }
            }
            if let wheel = device.wheel {
                SettingsToggleRow(title: "高分辨率滚轮", isOn: Binding(get: { wheel & 2 != 0 },
                                               set: { set(.highResolution($0)) }))
            }
            if let thumb = device.thumb {
                SettingsToggleRow(title: "拇指轮反向", isOn: Binding(get: { thumb[1] & 1 != 0 },
                                              set: { set(.invertThumb($0)) }))
            }
            if let ratchet = device.ratchet {
                SettingsToggleRow(title: "棘轮模式", isOn: Binding(get: { ratchet }, set: { set(.ratchet($0)) }))
            }
            if let threshold = device.threshold {
                Stepper("自动切换阈值　\(threshold == 50 ? "始终棘轮" : String(threshold))",
                        value: Binding(get: { threshold }, set: { set(.threshold($0)) }), in: 1...50)
            }
            if let torque = device.torque {
                Stepper("棘轮力度　\(torque)%", value: Binding(get: { torque }, set: { set(.torque($0)) }),
                        in: 1...100)
            }
            profileControls
            keyboardControls
            feedbackControls
            Text("仅显示设备已报告的功能。修改会直接写入硬件，关闭增强后设备可能保留设置。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .disabled(device.busy)
    }

    @ViewBuilder private var profileControls: some View {
        if let current = device.profile, !device.profiles.isEmpty {
            Picker("板载配置", selection: Binding(get: { current }, set: { set(.profile($0)) })) {
                Text("主机控制").tag(0)
                ForEach(device.profiles, id: \.self) { slot in
                    Text(slot > 255 ? "只读配置 \(slot & 255)" : "配置 \(slot)").tag(slot)
                }
            }
            Text("切换为板载配置可能覆盖按键、DPI 和回报率。").font(.caption).foregroundStyle(.secondary)
        }
        if let rate = device.rate, device.rates.contains(rate) {
            Picker("回报率", selection: Binding(get: { rate }, set: { set(.rate($0)) })) {
                ForEach(device.rates, id: \.self) { code in
                    let hz = device.extendedRate ? (125 << code) : (1000 / max(1, code))
                    Text("\(hz) Hz").tag(code)
                }
            }
        }
    }

    @ViewBuilder private var keyboardControls: some View {
        if let fn = device.fnSwapped {
            SettingsToggleRow(title: "优先使用多媒体键（Fn 反转）", isOn: Binding(get: { fn }, set: { set(.fn($0)) }))
        }
        if let state = device.backlight {
            let mode = Int(state[1] >> 3 & 3)
            let value = state[0] == 0 ? -1 : mode
            let brightness = Int(state[5])
            Picker("键盘背光", selection: Binding(get: { value }, set: {
                set(.backlight(mode: $0, level: brightness))
            })) {
                Text("关闭").tag(-1)
                if mode == 0 { Text("开启").tag(0) }
                if mode == 1 || state[2] & 8 != 0 { Text("自动").tag(1) }
                if mode == 2 { Text("定时").tag(2) }
                if mode == 3 || state[2] & 32 != 0 { Text("手动").tag(3) }
            }
            if value == 3, let limit = device.maxBrightness, brightness <= limit {
                Stepper("背光亮度　\(brightness)", value: Binding(get: { brightness },
                        set: { set(.backlight(mode: 3, level: $0)) }), in: 0...limit)
            }
        }
    }

    @ViewBuilder private var feedbackControls: some View {
        ForEach(device.force.keys.sorted(), id: \.self) { number in
            if let range = device.forceBounds[number], let value = device.force[number] {
                Stepper("按键 \(number + 1) 触发压力　\(value)", value: Binding(get: { value },
                    set: { set(.pressure(number, $0)) }), in: range)
            }
        }
        if let state = device.haptic {
            let current = state[0] & 1 == 0 ? 0 : Int(state[1])
            Picker("触觉强度", selection: Binding(get: { current }, set: { set(.haptic($0)) })) {
                ForEach(Array(Set([0, 25, 50, 75, 100, current])).sorted(), id: \.self) { value in
                    Text(value == 0 ? "关闭" : "\(value)%").tag(value)
                }
            }
            if current > 0 && !device.waveforms.isEmpty {
                Menu("测试触觉反馈") {
                    ForEach(device.waveforms, id: \.self) { id in
                        Button("波形 \(id)") { set(.play(id)) }
                    }
                }
            }
        }
    }
}
