import AVFoundation
import CoreGraphics
import Foundation
import Testing
@testable import EasyMacTool

/// 权限诊断的纯函数与映射单测。
/// 注：真实 TCC 状态不可在测试中构造，因此只断言「与真实状态无关」的语义。
@Suite("Permission diagnostics")
struct PermissionDiagnosticsTests {

    // MARK: - 失配判定真值表

    @Test func desyncRequiresUserConfirmationAndPrompt() {
        // 用户确认已授权 + API 仍返回未授权 + 曾触发过请求 ⇒ 失配。
        #expect(TCCDiagnostics.isDesync(apiReportsTrusted: false,
                                        userConfirmedGranted: true,
                                        everPrompted: true))
        // 用户没确认过（只是还没授权）⇒ 不是失配。
        #expect(!TCCDiagnostics.isDesync(apiReportsTrusted: false,
                                         userConfirmedGranted: false,
                                         everPrompted: true))
        // 从没提示过 ⇒ 不是失配。
        #expect(!TCCDiagnostics.isDesync(apiReportsTrusted: false,
                                         userConfirmedGranted: true,
                                         everPrompted: false))
        // API 已返回已授权 ⇒ 正常，不是失配。
        #expect(!TCCDiagnostics.isDesync(apiReportsTrusted: true,
                                         userConfirmedGranted: true,
                                         everPrompted: true))
    }

    // MARK: - codesign 输出解析

    @Test func parsesCodesignVerboseOutput() {
        let sample = """
        Executable=/Applications/iShot.app/Contents/MacOS/ishot
        Identifier=com.ishot.screenshot
        Format=app bundle with Mach-O universal (x86_64 arm64)
        CodeDirectory v=20500 size=25984 flags=0x10000(runtime) hashes=801+7 location=embedded
        Hash type=sha256 size=32
        CandidateCDHash sha256=a2b98f00b1a6e420a8d78360901b9cab31aac962
        CDHash=a2b98f00b1a6e420a8d78360901b9cab31aac962
        Signature size=9051
        Authority=Developer ID Application: Nguyen Manh Hau (JVRZQDRZ26)
        Authority=Developer ID Certification Authority
        Authority=Apple Root CA
        TeamIdentifier=JVRZQDRZ26
        """
        guard let info = TCCDiagnostics.parseCodesignOutput(sample) else {
            Issue.record("expected non-nil parse result")
            return
        }
        #expect(info.identifier == "com.ishot.screenshot")
        #expect(info.teamID == "JVRZQDRZ26")
        // 只取第一条 Authority。
        #expect(info.authority == "Developer ID Application: Nguyen Manh Hau (JVRZQDRZ26)")
        #expect(info.flags == "0x10000(runtime)")
        #expect(info.cdhash == "a2b98f00b1a6e420a8d78360901b9cab31aac962")
    }

    @Test func parseCodesignReturnsNilWhenNoIdentityFields() {
        // 完全无关的文本：不应产出信息（也不应抛错）。
        #expect(TCCDiagnostics.parseCodesignOutput("nothing useful here") == nil)
        #expect(TCCDiagnostics.parseCodesignOutput("") == nil)
    }

    @Test func parseCodesignToleratesMissingOptionalFields() {
        // 缺少 TeamIdentifier / CDHash（例如 ad-hoc 签名）时仍应可解析。
        let sample = """
        Identifier=com.easy.EasyMacTool
        CodeDirectory v=20400 size=457 flags=0x2(adhoc) hashes=3+8 location=embedded
        """
        guard let info = TCCDiagnostics.parseCodesignOutput(sample) else {
            Issue.record("expected non-nil parse result")
            return
        }
        #expect(info.identifier == "com.easy.EasyMacTool")
        #expect(info.teamID == nil)
        #expect(info.cdhash == nil)
        #expect(info.flags == "0x2(adhoc)")
    }

    // MARK: - 权限面板 anchor

    @MainActor @Test func permissionKindMapsToPrivacyPaneAnchors() {
        #expect(AccessibilityChecker.PermissionKind.accessibility.paneAnchor == "Privacy_Accessibility")
        #expect(AccessibilityChecker.PermissionKind.screenRecording.paneAnchor == "Privacy_ScreenCapture")
        #expect(AccessibilityChecker.PermissionKind.microphone.paneAnchor == "Privacy_Microphone")
        // 必须走带 `.extension` 的 ExtensionKit 扩展 id，否则系统设置不会深链。
        for kind in [AccessibilityChecker.PermissionKind.accessibility,
                     .screenRecording,
                     .microphone] {
            let url = AccessibilityChecker.systemSettingsURL(for: kind)
            #expect(url?.absoluteString.contains("com.apple.settings.PrivacySecurity.extension?") == true)
        }
        // 屏幕录制整串（锚点大小写与取值均固定）。
        #expect(AccessibilityChecker.systemSettingsURL(for: .screenRecording)?.absoluteString
                == "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture")
    }

    // MARK: - 缺失权限集合语义

    @MainActor @Test func microphoneIsNotPartOfBaselineMissingPermissions() {
        // 麦克风不参与启动时的基线检查（方案 D5）。
        #expect(!AccessibilityChecker.missingPermissions.contains(.microphone))
        #expect(AccessibilityChecker.missingPermissions
            == AccessibilityChecker.missingPermissions(includingMicrophone: false))
        // 已授权麦克风时，带/不带麦克风的结果应一致（不引入多余项）。
        if AccessibilityChecker.isMicrophoneTrusted {
            #expect(AccessibilityChecker.missingPermissions(includingMicrophone: true)
                == AccessibilityChecker.missingPermissions)
        }
    }

    @MainActor @Test func requestWithEmptyKindsIsNoOp() {
        // 不传任何权限项时不得触发任何系统请求（只请求需要的项，方案 D3）。
        #expect(AccessibilityChecker.request([]) == false)
    }

    // MARK: - 授权转变检测

    @MainActor @Test func detectsNewlyGrantedPermissions() {
        let before = TCCDiagnostics.TCCSnapshot(accessibilityGranted: false,
                                                screenRecordingGranted: false,
                                                microphoneStatus: .notDetermined)
        let after = TCCDiagnostics.TCCSnapshot(accessibilityGranted: true,
                                               screenRecordingGranted: false,
                                               microphoneStatus: .authorized)
        let newly = TCCDiagnostics.newlyGranted(from: before, to: after)
        #expect(newly.contains(.accessibility))
        #expect(newly.contains(.microphone))
        #expect(!newly.contains(.screenRecording))

        // 状态未变化时不得报「新授权」。
        #expect(TCCDiagnostics.newlyGranted(from: after, to: after).isEmpty)
    }
}
