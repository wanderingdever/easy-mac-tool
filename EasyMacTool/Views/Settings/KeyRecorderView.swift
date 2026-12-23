import AppKit
import CoreGraphics
import SwiftUI

/// A single button-like key-combo recorder matching `设置 · 剪切板.html`'s
/// `.key-recorder`: bordered box, mono font, inset shadow, shows the current
/// combo (e.g. ⌘⇧V); click to start recording, click again / Esc / 10s
/// timeout to cancel.
struct KeyRecorderView: View {
    @Binding var shortcut: CaptureShortcut
    var defaultShortcut = CaptureShortcut()
    /// Return a user-facing reason to reject a recorded combination.
    var validationMessage: (CGKeyCode, CGEventFlags) -> String? = { _, _ in nil }
    /// Shared mutex so only ONE recorder on screen can be recording at a time.
    var isGlobalRecording: Binding<Bool>
    /// 允许录制无修饰键（编辑器内快捷键用——仅在编辑器窗口生效，无全局
    /// 吞键风险）。默认 false：全局快捷键仍要求至少一个修饰键或功能键。
    var allowsBareKey: Bool = false

    @State private var recordingID: UUID?
    private var isRecording: Bool { recordingID != nil }
    @State private var rejectionMessage: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                button
                // 清除按钮恒占位：只在"已设置且非录制"时可点，其余状态透明
                // 占位——保证所有行（已设置/未设置/录制中）布局等宽对齐。
                clearButton
                    .opacity(isUnset || isRecording ? 0 : 1)
                    .disabled(isUnset || isRecording)
                Button {
                    applyShortcut(defaultShortcut)
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                }
                .buttonStyle(.plain)
                .help("恢复默认快捷键")
                .accessibilityLabel("恢复默认快捷键")
                .disabled(isGlobalRecording.wrappedValue || shortcut == defaultShortcut)
            }
            if let message = rejectionMessage ?? currentConflict {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(DesignTokens.Colors.error)
            }
        }
        .onDisappear { stopRecording() }
        .onChange(of: shortcut) { rejectionMessage = nil }
    }

    private var button: some View {
        Button {
            if isRecording {
                stopRecording()
            } else {
                startRecording()
            }
        } label: {
            Group {
                if isRecording {
                    Text("按下快捷键…")
                        .scaledSystemFont(DesignTokens.SettingsTypography.kbd, design: .monospaced)
                        .foregroundStyle(DesignTokens.Aurora.tint)
                } else {
                    // kbd: 14pt mono, 0.04em letter-spacing (~0.6 tracking).
                    // 与录制态同字号（DesignTokens.SettingsTypography.kbd），
                    // 避免录制/非录制切换时字号跳变。
                    Text(shortcut.displayString)
                        .scaledSystemFont(DesignTokens.SettingsTypography.kbd, design: .monospaced)
                        .tracking(0.6)
                        .foregroundStyle(isUnset ? DesignTokens.Aurora.muted : DesignTokens.Colors.foreground)
                }
            }
            // 固定宽度：所有行等宽居中，消除因内容长短（"⌘⇧A"/"未设置"/
            // "按下快捷键…"）造成的输入框左边缘错位。
            .frame(width: 104)
            .padding(.vertical, 5)
            .padding(.horizontal, 14)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Settings.navItemRadius + 2, style: .continuous)
                    .fill(DesignTokens.Aurora.cardSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Settings.navItemRadius + 2, style: .continuous)
                    .strokeBorder(
                        isRecording
                        ? AnyShapeStyle(DesignTokens.Aurora.accent)
                        : AnyShapeStyle(DesignTokens.Aurora.cardBorder),
                        lineWidth: isRecording ? 1.5 : 1
                    )
            )
            .animation(DesignTokens.Aurora.standard, value: isRecording)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("录制快捷键")
        .accessibilityValue(isRecording
                            ? "正在录制"
                            : shortcut.displayString)
        .accessibilityHint(isRecording ? "按下快捷键，或按 Escape 取消" : "按下后开始录制新的快捷键")
        .onHover { hovering in
            if hovering {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }
        .onExitCommand {
            // Esc cancels recording (only meaningful while recording).
            if isRecording { stopRecording() }
        }
    }

    private var isUnset: Bool { shortcut.isUnset }

    private var currentConflict: String? {
        isUnset ? nil : validationMessage(shortcut.keyCode, shortcut.modifiers)
    }

    /// 清除按钮：已设置快捷键时显示，点击后取消该功能快捷键。
    private var clearButton: some View {
        Button {
            clearShortcut()
        } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(DesignTokens.Colors.foreground.opacity(0.45))
        }
        .buttonStyle(.plain)
        .help("清除快捷键")
        .accessibilityLabel("清除快捷键")
        .onHover { hovering in
            if hovering {
                NSCursor.pointingHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    private func clearShortcut() {
        stopRecording()
        applyShortcut(CaptureShortcut())
    }

    private func applyShortcut(_ newValue: CaptureShortcut) {
        if !newValue.isUnset, let message = validationMessage(newValue.keyCode, newValue.modifiers) {
            rejectionMessage = message
            NSSound.beep()
            return
        }
        rejectionMessage = nil
        shortcut = newValue
        stopRecording()
    }

    private func startRecording() {
        guard !isRecording, !isGlobalRecording.wrappedValue,
              let id = HotkeyManager.shared.beginRecording(receive: record, cancel: stopRecording) else { return }
        rejectionMessage = HotkeyManager.shared.isTapHealthy ? nil : "仅能录入当前窗口收到的按键，系统快捷键可能仍会执行。"
        recordingID = id
        isGlobalRecording.wrappedValue = true
    }

    private func record(_ event: RecorderKey) {
        guard !event.isModifier else { return }
        let flags = CGEventFlags(rawValue: event.flags & ModifierBits.deviceMask)
        let modifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskShift, .maskControl]
        guard !flags.intersection(modifiers).isEmpty || allowsBareKey || KeyComboFormatter.isFunctionKey(event.keyCode) else {
            NSSound.beep()
            return
        }
        applyShortcut(CaptureShortcut(keyCode: event.keyCode, modifiers: flags))
    }

    private func stopRecording() {
        guard let recordingID else { return }
        HotkeyManager.shared.endRecording(recordingID)
        self.recordingID = nil
        isGlobalRecording.wrappedValue = false
    }
}
