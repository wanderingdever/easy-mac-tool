import AVFoundation
import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ScreenCaptureKit
import os

/// Wraps the TCC permission checks/prompts required for the event tap and AX APIs.
@MainActor
enum AccessibilityChecker {
    nonisolated private static let logger = Logger(subsystem: "com.easymactool", category: "AccessibilityChecker")
    /// True iff the app has been granted Accessibility (required for CGEventTap `.defaultTap`
    /// and for cross-process AXUIElement use).
    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// 当前 in-flight 的 SCShareableContent.current 注册任务。
    /// schedulePermissionCheck 启动时调用 ~3 次 + requestAllMissingPermissions
    /// 也可能调用，导致最多 3-4 个并发 IPC 调用堆叠。新调用时 cancel 旧任务，
    /// 避免并发 IPC 浪费（SCShareableContent.current 是昂贵的 XPC 调用）。
    /// @MainActor 保证 cancel/reassign 的线程安全。
    private static var inFlightRegistrationTask: Task<Void, Never>?

    /// 当前 in-flight 的麦克风授权弹窗任务（`AVCaptureDevice.requestAccess` 的
    /// async 版本）。用户在系统弹窗上作答前，TCC 不会建立本应用的麦克风记录，
    /// 此间打开「系统设置 → 麦克风」只会看到空列表（该面板无「+」可手动添加）。
    /// `openPrivacyPane` 会先等它结束，再跳转。
    private static var inFlightMicrophoneTask: Task<Bool, Never>?

    /// Preflight (no prompt) for Screen Recording permission.
    static var isScreenRecordingTrusted: Bool { CGPreflightScreenCaptureAccess() }

    /// 麦克风授权状态（不触发弹窗）。录屏的「录制麦克风」依赖此权限。
    static var microphoneAuthorization: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    /// True iff 麦克风已授权。录制麦克风前必须为 true——否则访问 AVAudioEngine
    /// 输入节点会命中 TCC 保护（Info.plist 缺少用途说明时进程会被终止）。
    static var isMicrophoneTrusted: Bool { microphoneAuthorization == .authorized }

    /// Returns the set of permissions that are currently MISSING — empty
    /// if all required permissions are granted. Used to decide whether to
    /// trigger the system's native permission request flow.
    ///
    /// 输入监控（Input Monitoring）已彻底移除：app 使用 .defaultTap 的
    /// CGEventTap，运行时只需要辅助功能权限（AX 是 IM 的超集，AX 授权后
    /// IM 自动通过）。IM 权限仅 .listenOnly tap 需要，app 未使用；
    /// 设置页也不再展示 IM 状态，避免误导用户追逐非必需权限。
    ///
    /// 麦克风**不**进这个基线集合：它只服务于可选的「录制麦克风」功能，
    /// 若无条件纳入会导致每次启动都为可选功能索要权限（方案 D5）。
    /// 需要把麦克风一起评估时用 `missingPermissions(includingMicrophone:)`。
    static var missingPermissions: [PermissionKind] {
        missingPermissions(includingMicrophone: false)
    }

    /// 基线缺失项 +（可选）麦克风缺失项。
    /// - Parameter includingMicrophone: true 时把未授权的麦克风也计入缺失。
    static func missingPermissions(includingMicrophone: Bool) -> [PermissionKind] {
        var missing: [PermissionKind] = []
        if !isTrusted { missing.append(.accessibility) }
        if !isScreenRecordingTrusted { missing.append(.screenRecording) }
        if includingMicrophone, !isMicrophoneTrusted { missing.append(.microphone) }
        return missing
    }

    /// 统一产出系统设置对应隐私面板的 URL。
    /// macOS 13+ 的隐私面板由 ExtensionKit 扩展承载，其 bundle id 为
    /// `com.apple.settings.PrivacySecurity.extension`——**必须带 `.extension`**，
    /// 否则 System Settings 只把窗口拉起、不做深链导航（本机实测）。
    /// 该格式与本机 Apple 自带二进制（universalAccessAuthWarn / CMFSyncAgent）
    /// 使用的完全一致；paneAnchor 取值已验证存在于该扩展二进制字符串表中。
    static func systemSettingsURL(for kind: PermissionKind) -> URL? {
        URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(kind.paneAnchor)")
    }

