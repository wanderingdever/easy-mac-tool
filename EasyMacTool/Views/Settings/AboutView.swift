import SwiftUI

/// 关于页（Aurora v2）：品牌渐变图标 + 名称 + 版本胶囊 + 描述 +
/// 三个功能 chip。图标使用全应用统一的 Aurora 品牌渐变，
/// 与侧栏头部、菜单栏弹窗的品牌头部一致。
struct AboutView: View {
    @State private var crashEntry: CrashLogReader.Entry?
    @State private var showCrashLog = false

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            // 品牌图标：Aurora 渐变实底圆角方块 + 白色闪电字形 + 外发光。
            ZStack {
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(DesignTokens.Aurora.brandGradient)
                Image(systemName: "bolt.fill")
                    .font(.system(size: 44, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: 96, height: 96)
            .shadow(color: DesignTokens.Aurora.brandGlow, radius: 18, y: 8)
            .padding(.bottom, 18)

            Text("EasyMacTool")
                .scaledSystemFont(22, weight: .bold, relativeTo: .title2)

            // 版本胶囊：品牌渐变淡底 + 渐变文字。
            Text("版本 \(appVersion)")
                .scaledSystemFont(11, weight: .medium, relativeTo: .caption)
                .monospacedDigit()
                .foregroundStyle(DesignTokens.Aurora.brandGradient)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(DesignTokens.Aurora.brandGradient.opacity(0.12))
                )
                .padding(.top, 8)

            Text("让您轻松使用 Mac")
                .scaledSystemFont(14)
                .foregroundStyle(.secondary)
                .padding(.top, 14)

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
                            .foregroundStyle(.secondary)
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
                    .foregroundStyle(.secondary)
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
                .foregroundStyle(DesignTokens.Aurora.brandGradient)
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
        .shadow(color: DesignTokens.Aurora.cardShadowColor, radius: 6, y: 2)
    }

    private var appVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        return "\(version)"
    }
}
