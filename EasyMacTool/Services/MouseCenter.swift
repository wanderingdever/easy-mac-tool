import AppKit
import Combine

@MainActor
final class MouseCenter: ObservableObject {
    static let shared = MouseCenter()
    // 存储键改名时必须保留旧位置的数据：旧键与磁盘镜像都参与读取，任何一次
    // 写入前先把当前可用的配置留成恢复点，避免升级或偏好域重建时静默丢配置。
    private let storage = "input.settings.v2"
    private let backup = "input.previous.v2"
    private let legacy = "input.settings.v1"
    private static let folder = AppData.input
    private static let mirror = folder.appendingPathComponent("input.json")
    private static let mirrorBackup = folder.appendingPathComponent("input.previous.json")
    private var subscriptions = Set<AnyCancellable>()
    private var connected = false
    private var lastRecovery = 0.0
    private var failures = 0
    private var watch = InputActivityWatch()
    private var running = false
    @Published var config = MouseConfiguration() {
        didSet {
            guard oldValue != config else { return }
            persist(config)
            publish()
        }
    }
    @Published var message = ""
    @Published private(set) var lastPanelState = "尚未触发"
    func reportPanel(_ state: String) {
        lastPanelState = Date.now.formatted(date: .omitted, time: .standard) + " · " + state
    }
    @Published private(set) var lastMouseAction = "尚未触发"
    @Published var stats = InputHealthMonitor.Stats()
    @Published var status = "未启用"
    @Published var eventRate = 0
    private var measuredAt = 0.0
    @Published var recoveryCount = 0
    @Published var foreground = ""
    @Published var conflicts = ""
    var canRestore: Bool { previousData != nil }
    private var previousData: Data? {
        let defaults = ModuleStore.shared
        return defaults.data(forKey: backup)
            ?? defaults.data(forKey: "input.previous.v1")
            ?? (try? Data(contentsOf: Self.mirrorBackup))
    }

    private init() {
        let defaults = ModuleStore.shared
        let current = defaults.data(forKey: storage)
        let decoded = current.flatMap { try? MouseConfiguration.decode($0) }
        var value = decoded
        var source = current
        var fromMirror = false
        if value == nil {
            // 当前键读不到或解不开（偏好域被重建、存储键变更、旧配置缺字段）：
            // 优先使用最近的磁盘镜像，再尝试旧键和上次备份。
            let candidates: [(mirror: Bool, bytes: Data?)] = [
                (true, try? Data(contentsOf: Self.mirror)),
                (false, defaults.data(forKey: legacy)),
                (true, previousData)
            ]
            for candidate in candidates {
                guard let bytes = candidate.bytes,
                      let restored = try? MouseConfiguration.decode(bytes) else { continue }
                value = restored
                source = bytes
                fromMirror = candidate.mirror
                break
            }
        }
        var loaded = value ?? MouseConfiguration()
        let missing = current == nil
        let damaged = current != nil && decoded == nil
        if damaged { defaults.set(current, forKey: "input.unreadable") }
        if missing || damaged {
            if value != nil, let source { keep(source) }
            if missing, !defaults.bool(forKey: "input.nativeThumbSwipe.v1") {
                _ = loaded.migrateThumbSwipe()
                defaults.set(true, forKey: "input.nativeThumbSwipe.v1")
            }
            // 从镜像恢复的配置已经包含迁移结果，不再重复插入径向规则。
            if missing, !fromMirror {
                let layout = AppSettings.shared
                let legacyEnabled = layout.windowLayoutEnabled && layout.windowLayoutRadialEnabled
                loaded.migrateRadialMenu(enabled: legacyEnabled || defaults.data(forKey: "appSettings.v1") == nil)
            }
            persist(loaded)
            if damaged, value == nil { message = "配置读取失败，已暂停。原数据保存在 input.unreadable。" }
            if value != nil { message = "已从本机备份恢复鼠标与键盘配置。" }
        } else if let data = try? JSONEncoder().encode(loaded) {
            Self.write(data, to: Self.mirror)
        }
        config = loaded
    }

