import AppKit
import Combine
import ScreenCaptureKit
import ServiceManagement
import SwiftUI
import os

/// 权限设置（Aurora v2）：通用卡片 + 权限卡片列表。
/// 权限卡片带状态胶囊（已授权 = 绿渐变 / 未授权 = 红），
/// 「请求权限」为品牌渐变主按钮，与全应用 Aurora 语言一致。
struct PermissionsSettingsView: View {
    nonisolated private static let logger = Logger(subsystem: "com.easymactool", category: "PermissionsSettings")
    @State private var launchAtLogin = false
    // 权限状态本地缓存：onAppear + 应用回到前台（didBecomeActive）时刷新
    //——用户从系统设置授权后切回本窗口即能看到状态变绿。直接读
    // AccessibilityChecker 的静态计算属性不会触发 SwiftUI 重绘，所以用
    // @State 显式持有并更新（无定时轮询，避免常驻唤醒）。
    @State private var accessibilityGranted = AccessibilityChecker.isTrusted
    @State private var screenRecordingGranted = AccessibilityChecker.isScreenRecordingTrusted
    @State private var microphoneGranted = AccessibilityChecker.isMicrophoneTrusted
    /// 上一次快照：用于检测「未授权 → 已授权」并弹出重启提示。
    @State private var lastSnapshot: TCCDiagnostics.TCCSnapshot?
    /// 用户点过「请求权限」的权限项（用于失配判定中的 everPrompted）。
    @State private var requestedPermissions: Set<AccessibilityChecker.PermissionKind> = []
    /// 用户点过「我已授权，但状态未更新」的权限项。
    @State private var userConfirmedGranted: Set<AccessibilityChecker.PermissionKind> = []
    /// 诊断区块数据（签名信息只在 onAppear 取一次，避免频繁起子进程）。
    @State private var codesignInfo: TCCDiagnostics.CodesignInfo?
    @State private var signingKind: TCCDiagnostics.SignatureKind = .other
    @State private var lastVerifiedAt: Date?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Settings.contentSpacing) {
                generalSection
                permissionsSection
                diagnosticsSection
            }
            .padding(DesignTokens.Settings.contentPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DesignTokens.Aurora.pageBackground)
        .onAppear {
            loadLaunchAtLoginStatus()
            refreshPermissionStatus()
            loadDiagnostics()
            lastSnapshot = TCCDiagnostics.snapshot()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            // Returning from System Settings is the meaningful refresh point;
            // avoid a permanent two-second polling wakeup.
            refreshAndDetectGranted()
        }
        .onReceive(NotificationCenter.default.publisher(for: .permissionStatusChanged)) { _ in
            refreshAndDetectGranted()
        }
    }

    // MARK: - General group-card

    private var generalSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "通用", systemImage: "gear")
            SettingsCard(spacing: 0) {
                HStack {
                    Text("开机时自动启动")
                        .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                        .foregroundStyle(.primary)
                    Spacer(minLength: 0)
                    Toggle("", isOn: $launchAtLogin)
                        .labelsHidden()
                        .accessibilityLabel("开机时自动启动")
                        .toggleStyle(.switch)
                        .tint(DesignTokens.Aurora.controlOn)
                        .controlSize(.small)
                        .onChange(of: launchAtLogin) { _, newValue in
                            toggleLaunchAtLogin(enabled: newValue)
                        }
                }
            }
        }
    }

    // MARK: - Permissions cards

    private var permissionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "权限", systemImage: "checkmark.shield")
            Text("需要以下权限才能正常运行，点击「请求权限」后会调用系统 API 并打开系统设置。完成授权并回到本窗口后，状态会自动刷新。")
                .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 560, alignment: .leading)
                .padding(.horizontal, 4)

            permissionRow(
                icon: "hand.point.up.left",
                title: "辅助功能",
                description: "拦截 ⌘⇥ 并切换窗口。",
                kind: .accessibility,
                granted: accessibilityGranted
            )
            permissionRow(
                icon: "rectangle.dashed.badge.record",
                title: "屏幕录制",
                description: "截图、录屏与窗口实时预览。",
                kind: .screenRecording,
                granted: screenRecordingGranted,
                footnote: "macOS 15 起系统设置已移除手动「+」添加：只有先点「请求权限」让本应用在系统中注册后，EasyMacTool 才会出现在列表里并可直接开关。若列表中仍看不到，点下方「重新注册屏幕录制」后重新打开系统设置。",
                footerAction: ("重新注册屏幕录制", {
                    // 先同步登记注册任务，再跳面板——openPrivacyPane 会等其落地。
                    AccessibilityChecker.triggerRegistrationOnly()
                    AccessibilityChecker.openPrivacyPane(for: .screenRecording)
                })
            )
            // 麦克风：仅服务于可选的「录制麦克风」。未开启该功能时以次要样式呈现，
            // 不参与启动时的权限检查（方案 D5）。
            permissionRow(
                icon: "mic",
                title: "麦克风",
                description: "录屏时录制麦克风声音。",
                kind: .microphone,
                granted: microphoneGranted,
                isSecondary: !Defaults.recordingMicrophoneEnabled,
                footnote: Defaults.recordingMicrophoneEnabled
                    ? nil
                    : "开启「录制麦克风」后需要此权限。"
            )
            keychainInformationRow
            // 输入监控（Input Monitoring）已移除：app 使用 .defaultTap 的
            // CGEventTap，运行时只需辅助功能权限（AX 是 IM 的超集，AX 授权
            // 后 IM 自动通过）。展示 IM 状态反而可能误导用户去追逐一个
            // 非必需的权限项。
            restartHintRow
        }
    }

    /// 授权后仍不生效时的重启入口（对齐 iShot 的「then relaunch iShot」话术）。
    /// macOS 的辅助功能/屏幕录制授权后经常需要重启进程才真正生效。
    private var restartHintRow: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("授权后若功能仍不生效，请在系统设置中确认授权已勾选，然后重启 EasyMacTool。")
                .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 560, alignment: .leading)
            borderlessLinkButton("重启 EasyMacTool") {
                TCCDiagnostics.relaunchApp()
            }
        }
        .padding(.horizontal, 4)
    }

    // MARK: - Diagnostics

    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "诊断", systemImage: "stethoscope")
            SettingsCard(spacing: 8) {
                diagnosticRow("签名方式", value: signingKind.displayName)
                SettingsRowDivider()
                diagnosticRow("Bundle ID", value: codesignInfo?.identifier ?? Bundle.main.bundleIdentifier ?? "未知")
                SettingsRowDivider()
                diagnosticRow("Team ID", value: codesignInfo?.teamID ?? "无（ad-hoc 签名）")
                SettingsRowDivider()
                diagnosticRow("CDHash", value: codesignInfo?.cdhash ?? "未知")
                SettingsRowDivider()
                diagnosticRow("上次权限验证通过", value: lastVerifiedText)
            }
            Text("CDHash 与签名方式用于排查「系统设置已授权但本应用仍读到未授权」。本应用使用开发签名，每次重新构建都会改变 CDHash；TCC 记录若不匹配，可用权限卡片上的「重置本应用的授权记录」清除旧记录后重新授权。")
                .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 560, alignment: .leading)
                .padding(.horizontal, 4)
        }
    }

    private func diagnosticRow(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .scaledSystemFont(DesignTokens.SettingsTypography.rowLabel)
                .foregroundStyle(.secondary)
                .frame(width: 140, alignment: .leading)
            Text(value)
                .scaledSystemFont(11, relativeTo: .caption)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .truncationMode(.middle)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private var lastVerifiedText: String {
        guard let lastVerifiedAt else { return "尚未通过完整权限检查" }
        return lastVerifiedAt.formatted(date: .abbreviated, time: .standard)
    }

    private func permissionRow(icon: String,
                               title: String,
                               description: String,
                               kind: AccessibilityChecker.PermissionKind,
                               granted: Bool?,
                               isSecondary: Bool = false,
                               footnote: String? = nil,
                               footerAction: (title: String, action: () -> Void)? = nil) -> some View {
        let isGranted = granted == true
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: DesignTokens.Settings.permCardGap) {
                // 权限图标：渐变淡底 chip，统一品牌语言。
                AuroraIconChip(systemName: icon, size: 34)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(title)
                            .scaledSystemFont(DesignTokens.SettingsTypography.permTitle, weight: .semibold)
                            .foregroundStyle(.primary)
                        statusPill(granted)
                    }
                    Text(description)
                        .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: DesignTokens.Settings.permActionsGap + 2) {
                        // 「请求权限」：品牌渐变主按钮，只请求本项权限 + 跳转系统设置。
                        Button("请求权限") {
                            requestPermission(kind)
                        }
                        .buttonStyle(AuroraPrimaryButtonStyle())
                        borderlessLinkButton("打开系统设置") {
                            openSystemSettings(kind)
                        }
                        if !isGranted {
                            borderlessLinkButton("我已授权，但状态未更新") {
                                confirmGranted(kind)
                            }
                        }
                    }
                    .padding(.top, DesignTokens.Settings.permActionsTop)
                }
                Spacer(minLength: 0)
            }
            if isDesync(kind, granted: isGranted) {
                desyncNotice(kind)
            }
            if let footnote {
                Text(footnote)
                    .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 40)
            }
            if let footerAction {
                borderlessLinkButton(footerAction.title, action: footerAction.action)
                    .padding(.leading, 34)
            }
        }
        // 次要样式只淡化内容，卡片背景（auroraSettingsCard）不受影响。
        .opacity(isSecondary ? 0.7 : 1)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .auroraSettingsCard()
    }

    /// 疑似 TCC 记录与当前签名失配（详见 TCCDiagnostics.isDesync）。
    private func isDesync(_ kind: AccessibilityChecker.PermissionKind, granted: Bool) -> Bool {
        TCCDiagnostics.isDesync(
            apiReportsTrusted: granted,
            userConfirmedGranted: userConfirmedGranted.contains(kind),
            everPrompted: requestedPermissions.contains(kind) || TCCDiagnostics.hasPromptedInitialPermissions
        )
    }

    /// 失配提示：橙字说明 + 一键重置入口。
    private func desyncNotice(_ kind: AccessibilityChecker.PermissionKind) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label("系统设置显示已授权，但本应用仍读到未授权 —— 权限记录与当前签名不一致。",
                  systemImage: "exclamationmark.triangle.fill")
                .scaledSystemFont(11, relativeTo: .caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            borderlessLinkButton("重置本应用的授权记录") {
                resetTCC(kind)
            }
        }
        .padding(.leading, 40)
    }

    private var keychainInformationRow: some View {
        let description = "用于保存本机生成的剪贴板历史 AES-GCM 加密密钥；不会读取其他应用、网站或账户密码；密钥仅限本设备使用且不通过 iCloud 同步。"
        return HStack(alignment: .top, spacing: DesignTokens.Settings.permCardGap) {
            AuroraIconChip(systemName: "key.fill", size: 34)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("钥匙串")
                        .scaledSystemFont(DesignTokens.SettingsTypography.permTitle, weight: .semibold)
                        .foregroundStyle(.primary)
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 8, weight: .bold))
                        Text("自动使用")
                            .scaledSystemFont(10, weight: .semibold, relativeTo: .caption2)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(DesignTokens.Colors.success))
                }
                Text(description)
                    .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .auroraSettingsCard()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("钥匙串，自动使用")
        .accessibilityHint(description)
    }

    /// 状态胶囊：已授权 = 绿底白字 check；未授权 = 红底白字叹号；
    /// 未知 = 灰底问号。替代原来孤立的 20pt 状态图标，语义更明确。
    private func statusPill(_ granted: Bool?) -> some View {
        let text: String
        let icon: String
        let bg: Color
        switch granted {
        case .some(true):
            text = "已授权"; icon = "checkmark"; bg = DesignTokens.Colors.success
        case .some(false):
            text = "未授权"; icon = "exclamationmark"; bg = DesignTokens.Colors.error
        case .none:
            text = "未知"; icon = "questionmark"; bg = Color(nsColor: .secondaryLabelColor)
        }
        return HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 8, weight: .bold))
            Text(text)
                .scaledSystemFont(10, weight: .semibold, relativeTo: .caption2)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(bg))
    }

    /// Borderless link button: 12pt 品牌 tint 色 + external-link icon。
    private func borderlessLinkButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text(title)
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: 12, weight: .regular))
            }
            .scaledSystemFont(DesignTokens.SettingsTypography.buttonSmall, weight: .medium)
            .foregroundStyle(DesignTokens.Aurora.tint)
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Launch at login

    private func loadLaunchAtLoginStatus() {
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    private func toggleLaunchAtLogin(enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Revert on failure.
            launchAtLogin = !enabled
        }
    }

    // MARK: - Permission requests

    private func refreshPermissionStatus() {
        accessibilityGranted = AccessibilityChecker.isTrusted
        screenRecordingGranted = AccessibilityChecker.isScreenRecordingTrusted
        microphoneGranted = AccessibilityChecker.isMicrophoneTrusted
        TCCDiagnostics.markVerifiedIfAllGranted()
        lastVerifiedAt = TCCDiagnostics.lastVerifiedAt
    }

    /// 刷新 + 检测「未授权 → 已授权」的转变并给出重启提示
    ///（对齐 iShot 的 “then relaunch iShot” 话术）。
    private func refreshAndDetectGranted() {
        let previous = lastSnapshot ?? TCCDiagnostics.snapshot()
        refreshPermissionStatus()
        let current = TCCDiagnostics.snapshot()
        lastSnapshot = current
        let newly = TCCDiagnostics.newlyGranted(from: previous, to: current)
        guard !newly.isEmpty else { return }
        let names = newly.map(\.displayName).joined(separator: "、")
        ToastWindow.show(message: "已授权「\(names)」。若功能仍不生效，请重启 EasyMacTool", duration: 4)
    }

    /// 只在 onAppear 取一次签名信息（codesign 是子进程调用，不宜频繁执行）。
    private func loadDiagnostics() {
        let info = TCCDiagnostics.codesignInfo()
        codesignInfo = info
        signingKind = TCCDiagnostics.signatureKind(for: info)
        lastVerifiedAt = TCCDiagnostics.lastVerifiedAt
    }

    /// 只请求本项权限（方案 D3），随后延迟刷新一次状态，
    /// 便于「请求后仍未授权」时立刻出现失配提示。
    private func requestPermission(_ kind: AccessibilityChecker.PermissionKind) {
        requestedPermissions.insert(kind)
        _ = AccessibilityChecker.request([kind])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            refreshPermissionStatus()
        }
    }

    /// 用户断言「系统设置里已经勾上了但状态没变」：记录该确认，
    /// 由 `isDesync` 决定是否给出重置入口。
    private func confirmGranted(_ kind: AccessibilityChecker.PermissionKind) {
        requestedPermissions.insert(kind)
        userConfirmedGranted.insert(kind)
        refreshPermissionStatus()
    }

    /// 一键重置本应用在该 TCC 服务下的授权记录（需先确认）。
    private func resetTCC(_ kind: AccessibilityChecker.PermissionKind) {
        let alert = NSAlert()
        alert.messageText = "重置「\(kind.displayName)」的授权记录？"
        alert.informativeText = "这会清除系统对本应用的该项授权记录，随后你需要在系统设置中重新勾选。适用于开发签名变化后权限记录与当前进程不一致的情况。"
        alert.addButton(withTitle: "重置")
        alert.addButton(withTitle: "取消")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        if TCCDiagnostics.resetTCC(kind) {
            userConfirmedGranted.remove(kind)
            ToastWindow.show(message: "已重置「\(kind.displayName)」，请在系统设置中重新授权", duration: 3)
            openSystemSettings(kind)
        } else {
            ToastWindow.show(message: "重置失败，请在终端执行 tccutil reset \(kind.displayName)", duration: 3)
        }
        refreshPermissionStatus()
    }

    // MARK: - Helpers

    /// 打开 macOS 系统设置到该项权限的隐私面板。
    /// 交给 AccessibilityChecker.openPrivacyPane：屏幕录制会先等 TCC 注册落地，
    /// 避免面板打开时列表里还没有本应用（用户会误判为「无法添加」）。
    private func openSystemSettings(_ kind: AccessibilityChecker.PermissionKind) {
        AccessibilityChecker.openPrivacyPane(for: kind)
    }
}
