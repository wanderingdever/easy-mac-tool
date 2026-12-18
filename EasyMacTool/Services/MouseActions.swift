import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreAudio
import CoreGraphics
import Foundation

/// Raw values are stored in EasyMacTool profiles.
nonisolated enum MouseAction: String, Codable, CaseIterable, Sendable {
    case switcher, radialMenu, back, forward, shortcut, launch, openFolder, clipboard
    case missionControl, appExpose, nextSpace, previousSpace, showDesktop, launchpad
    case zoomWindow, fullscreen, minimize, closeWindow, hideApp
    case leftClick, rightClick, middleClick, doubleClick, tripleClick
    case commandClick, optionClick, shiftClick, shiftCommandClick, controlCommandClick
    case pan, twoFingerScroll, scrollLeft, scrollRight, scrollUp, scrollDown
    case zoomIn, zoomOut, smartZoom, lookup, inputSource
    case playPause, previousTrack, nextTrack, volumeUp, volumeDown, mute, muteMicrophone
    case brightnessUp, brightnessDown, keyboardLightUp, keyboardLightDown
    case lockScreen, screenOff, sleep, logout, none

    var title: String {
        switch self {
        case .switcher: "窗口面板（EasyMacTool）"
        case .radialMenu: "径向菜单"
        case .back: "后退"
        case .forward: "前进"
        case .shortcut: "发送快捷键"
        case .launch: "打开应用"
        case .openFolder: "打开文件夹"
        case .clipboard: "剪贴板历史"
        case .missionControl: "调度中心（macOS）"
        case .appExpose: "当前应用的全部窗口"
        case .nextSpace: "下一个桌面"
        case .previousSpace: "上一个桌面"
        case .showDesktop: "显示桌面"
        case .launchpad: "应用程序列表"
        case .zoomWindow: "缩放窗口"
        case .fullscreen: "切换全屏"
        case .minimize: "最小化窗口"
        case .closeWindow: "关闭窗口"
        case .hideApp: "隐藏应用"
        case .leftClick: "左键单击"
        case .rightClick: "右键单击"
        case .middleClick: "中键单击"
        case .doubleClick: "左键双击"
        case .tripleClick: "左键三击"
        case .commandClick: "⌘ 单击"
        case .optionClick: "⌥ 单击"
        case .shiftClick: "⇧ 单击"
        case .shiftCommandClick: "⇧⌘ 单击"
        case .controlCommandClick: "⌃⌘ 单击"
        case .pan: "拖动平移"
        case .twoFingerScroll: "双指滚动"
        case .scrollLeft: "向左滚动"
        case .scrollRight: "向右滚动"
        case .scrollUp: "向上滚动"
        case .scrollDown: "向下滚动"
        case .zoomIn: "放大"
        case .zoomOut: "缩小"
        case .smartZoom: "智能缩放"
        case .lookup: "查询所选内容"
        case .inputSource: "切换输入法"
        case .playPause: "播放或暂停"
        case .previousTrack: "上一首"
        case .nextTrack: "下一首"
        case .volumeUp: "增大音量"
        case .volumeDown: "减小音量"
        case .mute: "扬声器静音开关"
        case .muteMicrophone: "麦克风静音开关"
        case .brightnessUp: "调亮屏幕"
        case .brightnessDown: "调暗屏幕"
        case .keyboardLightUp: "调亮键盘背光"
        case .keyboardLightDown: "调暗键盘背光"
        case .lockScreen: "锁定屏幕"
        case .screenOff: "关闭屏幕"
        case .sleep: "电脑睡眠"
        case .logout: "显示退出登录确认框"
        case .none: "无操作（拦截）"
        }
    }
}

@MainActor
enum ActionDispatcher {
    private static let worker = DispatchQueue(label: "com.easy.EasyMacTool.mouse.system")
    private static let marker = HotkeyManager.syntheticMarker

    static func folderURL(_ path: String) -> URL? {
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        guard let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
              info.isDirectory == true, info.isPackage != true else { return nil }
        return url
    }

