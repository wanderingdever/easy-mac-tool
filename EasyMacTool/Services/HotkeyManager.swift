import AppKit
import Combine
import CoreGraphics
import os

/// High-level hotkey events the rest of the app reacts to.
enum HotkeyEvent {
    case open(ShortcutConfig)  // first press of a configured shortcut key combo
    case openMousePanel(ShortcutConfig)
    case next                  // subsequent forward cycle
    case prev                  // subsequent backward cycle
    case activate              // commit selection (Enter / modifier release)
    case cancel                // Esc
    case close                 // Cmd+Q while open
    case minimize              // Cmd+W while open
    case clipboard             // summon the clipboard history panel
    case layoutAction(WindowLayoutAction)  // a window-layout shortcut fired
    case capture(CaptureHotkeyAction)      // screenshot / recording / color picker / pin / merge
}

/// Virtual key codes (from Carbon/HIToolbook Events.h) — inlined to avoid the
/// Carbon framework dependency and keep the binary lean.
private enum VK {
    nonisolated static let tab: CGKeyCode = 0x30         // 48
    nonisolated static let `return`: CGKeyCode = 0x24    // 36
    nonisolated static let escape: CGKeyCode = 0x35      // 53
    nonisolated static let leftArrow: CGKeyCode = 0x7B   // 123
    nonisolated static let rightArrow: CGKeyCode = 0x7C  // 124
    nonisolated static let downArrow: CGKeyCode = 0x7D   // 125
    nonisolated static let upArrow: CGKeyCode = 0x7E     // 126
    nonisolated static let q: CGKeyCode = 0x0C           // 12
    nonisolated static let w: CGKeyCode = 0x0D           // 13
}

/// Global because the event-tap callback is nonisolated and reads this mirror
/// directly under its own lock.
/// Thread-safe mirror of the minimal routing state the background tap thread
/// reads. Written only on the main thread; read by the tap thread under lock.
/// This lets the tap decide "is this event interesting?" with pure math and no
/// main-thread round trip, so ordinary keys never block on (or freeze with) the
/// main run loop.
private final class RouteMirror: @unchecked Sendable {
    private let lock = NSLock()
    /// True while a switcher session is open *or in flight* (shortcut pressed,
    /// panel not yet shown). The tap must keep routing key/flags events to the
    /// main thread during that window so release detection (flick) still works.
    private nonisolated(unsafe) var _sessionActive = false
    private nonisolated(unsafe) var _speculativeSessionDeadline: UInt64?
    private nonisolated(unsafe) var _clipboardEnabled = false
    private nonisolated(unsafe) var _clipboardKeyCode: CGKeyCode = 0
    private nonisolated(unsafe) var _clipboardMods: CGEventFlags = []
    private nonisolated(unsafe) var _switcherEnabled = false
    private nonisolated(unsafe) var _switcherCombos: [(keyCode: CGKeyCode, mods: CGEventFlags)] = []
    private nonisolated(unsafe) var _layoutEnabled = false
    private nonisolated(unsafe) var _layoutCombos: [(keyCode: CGKeyCode, mods: CGEventFlags, action: WindowLayoutAction)] = []
    private nonisolated(unsafe) var _captureCombos: [(keyCode: CGKeyCode, mods: CGEventFlags, action: CaptureHotkeyAction)] = []
    private nonisolated(unsafe) var _switcherPermissionsReady = false
    private nonisolated(unsafe) var _layoutPermissionReady = false
    private nonisolated(unsafe) var _syntheticMarker: Int64 = 0

    nonisolated init() {}

    nonisolated var sessionActive: Bool {
        lock.lock(); defer { lock.unlock() }
        if let deadline = _speculativeSessionDeadline,
           DispatchTime.now().uptimeNanoseconds >= deadline {
            _sessionActive = false
            _speculativeSessionDeadline = nil
        }
        return _sessionActive
    }
    nonisolated var syntheticMarker: Int64 { lock.lock(); defer { lock.unlock() }; return _syntheticMarker }

    nonisolated var clipboardEnabled: Bool { lock.lock(); defer { lock.unlock() }; return _clipboardEnabled }
    /// (keyCode, modifiers) or nil when disabled.
    nonisolated var clipboardCombo: (keyCode: CGKeyCode, mods: CGEventFlags)? {
        lock.lock(); defer { lock.unlock() }
        return _clipboardEnabled ? (_clipboardKeyCode, _clipboardMods) : nil
    }
    nonisolated var switcherEnabled: Bool { lock.lock(); defer { lock.unlock() }; return _switcherEnabled }
    nonisolated var switcherCombos: [(keyCode: CGKeyCode, mods: CGEventFlags)] {
        lock.lock(); defer { lock.unlock() }; return _switcherCombos
    }
    nonisolated var layoutEnabled: Bool { lock.lock(); defer { lock.unlock() }; return _layoutEnabled }
    nonisolated var layoutCombos: [(keyCode: CGKeyCode, mods: CGEventFlags, action: WindowLayoutAction)] {
        lock.lock(); defer { lock.unlock() }; return _layoutCombos
    }
    nonisolated var captureCombos: [(keyCode: CGKeyCode, mods: CGEventFlags, action: CaptureHotkeyAction)] {
        lock.lock(); defer { lock.unlock() }; return _captureCombos
    }
    nonisolated var switcherPermissionsReady: Bool { lock.lock(); defer { lock.unlock() }; return _switcherPermissionsReady }
    nonisolated var layoutPermissionReady: Bool { lock.lock(); defer { lock.unlock() }; return _layoutPermissionReady }

