import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation
import os

/// 权限诊断与自愈：签名身份 / cdhash 摘要、权限状态快照与转变检测、
/// TCC 记录失配判定与一键重置、应用重启。
///
/// 动机：本项目用开发签名（Apple Development），每次构建都会改变 cdhash，
/// 而 TCC 按 cdhash 匹配进程身份 —— 系统设置里显示「已授权」但 API 返回
/// 未授权是常见现象（详见 EasyMacToolApp.schedulePermissionCheck 的注释）。
/// iShot 用 Developer ID 签名不存在该问题，所以这块必须由我们自己兜住。
@MainActor
enum TCCDiagnostics {
    nonisolated private static let logger = Logger(subsystem: "com.easymactool", category: "TCCDiagnostics")

    /// 「上次所有必需权限齐全」的时间（本应用自记）。
    /// 注：TCC.db 的真实授权时间需要 root 才能读取，这里用自记值并诚实标注来源。
    private static let lastVerifiedKey = "emt.lastTCCVerifiedAt"

    // MARK: - 快照与转变

    struct TCCSnapshot: Equatable {
        var accessibilityGranted: Bool
        var screenRecordingGranted: Bool
        var microphoneStatus: AVAuthorizationStatus
    }

    static func snapshot() -> TCCSnapshot {
        TCCSnapshot(
            accessibilityGranted: AccessibilityChecker.isTrusted,
            screenRecordingGranted: AccessibilityChecker.isScreenRecordingTrusted,
            microphoneStatus: AccessibilityChecker.microphoneAuthorization
        )
    }

    /// 「之前未授权 → 现在已授权」的权限项，用于授权成功后的回显提示。
    static func newlyGranted(from old: TCCSnapshot,
                            to new: TCCSnapshot) -> [AccessibilityChecker.PermissionKind] {
        var granted: [AccessibilityChecker.PermissionKind] = []
        if !old.accessibilityGranted, new.accessibilityGranted {
            granted.append(.accessibility)
        }
        if !old.screenRecordingGranted, new.screenRecordingGranted {
            granted.append(.screenRecording)
        }
        if old.microphoneStatus != .authorized, new.microphoneStatus == .authorized {
            granted.append(.microphone)
        }
        return granted
    }

    /// 所有必需权限齐全时记录「上次验证通过时间」。
    static func markVerifiedIfAllGranted() {
        guard AccessibilityChecker.missingPermissions.isEmpty else { return }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastVerifiedKey)
    }

    static var lastVerifiedAt: Date? {
        let value = UserDefaults.standard.double(forKey: lastVerifiedKey)
        guard value > 0 else { return nil }
        return Date(timeIntervalSince1970: value)
    }

    // MARK: - 签名信息

    nonisolated struct CodesignInfo: Equatable {
        var identifier: String?
        var teamID: String?
        var authority: String?
        /// CodeDirectory 行的 flags 段，如 `0x10000(runtime)`。
        var flags: String?
        var cdhash: String?
    }

    enum SignatureKind: String {
        case developerID
        case appleDevelopment
        case adHoc
        case other

        var displayName: String {
            switch self {
            case .developerID: return "Developer ID（公证分发）"
            case .appleDevelopment: return "Apple Development（本地开发签名）"
            case .adHoc: return "ad-hoc（本地临时签名）"
            case .other: return "其他"
            }
        }
    }

    /// 解析 `codesign -d --verbose=4` 的输出（stderr）。
    /// 找不到字段时返回 nil，绝不抛错——输出格式随 macOS 版本变化。
    nonisolated static func parseCodesignOutput(_ text: String) -> CodesignInfo? {
        var info = CodesignInfo()
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Identifier=") {
                info.identifier = String(trimmed.dropFirst("Identifier=".count))
            } else if trimmed.hasPrefix("TeamIdentifier=") {
                info.teamID = String(trimmed.dropFirst("TeamIdentifier=".count))
            } else if trimmed.hasPrefix("Authority="), info.authority == nil {
                info.authority = String(trimmed.dropFirst("Authority=".count))
            } else if trimmed.hasPrefix("CDHash=") {
                info.cdhash = String(trimmed.dropFirst("CDHash=".count))
            } else if trimmed.hasPrefix("CodeDirectory "), let range = trimmed.range(of: "flags=") {
                let rest = trimmed[range.upperBound...]
                info.flags = rest.split(separator: " ").first.map(String.init)
            }
        }
        return info.cdhash == nil && info.identifier == nil ? nil : info
    }

    /// 读取当前 bundle 的签名信息（执行 codesign 子进程）。
    nonisolated static func codesignInfo() -> CodesignInfo? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["-d", "--verbose=4", Bundle.main.bundleURL.path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            logger.error("codesign inspection failed to launch: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return parseCodesignOutput(text)
    }

    static func signatureKind(for info: CodesignInfo?) -> SignatureKind {
        guard let info else { return .other }
        guard let teamID = info.teamID, !teamID.isEmpty else { return .adHoc }
        let authority = info.authority ?? ""
        if authority.contains("Developer ID Application") { return .developerID }
        if authority.contains("Apple Development") { return .appleDevelopment }
        return .other
    }

    static var signatureKind: SignatureKind {
        signatureKind(for: codesignInfo())
    }

    // MARK: - 失配判定与自愈

    /// 疑似 TCC 记录与实际身份失配：
    /// 用户已在系统设置里确认授权过（userConfirmedGranted）且曾触发过请求
    /// （everPrompted），但 API 仍返回未授权 —— 典型表现是开发签名 cdhash
    /// 变化后旧记录对不上当前进程。
    nonisolated static func isDesync(apiReportsTrusted: Bool,
                                     userConfirmedGranted: Bool,
                                     everPrompted: Bool) -> Bool {
        userConfirmedGranted && !apiReportsTrusted && everPrompted
    }

    /// 一键重置本应用在指定 TCC 服务下的授权记录（`tccutil reset`）。
    /// 调用方必须先弹确认框——重置后需要用户重新授权。
    @discardableResult
    static func resetTCC(_ kind: AccessibilityChecker.PermissionKind) -> Bool {
        let service: String
        switch kind {
        case .accessibility: service = "Accessibility"
        case .screenRecording: service = "ScreenCapture"
        case .microphone: service = "Microphone"
        }
        let bundleID = Bundle.main.bundleIdentifier ?? "com.easy.EasyMacTool"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", service, bundleID]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            logger.error("tccutil launch failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(data: data, encoding: .utf8) ?? ""
        let ok = process.terminationStatus == 0
        logger.info("[TCC] tccutil reset \(service, privacy: .public) status=\(process.terminationStatus) ok=\(ok) output=\(output, privacy: .public)")
        return ok
    }

    /// 重启应用：用 `open -n` 拉起一个新实例，短暂延迟后退出当前进程。
    /// （macOS 没有 relaunch API；iShot 也是让用户手动重启，我们直接提供入口。）
    static func relaunchApp() {
        let bundlePath = Bundle.main.bundleURL.path
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n", bundlePath]
        do {
            try process.run()
        } catch {
            logger.error("relaunch failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        // 给新实例一点启动时间再退出，避免两个实例同时持有 event tap。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            NSApp.terminate(nil)
        }
    }

    /// 「是否已提示过权限」的持久化标记（首次运行引导只做一次）。
    private static let initialPromptKey = "emt.hasPromptedInitialPermissions"

    static var hasPromptedInitialPermissions: Bool {
        get { UserDefaults.standard.bool(forKey: initialPromptKey) }
        set { UserDefaults.standard.set(newValue, forKey: initialPromptKey) }
    }
}