    static func perform(_ action: MouseAction, key: UInt16, flags: UInt64, app: String) {
        switch action {
        case .switcher, .radialMenu, .clipboard, .pan, .twoFingerScroll, .none:
            // Stateful actions are owned by the coordinator / gesture recognizer.
            return
        case .shortcut:
            guard key < 128 else { return }
            if key == kVK_Tab && flags == CGEventFlags.maskCommand.rawValue {
                postSystemChord(.appSwitch)
            } else {
                keys(key, CGEventFlags(rawValue: flags))
            }
        case .back: keys(33, .maskCommand)
        case .forward: keys(30, .maskCommand)
        case .lookup: keys(2, [.maskCommand, .maskControl])
        case .inputSource: keys(49, .maskControl)
        case .missionControl:
            Task { await showMissionControl() }
        case .appExpose: keys(125, .maskControl)
        case .nextSpace: keys(124, .maskControl)
        case .previousSpace: keys(123, .maskControl)
        case .showDesktop: keys(103, .maskSecondaryFn)
        case .launchpad:
            openApplication("/System/Applications/" + (ifAvailableApps() ? "Apps.app" : "Launchpad.app"))
        case .launch: openApplication(app)
        case .openFolder:
            guard let url = folderURL(app), NSWorkspace.shared.open(url) else {
                ToastWindow.show(message: "无法打开文件夹，请检查目录和访问权限")
                return
            }
        case .fullscreen: keys(3, [.maskCommand, .maskControl])
        case .minimize: keys(46, .maskCommand)
        case .closeWindow: keys(13, .maskCommand)
        case .hideApp: keys(4, .maskCommand)
        case .zoomWindow:
            if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                worker.async { pressZoomButton(pid) }
            }
        case .leftClick: click(.left)
        case .middleClick: click(.center)
        case .rightClick: click(.right)
        case .doubleClick: click(.left, count: 2)
        case .tripleClick: click(.left, count: 3)
        case .commandClick: click(.left, flags: .maskCommand)
        case .shiftClick: click(.left, flags: .maskShift)
        case .optionClick: click(.left, flags: .maskAlternate)
        case .controlCommandClick: click(.left, flags: [.maskCommand, .maskControl])
        case .shiftCommandClick: click(.left, flags: [.maskShift, .maskCommand])
        case .scrollUp: wheel(1)
        case .scrollDown: wheel(-1)
        case .scrollLeft: wheel(1, horizontal: true)
        case .scrollRight: wheel(-1, horizontal: true)
        case .zoomIn: wheel(1, flags: .maskControl)
        case .zoomOut: wheel(-1, flags: .maskControl)
        case .smartZoom: smartZoom()
        case .volumeUp: media(0)
        case .volumeDown: media(1)
        case .brightnessUp: media(2)
        case .brightnessDown: media(3)
        case .mute: media(7)
        case .playPause: media(16)
        case .nextTrack: media(17)
        case .previousTrack: media(18)
        case .keyboardLightUp: media(21)
        case .keyboardLightDown: media(22)
        case .muteMicrophone: worker.async { toggleMicrophone() }
        case .lockScreen: keys(12, [.maskCommand, .maskControl])
        case .logout: keys(12, [.maskCommand, .maskShift])
        case .screenOff, .sleep:
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            process.arguments = [action == .screenOff ? "displaysleepnow" : "sleepnow"]
            do { try process.run() } catch { NSSound.beep() }
        }
    }

    // Prefer the launcher so changing the system keyboard shortcut still works.
    // A second toggle after a successful launch would close Mission Control.
    static func showMissionControl(
        launch: (URL) async throws -> Void = { url in
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
        },
        fallback: () -> Void = { postSystemChord(.missionControl) }
    ) async {
        let url = URL(fileURLWithPath: "/System/Applications/Mission Control.app", isDirectory: true)
        do { try await launch(url) }
        catch { fallback() }
    }

    enum SystemChord {
        case appSwitch, missionControl

        var modifier: CGEventFlags { self == .appSwitch ? .maskCommand : .maskControl }
        var modifierKey: CGKeyCode { CGKeyCode(self == .appSwitch ? kVK_Command : kVK_Control) }
        var key: CGKeyCode { CGKeyCode(self == .appSwitch ? kVK_Tab : kVK_UpArrow) }

        // Build all events before posting so allocation failure cannot leave a
        // modifier held. Never release a modifier already held by the user.
        func events(held: CGEventFlags) -> [CGEvent] {
            var result = [CGEvent]()
            func append(_ code: CGKeyCode, down: Bool, flags: CGEventFlags) -> Bool {
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return false }
                if code == modifierKey { event.type = .flagsChanged }
                event.flags = flags
                event.setIntegerValueField(.eventSourceUserData, value: HotkeyManager.syntheticMarker)
                guard event.getIntegerValueField(.eventSourceUserData) == HotkeyManager.syntheticMarker else { return false }
                result.append(event)
                return true
            }
            let needsModifier = !held.contains(modifier)
            if needsModifier && !append(modifierKey, down: true, flags: modifier) { return [] }
            guard append(key, down: true, flags: modifier),
                  append(key, down: false, flags: modifier) else { return [] }
            if needsModifier && !append(modifierKey, down: false, flags: []) { return [] }
            return result
        }
    }

    static func postSystemChord(
        _ chord: SystemChord,
        allowed: Bool = CGPreflightPostEventAccess(),
        held: CGEventFlags = CGEvent(source: nil)?.flags ?? [],
        send: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) },
        failure: (String) -> Void = { MouseCenter.shared.message = $0 }
    ) {
        let name = chord == .appSwitch ? "系统 ⌘Tab" : "调度中心"
        guard allowed else {
            failure("\(name) 无法触发，请检查 EasyMacTool 的辅助功能权限。")
            return
        }
        let events = chord.events(held: held)
        guard !events.isEmpty else {
            failure("无法创建\(name)键盘事件。")
            return
        }
        events.forEach(send)
    }

    private static func post(_ event: CGEvent, tap: CGEventTapLocation = .cghidEventTap) {
        event.setIntegerValueField(.eventSourceUserData, value: marker)
        event.post(tap: tap)
    }

    private static func keys(_ key: CGKeyCode, _ flags: CGEventFlags) {
        guard let down = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false) else { return }
        down.flags = flags
        up.flags = flags
        post(down)
        post(up)
    }

    private static func click(_ button: CGMouseButton, count: Int = 1, flags: CGEventFlags = []) {
        guard let point = CGEvent(source: nil)?.location else { return }
        let types: (CGEventType, CGEventType) = switch button {
        case .left: (.leftMouseDown, .leftMouseUp)
        case .right: (.rightMouseDown, .rightMouseUp)
        default: (.otherMouseDown, .otherMouseUp)
        }
        for n in 1...count {
            guard let down = CGEvent(mouseEventSource: nil, mouseType: types.0, mouseCursorPosition: point, mouseButton: button),
                  let up = CGEvent(mouseEventSource: nil, mouseType: types.1, mouseCursorPosition: point, mouseButton: button) else { return }
            for edge in [down, up] {
                edge.flags = flags
                edge.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                post(edge)
            }
        }
    }

    private static func wheel(_ amount: Int32, horizontal: Bool = false, flags: CGEventFlags = []) {
        guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                  wheel1: horizontal ? 0 : amount, wheel2: horizontal ? amount : 0, wheel3: 0) else { return }
        event.flags = flags
        post(event)
    }

    // Non-public gesture fields, isolated to this operation. Only emit a
    // gesture if AppKit still classifies the event as smart magnification.
    private static func smartZoom() {
        guard let event = CGEvent(source: nil), let type = CGEventType(rawValue: 29),
              let subtype = CGEventField(rawValue: 110) else { return }
        event.type = type
        event.setIntegerValueField(subtype, value: 22)
        guard NSEvent(cgEvent: event)?.type == .smartMagnify else { NSSound.beep(); return }
        post(event, tap: .cgSessionEventTap)
    }

    // IOHIDSystem NX_KEYTYPE values. Construct both edges before posting.
    private static func media(_ code: Int) {
        let events = [0xa00, 0xb00].compactMap { state in
            NSEvent.otherEvent(with: .systemDefined, location: .zero,
                               modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state)),
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: 0,
                               context: nil, subtype: 8, data1: (code << 16) | state, data2: -1)?.cgEvent
        }
        guard events.count == 2 else { return }
        for event in events { post(event) }
    }

    private static func ifAvailableApps() -> Bool {
        FileManager.default.fileExists(atPath: "/System/Applications/Apps.app")
    }

    private static func openApplication(_ name: String) {
        guard !name.isEmpty else { return }
        let workspace = NSWorkspace.shared
        let url: URL?
        if name.hasPrefix("/") {
            url = URL(fileURLWithPath: name)
        } else if name == "Finder" {
            url = workspace.urlForApplication(withBundleIdentifier: "com.apple.finder")
        } else if let found = workspace.urlForApplication(withBundleIdentifier: name) {
            url = found
        } else {
            let file = name.hasSuffix(".app") ? name : name + ".app"
            guard !name.contains("/") else { return }
            let paths = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                         NSHomeDirectory() + "/Applications"]
            url = paths.map { URL(fileURLWithPath: $0).appendingPathComponent(file) }
                .first { FileManager.default.fileExists(atPath: $0.path) }
        }
        guard let url, url.pathExtension.lowercased() == "app", Bundle(url: url)?.bundleIdentifier != nil
        else { NSSound.beep(); return }
        workspace.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if error != nil { Task { @MainActor in NSSound.beep() } }
        }
    }

    nonisolated private static func pressZoomButton(_ pid: pid_t) {
        func element(_ owner: AXUIElement, _ key: String) -> AXUIElement? {
            var result: CFTypeRef?
            guard AXUIElementCopyAttributeValue(owner, key as CFString, &result) == .success,
                  let result, CFGetTypeID(result) == AXUIElementGetTypeID() else { return nil }
            return (result as! AXUIElement)
        }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let window = element(app, kAXFocusedWindowAttribute) else { return }
        AXUIElementSetMessagingTimeout(window, 0.3)
        guard let button = element(window, kAXZoomButtonAttribute) else { return }
        AXUIElementSetMessagingTimeout(button, 0.3)
        AXUIElementPerformAction(button, kAXPressAction as CFString)
    }

    nonisolated private static func toggleMicrophone() {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil,
                                         &size, &device) == noErr, device != kAudioObjectUnknown else { return }
        address.mSelector = kAudioDevicePropertyMute
        address.mScope = kAudioDevicePropertyScopeInput
        var muted: UInt32 = 0
        var canWrite: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(device, &address, &canWrite) == noErr, canWrite.boolValue,
              AudioObjectGetPropertyData(device, &address, 0, nil, &size, &muted) == noErr else {
            Task { @MainActor in NSSound.beep() }
            return
        }
        muted = muted == 0 ? 1 : 0
        if AudioObjectSetPropertyData(device, &address, 0, nil, size, &muted) != noErr {
            Task { @MainActor in NSSound.beep() }
        }
    }
}