    nonisolated func setSessionActive(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        _sessionActive = value
        _speculativeSessionDeadline = nil
    }
    nonisolated func beginSpeculativeSession(timeoutNanoseconds: UInt64) {
        lock.lock(); defer { lock.unlock() }
        _sessionActive = true
        _speculativeSessionDeadline = DispatchTime.now().uptimeNanoseconds &+ timeoutNanoseconds
    }
    nonisolated func refreshSpeculativeSession(timeoutNanoseconds: UInt64) {
        lock.lock(); defer { lock.unlock() }
        guard _sessionActive, _speculativeSessionDeadline != nil else { return }
        _speculativeSessionDeadline = DispatchTime.now().uptimeNanoseconds &+ timeoutNanoseconds
    }
    nonisolated func setSyntheticMarker(_ value: Int64) { lock.lock(); defer { lock.unlock() }; _syntheticMarker = value }

    nonisolated func setClipboard(enabled: Bool, keyCode: CGKeyCode, modifiers: CGEventFlags) {
        lock.lock(); defer { lock.unlock() }
        _clipboardEnabled = enabled
        _clipboardKeyCode = keyCode
        _clipboardMods = modifiers
    }
    nonisolated func setSwitcher(enabled: Bool, combos: [(keyCode: CGKeyCode, mods: CGEventFlags)]) {
        lock.lock(); defer { lock.unlock() }
        _switcherEnabled = enabled
        _switcherCombos = combos
    }
    nonisolated func setLayout(enabled: Bool, combos: [(keyCode: CGKeyCode, mods: CGEventFlags, action: WindowLayoutAction)]) {
        lock.lock(); defer { lock.unlock() }
        _layoutEnabled = enabled
        _layoutCombos = combos
    }
    nonisolated func setCapture(combos: [(keyCode: CGKeyCode, mods: CGEventFlags, action: CaptureHotkeyAction)]) {
        lock.lock(); defer { lock.unlock() }
        _captureCombos = combos
    }
    nonisolated func setPermissions(switcherReady: Bool, layoutReady: Bool) {
        lock.lock(); defer { lock.unlock() }
        _switcherPermissionsReady = switcherReady
        _layoutPermissionReady = layoutReady
    }
}

/// The tap callback must return immediately. This immutable payload is the only
/// event data sent to the main actor, so no CGEvent object or thread-affine
/// framework state crosses the queue boundary.
private struct RoutedEvent: Sendable {
    let type: UInt32
    let keyCode: UInt16
    let flags: UInt64
    let isAutorepeat: Bool
}

nonisolated struct RecorderKey: Sendable {
    let keyCode: CGKeyCode
    let flags: UInt64
    let isModifier: Bool
}

/// Tap-thread routing. Keep matching releases and repeats private even after
/// the UI commits a shortcut on the first key down.
nonisolated struct RecordingGate: Sendable {
    enum Decision: Equatable {
        case normal, consume, deliver(UUID)
    }

    static let timeout: TimeInterval = 10
    private var deadline = ContinuousClock.Instant.now
    var session: UUID? {
        didSet { if session != nil { deadline = .now + .seconds(Self.timeout) } }
    }
    private var held = Set<CGKeyCode>()

    mutating func route(_ type: CGEventType, key: CGKeyCode, repeated: Bool) -> Decision {
        // Fail open even if the main run loop cannot service its timer.
        if session != nil && ContinuousClock.now >= deadline { session = nil }
        if type == .keyUp {
            return held.remove(key) != nil ? .consume : .normal
        }
        if type == .keyDown {
            if repeated { return held.contains(key) || session != nil ? .consume : .normal }
            // A fresh press also recovers from a lost release.
            if session == nil { held.remove(key) } else { held.insert(key) }
        }
        guard let session else { return .normal }
        return .deliver(session)
    }
}

/// Owns the `CGEventTap` that intercepts the system Cmd+Tab and routes semantic
/// events to `onEvent`.
///
/// The tap runs on its own dedicated thread (not the main run loop). A live
/// `.defaultTap` makes the WindowServer hold every keystroke in the login
/// session until the callback returns, so a main-thread stall would freeze
/// typing system-wide. The callback therefore does only pure-math routing off a
/// lock-protected mirror and hands matched events to the main thread via a
/// asynchronous hop; ordinary keys are passed straight through without waiting.
@MainActor
final class HotkeyManager {
    static let shared = HotkeyManager()
    nonisolated private static let logger = Logger(subsystem: "com.easymactool", category: "HotkeyManager")
    nonisolated private static let routeMirror = RouteMirror()

    nonisolated let input = InputRouter()
    private nonisolated(unsafe) var extendedMask = false
    private nonisolated(unsafe) var keyboardMenu = RadialKeyTrigger.none

    func setInputEnabled(_ enabled: Bool) {
        let changed = lifecycleLock.withLock {
            let changed = extendedMask != enabled
            extendedMask = enabled
            return changed && tapThread != nil
        }
        if changed { restart() }
    }