    /// 打开对应隐私面板。屏幕录制在跳转前先等 TCC 注册落地：系统设置列表
    /// 由「曾调用过对应 API」的 TCC 记录驱动，本应用没注册进去时列表为空且
    /// 无「+」可手动添加，用户会误判为「无法添加」。
    /// 设置页每行的「打开系统设置」与 `request(_:)` 共用本方法，行为一致。
    static func openPrivacyPane(for kind: PermissionKind) {
        guard let url = systemSettingsURL(for: kind) else { return }
        Task { @MainActor in
            switch kind {
            case .screenRecording:
                await waitForScreenCaptureRegistration(timeout: 2.0)
            case .microphone:
                // 等用户回答麦克风系统弹窗（作答后 TCC 才会建立本应用的记录，
                // 面板里才会出现 EasyMacTool）。用户不答则超时后照常跳转。
                await waitForMicrophoneDecision(timeout: 30.0)
            case .accessibility:
                break
            }
            NSWorkspace.shared.open(url)
        }
    }

    /// 等当前 in-flight 的麦克风授权弹窗任务结束（最多 timeout 秒）。
    /// 任务由 `requestMicrophoneAccess()` 登记；无任务（已授权/已拒绝）时立即返回。
    private static func waitForMicrophoneDecision(timeout: TimeInterval) async {
        guard let task = inFlightMicrophoneTask else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = await task.value }
            group.addTask { try? await Task.sleep(for: .seconds(timeout)) }
            await group.next()
            group.cancelAll()
        }
    }

    /// 等当前 in-flight 的 SCShareableContent 注册任务结束（最多 timeout 秒）。
    /// 注册任务由 `triggerScreenCaptureRegistration()` 同步登记；已完成/不存在
    /// 时立即返回。超时兜底避免 TCC 长时间无响应时卡住跳转。
    private static func waitForScreenCaptureRegistration(timeout: TimeInterval) async {
        guard let task = inFlightRegistrationTask else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await task.value }
            group.addTask { try? await Task.sleep(for: .seconds(timeout)) }
            await group.next()
            group.cancelAll()
        }
    }

    /// Triggers the system's NATIVE permission request flow for ALL missing
    /// baseline permissions and opens macOS System Settings to the FIRST missing
    /// permission's pane (one pane at a time to avoid opening multiple System
    /// Settings windows).
    ///
    /// On macOS 15+ (Sequoia), `CGRequestScreenCaptureAccess()` 常静默失败，
    /// 不会把 app 加入系统列表。辅助功能的 `AXIsProcessTrustedWithOptions`
    /// 会弹系统对话框所以能成功。修复：录屏请求时实际触发一次
    /// SCShareableContent.current（会触发 TCC 注册）。
    ///
    /// Returns true if any permission was missing (and thus requested),
    /// false if all permissions are already granted.
    @discardableResult
    static func requestAllMissingPermissions() -> Bool {
        request(missingPermissions)
    }

    /// 只请求传入的权限项（方案 D3）。替代「无论缺什么都请求全部」，
    /// 避免功能触发的按需请求把无关权限也弹一遍。
    ///
    /// 系统原生弹窗逐项触发（部分 API 在 macOS 15+ 会静默失败，仍照调，
    /// 并统一以「打开系统设置对应面板」作为可靠兜底）。
    /// 请求结果逐项落日志（对齐 iShot 的 `Permission request result:`）。
    /// - Returns: 传入非空（即确实有需要请求的项）时为 true。
    @discardableResult
    static func request(_ kinds: [PermissionKind]) -> Bool {
        guard !kinds.isEmpty else { return false }

        for kind in kinds {
            switch kind {
            case .screenRecording:
                // CGRequestScreenCaptureAccess 在 macOS 15+ 常静默失败。
                // 实际触发一次 SCShareableContent.current 会强制 TCC
                // 把 app 加入屏幕录制列表，用户在系统设置中可见。
                let requested = CGRequestScreenCaptureAccess()
                logger.info("[TCC] permission request result: screenRecording granted=\(requested, privacy: .public)")
                triggerScreenCaptureRegistration()
            case .accessibility:
                let options: CFDictionary = [
                    "AXTrustedCheckOptionPrompt" as CFString: kCFBooleanTrue
                ] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            case .microphone:
                requestMicrophoneAccess()
            }
        }

        // Open macOS System Settings to the FIRST missing permission's pane.
        // Opening one pane at a time avoids multiple System Settings windows.
        // 辅助功能仍不主动跳转：AXIsProcessTrustedWithOptions 的系统对话框
        // 自带「打开系统设置」按钮，重复跳转会造成双窗口竞态。
        let order: [PermissionKind] = [.screenRecording, .accessibility, .microphone]
        if let firstKind = order.first(where: { kinds.contains($0) }),
           firstKind != .accessibility {
            openPrivacyPane(for: firstKind)
        }

        return true
    }

    /// 请求麦克风权限。仅在 `.notDetermined` 时真正触发系统弹窗；
    /// 已有结论（拒绝/已授权）时系统不会再次弹窗，直接落日志。
    ///
    /// 用 async 版本并把任务登记到 `inFlightMicrophoneTask`，让
    /// `openPrivacyPane(for: .microphone)` 能等用户作答后再跳转系统设置。
    private static func requestMicrophoneAccess() {
        let status = microphoneAuthorization
        guard status == .notDetermined else {
            logger.info("[TCC] permission request result: microphone alreadyDecided status=\(status.rawValue, privacy: .public)")
            return
        }
        let task = Task { () -> Bool in
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            logger.info("[TCC] permission request result: microphone granted=\(granted, privacy: .public)")
            return granted
        }
        inFlightMicrophoneTask = task
    }

    /// 仅触发 TCC 注册副作用（不弹设置页、不打开系统设置）。
    /// 用于启动时权限检查的重试阶段：当 missingPermissions 非空时，
    /// 主动调用 SCShareableContent.current 让 TCC 把当前进程 cdhash
    /// 重新加入数据库。对 ad-hoc 签名下的 cdhash 失配有修复作用。
    ///
    /// 只触发屏幕录制注册：辅助功能通过 AXIsProcessTrustedWithOptions
    /// 弹对话框触发（已在 request 中处理）。
    static func triggerRegistrationOnly() {
        triggerScreenCaptureRegistration()
    }

    /// 用 SCShareableContent.current 触发 TCC 把 app 注册到屏幕录制列表。
    /// 在 macOS 15+，CGRequestScreenCaptureAccess() 经常静默失败，不会把
    /// app 加入系统列表。SCShareableContent.current 首次调用时会触发系统
    /// 注册 app 到 TCC 数据库（即使最终抛错），用户在系统设置中可见。
    ///
    /// 使用 Task.detached 异步触发——TCC 注册是异步副作用，不依赖主线程
    /// 同步等待。之前的 semaphore.wait(3s) 在主线程会冻结 UI 最长 3 秒
    /// （用户按 Cmd+Tab 缺权限时尤其严重）。
    private static func triggerScreenCaptureRegistration() {
        // cancel 旧任务避免并发 IPC 堆叠：SCShareableContent.current 是
        // 昂贵的 XPC 调用，3-4 个并发调用无意义（TCC 注册只需一次成功）。
        // Task.cancel 在 await 点生效，已完成的旧任务 cancel 是 no-op。
        inFlightRegistrationTask?.cancel()
        let task = Task.detached {
            do {
                // 首次调用会触发系统注册 app 到 TCC 屏幕录制列表。
                _ = try await SCShareableContent.current
                logger.info("[TCC] SCShareableContent.current succeeded — app should be in Screen Recording list")
            } catch {
                // 抛错是正常的（用户尚未授权），但 TCC 注册应该已发生。
                logger.info("[TCC] SCShareableContent.current threw (expected if not authorized): \(error.localizedDescription)")
            }
        }
        inFlightRegistrationTask = task
    }

    enum PermissionKind: String {
        case accessibility
        case screenRecording
        case microphone

        var displayName: String {
            switch self {
            case .accessibility: return "辅助功能"
            case .screenRecording: return "屏幕录制"
            case .microphone: return "麦克风"
            }
        }

        var paneAnchor: String {
            switch self {
            case .accessibility: return "Privacy_Accessibility"
            case .screenRecording: return "Privacy_ScreenCapture"
            case .microphone: return "Privacy_Microphone"
            }
        }
    }
}

extension Notification.Name {
    /// Posted when permissions are missing on launch/hotkey; SettingsRootView
    /// listens and switches its sidebar selection to the 系统设置 section so
    /// the user immediately sees the permissions' status icons.
    static let focusPermissionSection = Notification.Name("EasyMacToolFocusPermissionSection")

    /// Posted when the permission state changes (granted ↔ missing) without the
    /// system prompt/System-Settings jump being fired. MenuBarView listens to
    /// show/clear its permission warning row.
    static let permissionStatusChanged = Notification.Name("EasyMacToolPermissionStatusChanged")
}
