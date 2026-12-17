import SwiftUI

/// 与侧栏头部、菜单栏弹窗的品牌头部一致。
struct AboutView: View {
    @State private var crashEntry: CrashLogReader.Entry?
    @State private var showCrashLog = false

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            Image(nsImage: NSApp.applicationIconImage).resizable()
                .frame(width: 84, height: 84)
                .padding(.bottom, 18)

            Text("EasyMacTool")
                .scaledSystemFont(22, weight: .bold, relativeTo: .title2)

            Text("版本 \(appVersion)")
                .scaledSystemFont(11, weight: .medium, relativeTo: .caption)
                .monospacedDigit()
                .foregroundStyle(DesignTokens.Aurora.tint)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(DesignTokens.Aurora.accent.opacity(0.12))
                )
                .padding(.top, 8)

            Text("窗口管理、鼠标与键盘、剪切板、截图录屏和系统监控")
                .scaledSystemFont(14)
                .foregroundStyle(DesignTokens.Aurora.muted)
                .padding(.top, 14)

            if let url = URL(string: "https://github.com/wanderingdever/easy-mac-tool/releases") {
                Link("查看版本发布记录", destination: url).foregroundStyle(DesignTokens.Aurora.tint).padding(.top, 12)
            }

            crashLogSection
                .padding(.top, 28)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(EdgeInsets(top: 32, leading: 48, bottom: 36, trailing: 48))
        .background(DesignTokens.Aurora.pageBackground)
        .onAppear { crashEntry = CrashLogReader.latestLogFile() }
        .sheet(isPresented: $showCrashLog) { crashLogSheet }
    }

    // MARK: - 崩溃日志

    private var crashLogSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("崩溃日志")
                .scaledSystemFont(13, weight: .semibold)
                .foregroundStyle(.primary)

            if let crashEntry {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("最新崩溃报告")
                            .scaledSystemFont(12, weight: .medium)
                            .foregroundStyle(.primary)
                        Text(crashEntry.date.formatted(date: .abbreviated, time: .shortened))
                            .scaledSystemFont(11, relativeTo: .caption)
                            .foregroundStyle(DesignTokens.Aurora.muted)
                            .monospacedDigit()
                    }
                    Spacer(minLength: 0)
                    Button("查看") { showCrashLog = true }
                        .controlSize(.small)
                    Button("清除") {
                        CrashLogReader.deleteAllLogs()
                        self.crashEntry = CrashLogReader.latestLogFile()
                    }
                    .controlSize(.small)
                }
            } else {
                Text("暂无崩溃记录")
                    .scaledSystemFont(12)
                    .foregroundStyle(DesignTokens.Aurora.muted)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(DesignTokens.Aurora.cardSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DesignTokens.Aurora.cardBorder, lineWidth: 1)
        )
    }

    private var crashLogSheet: some View {
        VStack(spacing: 0) {
            HStack {
                Text("崩溃日志")
                    .scaledSystemFont(14, weight: .semibold)
                Spacer()
                Button("关闭") { showCrashLog = false }
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(14)

            Divider()

            ScrollView {
                if let url = crashEntry?.url {
                    Text(CrashLogReader.readableText(at: url))
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                }
            }
        }
        .frame(width: 560, height: 480)
        .background(DesignTokens.Aurora.pageBackground)
    }

    private func featureChip(icon: String, title: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(DesignTokens.Aurora.tint)
            Text(title)
                .scaledSystemFont(12, weight: .medium, relativeTo: .caption)
                .foregroundStyle(.primary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(DesignTokens.Aurora.cardSurface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(DesignTokens.Aurora.cardBorder, lineWidth: 1)
        )
    }

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        return "\(version)"
    }
}