    // CoreFoundation executes these blocks on the event tap thread. An
    // inferred @MainActor block traps there under Swift 6 isolation checks.
    nonisolated static func enqueueOnTap(_ loop: CFRunLoop, _ work: @escaping @Sendable () -> Void) {
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue, work)
        CFRunLoopWakeUp(loop)
    }

    func vendorButton(_ button: Int, down: Bool?) {
        guard let loop = lifecycleLock.withLock({ tapRunLoop }), !isRecording,
              let sample = CGEvent(source: nil) else { return }
        let point = sample.location
        let flags = sample.flags
        Self.enqueueOnTap(loop) { [input] in
            input.vendor(button, down: down, point: point, flags: flags)
        }
    }

    func vendorMotion(_ dx: Double, _ dy: Double) {
        guard !isRecording, let loop = lifecycleLock.withLock({ tapRunLoop }) else { return }
        Self.enqueueOnTap(loop) { [input] in input.vendorMotion(dx, dy) }
    }

    static func mousePanelShortcut(_ shortcuts: [ShortcutConfig], behavior: ShortcutConfig.ReleaseBehavior = .hold) -> ShortcutConfig? {
        guard var shortcut = shortcuts.first(where: { $0.keyCode == VK.tab && $0.modifiers == .maskAlternate })
                ?? shortcuts.first(where: { !$0.isUnset }) else { return nil }
        shortcut.releaseBehavior = behavior
        return shortcut
    }

    func mouseSwitch(_ behavior: ShortcutConfig.ReleaseBehavior) {
        guard !isRecording else { return }
        guard let settings, settings.windowSwitcherEnabled,
              let shortcut = Self.mousePanelShortcut(settings.shortcuts, behavior: behavior) else {
            MouseCenter.shared.message = "请先启用窗口切换并设置快捷键，或选择系统 ⌘Tab。"
            return
        }
        if isSwitcherOpen {
            setActiveShortcut(shortcut, mouseHold: behavior == .hold)
        }
        guard let onEvent else { return }
        Self.dispatchMousePanel(shortcut, visible: isSwitcherOpen, send: onEvent)
    }

    static func dispatchMousePanel(_ shortcut: ShortcutConfig, visible: Bool, send: (HotkeyEvent) -> Void) {
        // Click rules fire on mouse-up. There will be no keyboard modifier release.
        // The coordinator queues activation while the window list is loading.
        if !visible { send(.openMousePanel(shortcut)) }
        if shortcut.releaseBehavior == .focus { send(.activate) }
        else if visible { send(.next) }
    }

    func dismissForSystemAction() {
        if isSwitcherOpen || activeShortcut != nil { onEvent?(.cancel) }
    }

    /// Marks synthetic events this app posts (clipboard paste), so the tap can
    /// skip them and never re-enter on its own output. "EAST".
    nonisolated static let syntheticMarker: Int64 = 0x4541_5354

    /// Restrict to the modifier bits we care about (drop non-modifier flags).
    nonisolated private static let modifierMask = CGEventFlags(rawValue: ModifierBits.deviceMask)
    nonisolated private static let speculativeSessionTimeoutNanoseconds: UInt64 = 2_000_000_000

    /// Set by `AppCoordinator`. Invoked from the main thread (via handle).
    var onEvent: (@MainActor (HotkeyEvent) -> Void)?

    /// The live `AppSettings` — read at event time so config edits take effect
    /// without restarting the event tap.
    var settings: AppSettings? {
        didSet {
            guard let settings else { return }
            syncRouteMirror()
            bindSettings(settings)
        }
    }

    /// True iff the switcher overlay is currently on screen.
    var isSwitcherOpen: Bool {
        switcherPanel?.isVisible ?? false
    }

    /// 由 OverlayPanelController.init 注册，供 isSwitcherOpen 查询。
    private weak var switcherPanel: OverlayPanel?

    private nonisolated let recordingGate = OSAllocatedUnfairLock(initialState: RecordingGate())
    private var recordingID: UUID?
    private var receiveKey: ((RecorderKey) -> Void)?
    private var localRecorder: Any?
    private var recordingObservers: [NSObjectProtocol] = []
    private var recordingTimeout: Timer?
    var isRecording: Bool { recordingID != nil }

    /// The shortcut whose key combo opened the switcher, so we can detect its
    /// hold-modifier release and apply the configured release behavior.
    internal private(set) var activeShortcut: ShortcutConfig?

    /// Thread lifecycle state. Only touched under `lifecycleLock`; the tap
    /// thread reads/writes its own run loop fields there too.
    private nonisolated let lifecycleLock = NSLock()
    private nonisolated(unsafe) var tap: CFMachPort?
    private nonisolated(unsafe) var runLoopSource: CFRunLoopSource?
    private nonisolated(unsafe) var tapRunLoop: CFRunLoop?
    private nonisolated(unsafe) var tapThread: Thread?
    private nonisolated(unsafe) var shouldStopTapThread = false
    private nonisolated(unsafe) var pendingStartAfterStop = false

    private var cancellables = Set<AnyCancellable>()

    private init() {
        Self.routeMirror.setSyntheticMarker(Self.syntheticMarker)
    }

    /// 注册切换器面板，供 isSwitcherOpen 计算属性查询。
    func setSwitcherPanel(_ panel: OverlayPanel) {
        switcherPanel = panel
        updateSessionMirror()
    }

    /// 设置当前打开切换器的快捷键。由 AppCoordinator.openSwitcher 调用。
    private(set) var mousePanelHeld = false

    func setActiveShortcut(_ shortcut: ShortcutConfig?, mouseHold: Bool = false) {
        mousePanelHeld = mouseHold && shortcut?.releaseBehavior == .hold
        activeShortcut = shortcut
        updateSessionMirror()
    }

    /// 切换器面板实际显示/隐藏后同步镜像（由 OverlayPanelController 调用）。
    func syncSwitcherVisibility() {
        updateSessionMirror()
    }

    /// Called by `OverlayPanelController` when the switcher closes.
    func resetActiveShortcut() {
        setActiveShortcut(nil)
    }

    /// 同步镜像.sessionActive：会话「进行中或已打开」即需要主线程路由。
    private func updateSessionMirror() {
        Self.routeMirror.setSessionActive(activeShortcut != nil || isSwitcherOpen)
    }

    func beginRecording(receive: @escaping (RecorderKey) -> Void,
                        cancel: @escaping () -> Void) -> UUID? {
        guard !isRecording, NSApp.isActive, let window = NSApp.keyWindow else { return nil }
        let id = UUID()
        recordingID = id
        resetActiveShortcut()
        receiveKey = { [weak window] key in
            guard let window, window.isKeyWindow, NSApp.isActive else { cancel(); return }
            if !key.isModifier && key.keyCode == VK.escape { cancel() } else { receive(key) }
        }
        recordingGate.withLock { $0.session = id }
        if let loop = lifecycleLock.withLock({ tapRunLoop }) {
            Self.enqueueOnTap(loop) { [input] in input.reset() }
        }

        // Local-only events and fallback when Accessibility is unavailable.
        localRecorder = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, recordingID == id else { return event }
            let modifier = event.type == .flagsChanged
            if modifier && isTapHealthy { return event }
            if modifier || !event.isARepeat {
                receiveKey?(RecorderKey(keyCode: event.keyCode, flags: UInt64(event.modifierFlags.rawValue),
                                        isModifier: modifier))
            }
            return modifier ? event : nil
        }
        let finish: @MainActor @Sendable () -> Void = { [weak self] in
            guard self?.recordingID == id else { return }
            cancel()
        }
        for (name, object) in [(NSWindow.didResignKeyNotification, window as AnyObject),
                               (NSWindow.willCloseNotification, window),
                               (NSApplication.willResignActiveNotification, NSApp as AnyObject)] {
            recordingObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: object, queue: .main
            ) { _ in MainActor.assumeIsolated { finish() } })
        }
        let timeout = Timer(timeInterval: RecordingGate.timeout, repeats: false) { _ in
            MainActor.assumeIsolated { finish() }
        }
        RunLoop.main.add(timeout, forMode: .common)
        recordingTimeout = timeout
        return id
    }

    func endRecording(_ id: UUID) {
        guard recordingID == id else { return }
        recordingGate.withLock { $0.session = nil }
        recordingID = nil
        receiveKey = nil
        if let localRecorder { NSEvent.removeMonitor(localRecorder) }
        localRecorder = nil
        recordingObservers.forEach { NotificationCenter.default.removeObserver($0) }
        recordingObservers.removeAll()
        recordingTimeout?.invalidate()
        recordingTimeout = nil
    }

    /// 把当前 settings 的快捷键路由信息同步进镜像（tap 线程只读）。
    func syncRouteMirror() {
        guard let settings else { return }
        Self.routeMirror.setSyntheticMarker(Self.syntheticMarker)
        let clipboard = settings.clipboardShortcut
        Self.routeMirror.setClipboard(enabled: settings.clipboardCapturingEnabled && !clipboard.isUnset,
                                 keyCode: clipboard.keyCode,
                                 modifiers: clipboard.modifiers)
        Self.routeMirror.setSwitcher(enabled: settings.windowSwitcherEnabled,
                                combos: settings.shortcuts.filter { !$0.isUnset }.map { ($0.keyCode, $0.modifiers) })
        Self.routeMirror.setLayout(enabled: settings.windowLayoutEnabled,
                              combos: settings.windowLayoutShortcuts.filter { !$0.isUnset }.map { ($0.keyCode, $0.modifiers, $0.action) })
        let nextMenu: RadialKeyTrigger = settings.windowLayoutEnabled && settings.windowLayoutRadialEnabled
            ? settings.windowLayoutRadialKeyTrigger : .none
        lifecycleLock.withLock {
            if keyboardMenu != nextMenu {
                keyboardMenu = nextMenu
                if let loop = tapRunLoop {
                    Self.enqueueOnTap(loop) { [input] in input.setKeyboardTrigger(nextMenu) }
                }
            }
        }
        let missing = AccessibilityChecker.missingPermissions
        let recordingActive = RecordingController.shared.isActive
        let screenRecordingAllowed = !missing.contains(.screenRecording)
        let capture = settings.captureSettings
        let captureCombos = CaptureHotkeyAction.allCases.compactMap { action -> (CGKeyCode, CGEventFlags, CaptureHotkeyAction)? in
            guard let combo = capture.routableShortcut(for: action,
                                                        screenRecordingAllowed: screenRecordingAllowed,
                                                        recordingActive: recordingActive) else { return nil }
            return (combo.keyCode, combo.modifiers, action)
        }
        Self.routeMirror.setCapture(combos: captureCombos)
        Self.routeMirror.setPermissions(switcherReady: missing.isEmpty,
                                        layoutReady: !missing.contains(.accessibility))
    }

    private func bindSettings(_ settings: AppSettings) {
        cancellables.removeAll()
        // @Published emits during willSet. Read the complete settings after the
        // setter returns, including the single write for a recorded key combo.
        Publishers.MergeMany([
            settings.$clipboardCapturingEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.$clipboardShortcut.map { _ in () }.eraseToAnyPublisher(),
            settings.$windowSwitcherEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.$shortcuts.map { _ in () }.eraseToAnyPublisher(),
            settings.$windowLayoutEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.$windowLayoutRadialEnabled.map { _ in () }.eraseToAnyPublisher(),
            settings.$windowLayoutRadialKeyTrigger.map { _ in () }.eraseToAnyPublisher(),
            settings.$windowLayoutShortcuts.map { _ in () }.eraseToAnyPublisher(),
            settings.$captureSettings.map { _ in () }.eraseToAnyPublisher(),
        ])
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.syncRouteMirror() }
        .store(in: &cancellables)
    }

    func start() {
        // 若 machPort 已存在但 tap 已被系统禁用（睡眠唤醒、锁屏、长时间运行等），
        // 先 stop 清理旧资源再重建。
        let existingTap = lifecycleLock.withLock { tap }
        if let port = existingTap, !CGEvent.tapIsEnabled(tap: port) {
            stop()
        }
        let thread = lifecycleLock.withLock { () -> Thread? in
            if tapThread != nil {
                if shouldStopTapThread { pendingStartAfterStop = true }
                return nil
            }
            shouldStopTapThread = false
            pendingStartAfterStop = false
            let t = Thread { [weak self] in self?.runEventTap() }
            t.name = "EasyMacTool Hotkey"
            t.qualityOfService = .userInteractive
            tapThread = t
            return t
        }
        thread?.start()
    }

    func stop() {
        let snapshot = lifecycleLock.withLock { () -> (runLoop: CFRunLoop?, threadExists: Bool) in
            shouldStopTapThread = true
            pendingStartAfterStop = false
            // P2: tapEnable 纳入锁内——原先在锁外对 snapshot.tap 禁用，与
            // start() 重建路径（tap 线程内 tap = port 后立即 tapEnable(true)）
            // 存在并发窗口：stop 锁外读到旧引用后，线程可能已换上新 tap 并
            // 启用，锁外禁用会误伤新会话。锁内操作保证与 tap 状态读写互斥。
            // 必须先禁用再 invalidate，彻底释放 system-level CGEventTap 资源。
            if let port = tap {
                CGEvent.tapEnable(tap: port, enable: false)
            }
            return (tapRunLoop, tapThread != nil)
        }
        if let runLoop = snapshot.runLoop {
            // 从外部停止 run loop，绝不 join——停止与 tap 线程正在主线程上的工作
            // 之间不会互相死锁。
            Self.enqueueOnTap(runLoop) { CFRunLoopStop(CFRunLoopGetCurrent()) }
        } else if !snapshot.threadExists {
            lifecycleLock.withLock {
                shouldStopTapThread = false
                tapThread = nil
            }
        }
    }

    /// 先 stop 再 start，用于 tap 失效后重建。
    func restart() {
        stop()
        start()
    }

    /// 检测 CGEventTap 是否仍然有效。AppCoordinator.hotkeyRetryTimer 定期检查。
    var isTapHealthy: Bool {
        guard let port = lifecycleLock.withLock({ tap }) else { return false }
        return CGEvent.tapIsEnabled(tap: port)
    }

    // MARK: - Tap thread

    nonisolated private func runEventTap() {
        autoreleasepool {
            let runLoop = CFRunLoopGetCurrent()
            lifecycleLock.withLock { tapRunLoop = runLoop }

            guard !lifecycleLock.withLock({ shouldStopTapThread }) else {
                if clearEventTapThread() { restartOnMain() }
                return
            }

            var mask: CGEventMask =
                (1 << CGEventType.keyDown.rawValue) |
                (1 << CGEventType.keyUp.rawValue) |
                (1 << CGEventType.flagsChanged.rawValue)
            let extended = lifecycleLock.withLock {
                input.setKeyboardTrigger(keyboardMenu)
                return extendedMask
            }
            if extended {
                let extra: [CGEventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                            .leftMouseDragged, .rightMouseDragged, .scrollWheel, .mouseMoved,
                                            .otherMouseDown, .otherMouseUp, .otherMouseDragged]
                for kind in extra { mask |= 1 << kind.rawValue }
            }
            guard let port = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: hotkeyCallback,
                userInfo: Unmanaged.passUnretained(self).toOpaque()
            ) else {
                Self.logger.error("CGEvent.tapCreate failed — needs Accessibility permission")
                _ = clearEventTapThread()
                return
            }
            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
            lifecycleLock.withLock { tap = port; runLoopSource = source }
            CFRunLoopAddSource(runLoop, source, .commonModes)
            CGEvent.tapEnable(tap: port, enable: true)

            if lifecycleLock.withLock({ shouldStopTapThread }) {
                CGEvent.tapEnable(tap: port, enable: false)
            } else {
                if extended { input.attach() }
                CFRunLoopRun()
                input.detach()
            }

            CGEvent.tapEnable(tap: port, enable: false)
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
            if clearEventTapThread() { restartOnMain() }
        }
    }

    nonisolated private func clearEventTapThread() -> Bool {
        lifecycleLock.withLock {
            let shouldRestart = pendingStartAfterStop
            tap = nil
            runLoopSource = nil
            tapRunLoop = nil
            tapThread = nil
            shouldStopTapThread = false
            pendingStartAfterStop = false
            return shouldRestart
        }
    }

    nonisolated private func restartOnMain() {
        Task { @MainActor [weak self] in
            self?.start()
        }
    }

    /// Runs on the tap thread. Pure-math routing: matched events are consumed
    /// immediately and represented by a small DTO sent to the main actor. The
    /// callback never waits for the main run loop.
    nonisolated fileprivate func route(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            input.reset()
            input.health.update { $0.timeouts &+= 1 }
            let currentTap = lifecycleLock.withLock { shouldStopTapThread ? nil : tap }
            if let currentTap { CGEvent.tapEnable(tap: currentTap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        // 自家合成事件（如剪贴板粘贴）：绝不重新进入处理流程。
        if event.getIntegerValueField(.eventSourceUserData) == Self.routeMirror.syntheticMarker {
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == 0x6361_7063_0001 {
            return Unmanaged.passUnretained(event) // AutoScroller
        }
        if type == .keyUp || type == .keyDown || type == .flagsChanged {
            let code = CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            let repeated = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            switch recordingGate.withLock({ $0.route(type, key: code, repeated: repeated) }) {
            case .consume: return nil
            case .deliver(let id):
                let key = RecorderKey(keyCode: code, flags: event.flags.rawValue, isModifier: type == .flagsChanged)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.recordingID == id else { return }
                    self.receiveKey?(key)
                }
                // Preserve system modifier state, suppress the actual shortcut.
                return key.isModifier ? Unmanaged.passUnretained(event) : nil
            case .normal: break
            }
            let allowed = !Self.routeMirror.sessionActive && Self.routeMirror.layoutPermissionReady
            if input.routeKeyboardMenu(type, event, allowStart: allowed) { return nil }
        } else if recordingGate.withLock({ $0.session != nil }) {
            return Unmanaged.passUnretained(event)
        }
        if type == .keyUp { return input.keyUp(event) ? nil : Unmanaged.passUnretained(event) }
        if type != .keyDown && type != .flagsChanged {
            if input.route(type, event) { return nil }
            if event.type != type { return Unmanaged.passUnretained(event) }
        }

        if type == .flagsChanged { input.modifiersChanged(event.flags, at: event.location) }
        let sessionActive = Self.routeMirror.sessionActive
        switch type {
        case .keyDown:
            let payload = RoutedEvent(
                type: type.rawValue,
                keyCode: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)),
                flags: event.flags.rawValue,
                isAutorepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            )
            if sessionActive {
                Self.routeMirror.refreshSpeculativeSession(
                    timeoutNanoseconds: Self.speculativeSessionTimeoutNanoseconds
                )
                let modifiers = event.flags.intersection(Self.modifierMask)
                let isNavigation = [VK.tab, VK.return, VK.escape, VK.leftArrow, VK.rightArrow,
                                    VK.upArrow, VK.downArrow].contains(payload.keyCode)
                let isCloseOrMinimize = (payload.keyCode == VK.q || payload.keyCode == VK.w)
                    && modifiers.contains(.maskCommand)
                let isConfiguredShortcut = Self.routeMirror.switcherEnabled
                    && Self.routeMirror.switcherPermissionsReady
                    && Self.routeMirror.switcherCombos.contains {
                        $0.keyCode == payload.keyCode && $0.mods.matchesShortcut(modifiers)
                    }
                let hardModifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate]
                let shouldConsume = isNavigation || isCloseOrMinimize || isConfiguredShortcut
                    || modifiers.intersection(hardModifiers).isEmpty
                if shouldConsume {
                    enqueueToMain(payload)
                    return nil
                }
                return Unmanaged.passUnretained(event)
            }
            // 会话未开：只有命中配置快捷键才值得派发主线程（纯数学匹配）。
            let keyCode = CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
            let mods = event.flags.intersection(Self.modifierMask)
            let clipMatch = Self.routeMirror.clipboardCombo.map { $0.keyCode == keyCode && $0.mods.matchesShortcut(mods) } == true
            let switcherMatch = Self.routeMirror.switcherEnabled
                && Self.routeMirror.switcherCombos.contains { $0.keyCode == keyCode && $0.mods.matchesShortcut(mods) }
            let layoutMatch = Self.routeMirror.layoutEnabled
                && Self.routeMirror.layoutCombos.contains { $0.keyCode == keyCode && $0.mods.matchesShortcut(mods) }
            let captureMatch = Self.routeMirror.captureCombos.contains { $0.keyCode == keyCode && $0.mods.matchesShortcut(mods) }
            let permittedSwitcherMatch = switcherMatch && Self.routeMirror.switcherPermissionsReady
            let permittedLayoutMatch = layoutMatch && Self.routeMirror.layoutPermissionReady
            if clipMatch || permittedSwitcherMatch || permittedLayoutMatch || captureMatch {
                // Mark the switcher session in-flight before returning from the
                // tap. Otherwise a very fast modifier release can arrive before
                // the main actor handles this keyDown and would be missed.
                if permittedSwitcherMatch && !clipMatch && !permittedLayoutMatch && captureMatch == false
                    && !payload.isAutorepeat {
                    Self.routeMirror.beginSpeculativeSession(
                        timeoutNanoseconds: Self.speculativeSessionTimeoutNanoseconds
                    )
                }
                enqueueToMain(payload)
                return nil
            }
            if !clipMatch && !switcherMatch && !layoutMatch && !captureMatch && input.keyDown(event) { return nil }
            return Unmanaged.passUnretained(event)
        case .flagsChanged:
            // 会话未开时修饰键翻转与快捷键无关，直接放行；会话中才需主线程
            // 做释放检测（含轻点 flick 的 in-flight 窗口）。
            if sessionActive {
                Self.routeMirror.refreshSpeculativeSession(
                    timeoutNanoseconds: Self.speculativeSessionTimeoutNanoseconds
                )
                enqueueToMain(RoutedEvent(
                    type: type.rawValue,
                    keyCode: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)),
                    flags: event.flags.rawValue,
                    isAutorepeat: false
                ))
            }
            return Unmanaged.passUnretained(event)
        default:
            return Unmanaged.passUnretained(event)
        }
    }

    /// Enqueue without waiting. Matched key-down events have already been
    /// consumed by `route`; flagsChanged events are passed through separately.
    nonisolated private func enqueueToMain(_ event: RoutedEvent) {
        Task { @MainActor [weak self] in
            self?.handle(event: event)
        }
    }

    // MARK: - Main-thread handling

    fileprivate func handle(event: RoutedEvent) {
        guard !isRecording else { return }
        if event.type == CGEventType.flagsChanged.rawValue {
            handleFlagsChanged(flags: CGEventFlags(rawValue: event.flags))
        } else if event.type == CGEventType.keyDown.rawValue {
            handleKeyDown(keyCode: CGKeyCode(event.keyCode),
                          modifiers: CGEventFlags(rawValue: event.flags),
                          isAutorepeat: event.isAutorepeat)
        }
    }

    private func handleFlagsChanged(flags: CGEventFlags) {
        // A mouse-opened panel borrows a keyboard filter, never its release trigger.
        guard !mousePanelHeld else { return }
        // 修饰键释放检测。activeShortcut 只在按住修饰键打开时被设置，所以
        // “需要的修饰键不再被按住”即等于“释放”——无需跨事件跟踪 oldFlags。
        if let shortcut = activeShortcut {
            let required = shortcut.modifiers
                .intersection(CGEventFlags(rawValue: ModifierBits.nonShiftMask))
            if !required.isEmpty {
                let stillHeld = flags.intersection(required) == required
                if !stillHeld {
                    switch shortcut.releaseBehavior {
                    case .focus:
                        // 释放即激活选中窗口（AltTab 默认行为）
                        onEvent?(.activate)
                    case .hold:
                        // 释放后保持打开（AltTab "释放后按住"行为）
                        activeShortcut = nil
                        updateSessionMirror()
                    }
                }
            }
        }
    }

    private func handleKeyDown(keyCode: CGKeyCode,
                               modifiers: CGEventFlags,
                               isAutorepeat: Bool) {
        let modifiers = modifiers.intersection(Self.modifierMask)

        // 剪贴板快捷键优先检测（独立于窗口切换器）。
        if settings?.clipboardCapturingEnabled == true,
           let cs = settings?.clipboardShortcut,
           !cs.isUnset,
           cs.keyCode == keyCode && cs.modifiers.matchesShortcut(modifiers) {
            if isAutorepeat { return }
            onEvent?(.clipboard)
            return
        }

        // 窗口布局快捷键：独立于窗口切换器/剪贴板，命中即触发布局动作。
        if !isSwitcherOpen,
           settings?.windowLayoutEnabled == true,
           let action = matchLayoutAction(keyCode: keyCode, modifiers: modifiers) {
            if isAutorepeat { return }
            // 权限预检：缺辅助功能权限时不吞事件，避免全局劫持却无效果。
            if !AccessibilityChecker.isTrusted {
                return
            }
            onEvent?(.layoutAction(action))
            return
        }

        if !isSwitcherOpen, let capture = settings?.captureSettings {
            let screenRecordingAllowed = AccessibilityChecker.isScreenRecordingTrusted
            let recordingActive = RecordingController.shared.isActive
            if let action = CaptureHotkeyAction.allCases.first(where: {
                let combo = capture.routableShortcut(for: $0,
                                                     screenRecordingAllowed: screenRecordingAllowed,
                                                     recordingActive: recordingActive)
                return combo?.keyCode == keyCode && combo?.modifiers.matchesShortcut(modifiers) == true
            }) {
                if isAutorepeat { return }
                onEvent?(.capture(action))
                return
            }
        }

        if mousePanelHeld {
            if keyCode == VK.escape { onEvent?(.cancel); return }
            if let navigation = matchShortcut(keyCode: keyCode, modifiers: modifiers) {
                onEvent?(navigation.isBackward ? .prev : .next)
                return
            }
        }

        if isSwitcherOpen {
            if activeShortcut == nil,
               settings?.windowSwitcherEnabled == true,
               let shortcut = matchShortcut(keyCode: keyCode, modifiers: modifiers) {
                activeShortcut = shortcut
                updateSessionMirror()
                onEvent?(.open(shortcut)); return
            }

            switch keyCode {
            case VK.tab:
                onEvent?(modifiers.contains(.maskShift) ? .prev : .next); return
            case VK.return:
                onEvent?(.activate); return
            case VK.escape:
                onEvent?(.cancel); return
            case VK.leftArrow, VK.upArrow:
                onEvent?(.prev); return
            case VK.rightArrow, VK.downArrow:
                onEvent?(.next); return
            case VK.q:
                if modifiers.contains(.maskCommand) { onEvent?(.close); return }
            case VK.w:
                if modifiers.contains(.maskCommand) { onEvent?(.minimize); return }
            default:
                break
            }

            // 切换器打开期间吞掉未匹配的无修饰可打印按键，避免漏进前台 app。
            let hardModifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate]
            if modifiers.intersection(hardModifiers).isEmpty { return }
        }

        if !isSwitcherOpen,
           settings?.windowSwitcherEnabled == true,
           let shortcut = matchShortcut(keyCode: keyCode, modifiers: modifiers) {
            if isAutorepeat { return }
            // 主线程二次权限校验：若排队期间权限被撤销，放弃打开并清除
            // tap 线程提前设置的 in-flight 会话状态。
            if !AccessibilityChecker.missingPermissions.isEmpty {
                updateSessionMirror()
                return
            }
            activeShortcut = shortcut
            updateSessionMirror()
            onEvent?(.open(shortcut))
            return
        }

        // A mirror match can become stale while this event waits on the main
        // actor (for example, settings changed). Clear any speculative in-flight
        // session when no handler accepted it.
        updateSessionMirror()
    }

    /// Returns the configured shortcut whose key combo matches the event, or nil.
    private func matchShortcut(keyCode: CGKeyCode, modifiers: CGEventFlags) -> ShortcutConfig? {
        guard let shortcuts = settings?.shortcuts else { return nil }
        if AppSettings.isReservedSystemCombo(keyCode: keyCode, modifiers: modifiers) {
            return nil
        }
        return shortcuts.first { !$0.isUnset && $0.keyCode == keyCode && $0.modifiers.matchesShortcut(modifiers) }
    }

    /// Returns the window-layout action whose shortcut matches the event, or nil.
    private func matchLayoutAction(keyCode: CGKeyCode, modifiers: CGEventFlags) -> WindowLayoutAction? {
        guard let shortcuts = settings?.windowLayoutShortcuts else { return nil }
        if AppSettings.isReservedSystemCombo(keyCode: keyCode, modifiers: modifiers) {
            return nil
        }
        return shortcuts.first { !$0.isUnset && $0.keyCode == keyCode && $0.modifiers.matchesShortcut(modifiers) }?.action
    }

    // MARK: - Editor panel shortcuts（读 captureSettings，设置页改键即时生效）

    /// 编辑器「钉在屏幕」快捷键显示（工具栏 tooltip 用）。
    static var currentEditorPinDisplayString: String {
        shared.settings?.captureSettings.shortcut(for: .pin).displayString ?? "P"
    }

    /// 编辑器「保存到文件」快捷键显示。
    static var currentEditorSaveDisplayString: String {
        shared.settings?.captureSettings.shortcut(for: .save).displayString ?? "⌘S"
    }

    /// 编辑器「复制到剪贴板」快捷键显示。
    static var currentEditorCopyDisplayString: String {
        shared.settings?.captureSettings.shortcut(for: .copy).displayString ?? "↩"
    }

    /// 编辑器「取消」快捷键显示。
    static var currentEditorCancelDisplayString: String {
        shared.settings?.captureSettings.shortcut(for: .cancel).displayString ?? "X"
    }

    /// 编辑器「复制到剪贴板」快捷键匹配（OverlayWindowController 键盘链调用）。
    /// 已清除的快捷键不匹配事件。
    static func eventMatchesClipboardHotkey(_ event: NSEvent) -> Bool {
        shared.settings?.captureSettings.shortcut(for: .copy).matches(event) ?? false
    }

    /// 编辑器「保存到文件」快捷键匹配。
    static func eventMatchesFileSaveHotkey(_ event: NSEvent) -> Bool {
        shared.settings?.captureSettings.shortcut(for: .save).matches(event) ?? false
    }
}

// `@convention(c)` bridge: cannot capture `self`, so we pass it via `userInfo`.
// Runs on the dedicated tap thread.
nonisolated(unsafe) private let hotkeyCallback: CGEventTapCallBack = { _, type, event, userInfo in
    guard let userInfo = userInfo else { return nil }
    let manager = Unmanaged<HotkeyManager>.fromOpaque(userInfo).takeUnretainedValue()
    return manager.route(type: type, event: event)
}