    private func persist(_ value: MouseConfiguration) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        ModuleStore.shared.set(data, forKey: storage)
        Self.write(data, to: Self.mirror)
    }

    private func keep(_ data: Data) {
        ModuleStore.shared.set(data, forKey: backup)
        Self.write(data, to: Self.mirrorBackup)
    }

    private static func write(_ data: Data, to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    func start() {
        guard !running else { return }
        running = true
        let ws = NSWorkspace.shared
        ws.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in
                // Duplicate activation notifications must not reset an in-flight hold.
                guard let self, self.foreground != (ws.frontmostApplication?.bundleIdentifier ?? "") else { return }
                self.publish()
            }.store(in: &subscriptions)
        Timer.publish(every: 1, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            self?.checkHealth()
        }.store(in: &subscriptions)
        DeviceManager.shared.onButton = { button, down in HotkeyManager.shared.vendorButton(button, down: down) }
        publish()
    }

    func stop() {
        subscriptions.removeAll()
        running = false
        if connected { DeviceManager.shared.stop(); PhysicalKeyManager.shared.stop() }
        connected = false
    }

    func publish() {
        guard running else { return }
        let ws = NSWorkspace.shared
        let bundle = ws.frontmostApplication?.bundleIdentifier ?? ""
        if foreground != bundle { foreground = bundle }
        let manager = HotkeyManager.shared
        manager.input.configure(config, profile: config.resolve(bundle))
        manager.setInputEnabled(config.enabled)
        if config.enabled { DeviceManager.shared.hasThumbRules = config.hasThumbRules }
        if connected != config.enabled {
            watch = InputActivityWatch()
            connected = config.enabled
            if connected {
                status = "正在启动监听…"
                DeviceManager.shared.start()
                PhysicalKeyManager.shared.start()
            }
            else { DeviceManager.shared.stop(); PhysicalKeyManager.shared.stop(); status = "未启用" }
        }
    }

    func wake() {
        watch = InputActivityWatch()
        publish()
        if connected { DeviceManager.shared.reconnect(); PhysicalKeyManager.shared.reconnect() }
    }

    func rebuild() {
        guard config.enabled else { return }
        lastRecovery = ProcessInfo.processInfo.systemUptime
        recoveryCount += 1
        HotkeyManager.shared.restart()
        wake()
    }

    private func checkHealth() {
        guard config.enabled else { return }
        let manager = HotkeyManager.shared
        let uptime = ProcessInfo.processInfo.systemUptime
        let next = manager.input.health.stats
        let excluded = config.resolve(foreground).disabled
        let flowing = watch.check(cursor: NSEvent.mouseLocation, count: next.events,
                                  suspended: excluded || manager.isRecording || !AccessibilityChecker.isTrusted)
        if uptime > measuredAt { eventRate = Int((Double(next.movements - stats.movements)/(uptime - measuredAt)).rounded()) }
        measuredAt = uptime
        stats = next
        if !AccessibilityChecker.isTrusted { status = "需要辅助功能权限"; return }
        let alive = flowing && manager.isTapHealthy && stats.heart > 0 && uptime - stats.heart < 2
        if alive {
            failures = 0
            status = excluded ? "当前应用已排除" : "监听正常"
        } else {
            status = "正在恢复事件监听"
            if uptime - lastRecovery >= min(30, pow(2.0,Double(min(5,failures)))) {
                lastRecovery = uptime
                failures += 1
                recoveryCount += 1
                manager.restart()
            }
        }
        let tools = ["BetterMouse", "Logi Options+", "Mos", "SteerMouse", "Mac Mouse Fix", "LinearMouse"]
        let matches = NSWorkspace.shared.runningApplications.compactMap(\.localizedName).filter(tools.contains)
        conflicts = matches.joined(separator: "、")
    }

    func replace(_ new: MouseConfiguration) {
        if let data = try? JSONEncoder().encode(config) { keep(data) }
        config = new
        message = "已保存，原配置可恢复。"
    }

    func restore() {
        guard let bytes = previousData,
              let previous = try? MouseConfiguration.decode(bytes) else { message = "备份不可用"; return }
        replace(previous)
        message = "已恢复上一份配置。"
    }

    func radialOpened(_ rule: MouseRule) {
        lastMouseAction = "\(rule.label) → 径向菜单"
    }

    func perform(_ rule: MouseRule, at point: CGPoint) {
        guard config.enabled else { return }
        if rule.trigger != .key {
            lastMouseAction = "\(rule.button) 号键 · \(rule.trigger.rawValue) → \(rule.action == .switcher ? rule.panelTitle : (rule.switchesApplications ? "系统 ⌘Tab" : rule.action.title))"
        }
        if rule.focus { Self.raise(at: point) }
        if rule.switchesApplications || rule.action == .missionControl {
            HotkeyManager.shared.dismissForSystemAction()
        }
        switch rule.action {
        case .switcher: HotkeyManager.shared.mouseSwitch(rule.panelBehavior)
        case .clipboard: HotkeyManager.shared.onEvent?(.clipboard)
        case .none,.pan,.twoFingerScroll: break
        default: ActionDispatcher.perform(rule.action, key: rule.key, flags: rule.flags, app: rule.app)
        }
    }

    // Resolve the top visible window off the event thread. Skip overlays and desktop layers.
    static func raise(at point: CGPoint) {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly,.excludeDesktopElements], kCGNullWindowID)
            as? [[String:Any]] else { return }
        for item in list {
            guard item[kCGWindowLayer as String] as? Int == 0,
                  let bounds = item[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.contains(point),
                  let pid = item[kCGWindowOwnerPID as String] as? pid_t else { continue }
            if let app = NSRunningApplication(processIdentifier: pid), !app.isActive { app.activate() }
            return
        }
    }
}

/// A stationary cursor is not a failure. Require movement in two consecutive
/// sampling intervals without a single mouse event before asking for repair.
nonisolated struct InputActivityWatch {
    private var point: CGPoint?
    private var lastCount = 0
    private var misses = 0

    mutating func check(cursor: CGPoint, count: Int, suspended: Bool) -> Bool {
        defer { point = suspended ? nil : cursor; lastCount = count }
        guard !suspended, let point, point != cursor, count == lastCount else {
            misses = 0
            return true
        }
        misses += 1
        return misses < 2
    }
}
