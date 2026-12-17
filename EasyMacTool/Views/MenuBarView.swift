import AppKit
import SwiftUI

struct MenuBarView: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var settings: AppSettings
    @ObservedObject private var monitor = SystemMonitor.shared
    /// 缺失的必需权限数量：>0 时在面板顶部显示授权入口。
    @State private var missingPermissionCount = AccessibilityChecker.missingPermissions.count

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if missingPermissionCount > 0 {
                permissionWarningRow
            }
            if settings.systemMonitorEnabled {
                SystemMonitorPanel(monitor: monitor,
                                   unit: TemperatureUnit(rawValue: settings.temperatureUnit) ?? .celsius)
                    .padding(.top, 8)
            }
            if settings.systemMonitorEnabled || missingPermissionCount > 0 {
                SettingsRowDivider().padding(.vertical, 8)
            }
            HStack(spacing: 8) {
                IconButton(icon: "gearshape", label: "设置", action: openSettings)
                IconButton(icon: "power", label: "退出", action: { NSApp.terminate(nil) })
            }
        }
        .padding(12)
        .frame(width: settings.systemMonitorEnabled ? 320 : 216)
        .foregroundStyle(DesignTokens.Colors.foreground)
        .background(DesignTokens.Aurora.cardSurface)
        .animation(reduceMotion ? nil : DesignTokens.Aurora.standard,
                   value: settings.systemMonitorEnabled)
        .onAppear {
            monitor.panelDidAppear()
            refreshPermissionWarning()
        }
        .onDisappear { monitor.panelDidDisappear() }
        // 权限状态变化（启动静默检查 / AX 撤销 / 恢复）时刷新警示行。
        .onReceive(NotificationCenter.default.publisher(for: .permissionStatusChanged)) { _ in
            refreshPermissionWarning()
        }
    }

    // MARK: - 权限警示行

    /// 缺权限时置顶显示：点击打开设置页并聚焦权限区。
    /// 替代「每次启动都弹系统框 + 拉系统设置」的打扰式引导（方案 D1）。
    private var permissionWarningRow: some View {
        Button(action: openPermissionSettings) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 1) {
                    Text("需要系统权限")
                        .scaledSystemFont(12, weight: .semibold)
                        .foregroundStyle(.primary)
                    Text("点此授权，否则部分功能不可用")
                        .scaledSystemFont(11, relativeTo: .caption)
                        .foregroundStyle(DesignTokens.Aurora.muted)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(DesignTokens.Aurora.muted)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.orange.opacity(0.12))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.bottom, 4)
    }

    private func refreshPermissionWarning() {
        missingPermissionCount = AccessibilityChecker.missingPermissions.count
    }


    /// 直接调用 openWindow 打开设置窗口，不再发送 .openSettings 通知——
    /// 通知会被 BlackEMenuBarIcon 接收再次调 openWindow，形成递归。
    private func openSettings() {
        openWindow(id: "settings")
        DispatchQueue.main.async {
            NSApp.activate()
        }
    }

    /// 打开设置窗口并让侧边栏切到「系统设置」区（权限警示行点击入口）。
    private func openPermissionSettings() {
        openSettings()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NotificationCenter.default.post(name: .focusPermissionSection, object: nil)
        }
    }
}

private struct IconButton: View {
    let icon: String
    let label: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Label(label, systemImage: icon)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isHovered ? DesignTokens.Aurora.tint : DesignTokens.Colors.foreground)
                .frame(maxWidth: .infinity, minHeight: 32)
                .background(isHovered ? DesignTokens.Aurora.selected : .clear, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .auroraHover($isHovered)
    }
}

private struct SystemMonitorPanel: View {
    @ObservedObject var monitor: SystemMonitor
    let unit: TemperatureUnit
    @State private var pendingTermination: ActiveAppMemoryInfo?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            MonitorSummary(snapshot: monitor.snapshot)
            valueRow(icon: "thermometer.medium", label: "CPU 温度", value: temperatureText(monitor.snapshot.cpuTemperature))
            valueRow(icon: "memorychip", label: "内存", value: memoryText)
            SettingsRowDivider()
            // 活动应用内存（超出高度可滚动）
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "memorychip")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DesignTokens.Aurora.tint)
                    Text("活动应用内存")
                        .scaledSystemFont(10, weight: .semibold, relativeTo: .caption2)
                        .foregroundStyle(DesignTokens.Aurora.muted)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(monitor.topMemoryApps) { app in
                            ActiveAppRow(app: app) {
                                pendingTermination = app
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 120)   // 固定高度，约 5 行，超出滚动
            }

            Rectangle()
                .fill(DesignTokens.Aurora.insetSeparator)
                .frame(height: 1)

            VStack(alignment: .leading, spacing: 4) {
                if monitor.snapshot.gpuUsage != nil || monitor.snapshot.gpuTemperature != nil {
                    valueRow(icon: "rectangle.connected.to.line.below",
                             label: "GPU",
                             value: gpuCombinedText)
                }
                if let disk = primaryDisk(from: monitor.snapshot.disk) {
                    valueRow(icon: "internaldrive",
                             label: "磁盘占用",
                             value: MetricFormat.percent(disk.usedFraction))
                }
                if let watts = monitor.snapshot.power?.systemWatts {
                    valueRow(icon: "powerplug.fill",
                             label: "功耗",
                             value: MetricFormat.watts(watts))
                }
                if !monitor.snapshot.fanSpeeds.isEmpty {
                    valueRow(icon: "fanblades",
                             label: "风扇转速",
                             value: monitor.snapshot.fanSpeeds.map { String(Int($0.rounded())) }.joined(separator: "/"))
                }
            }
        }
        .alert("退出应用？", isPresented: Binding(
            get: { pendingTermination != nil },
            set: { if !$0 { pendingTermination = nil } }
        )) {
            Button("取消", role: .cancel) { pendingTermination = nil }
            Button("退出", role: .destructive) {
                if let app = pendingTermination {
                    NSRunningApplication(processIdentifier: app.pid)?.terminate()
                }
                pendingTermination = nil
            }
        } message: {
            Text("将请求 \(pendingTermination?.name ?? "该应用") 退出，请先确认未保存的内容。")
        }
        .padding(.horizontal, 8)
    }

    private func valueRow(icon: String, label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(DesignTokens.Aurora.tint)
                .frame(width: 16)
            Text(label)
                .scaledSystemFont(11, weight: .medium, relativeTo: .caption)
                .foregroundStyle(DesignTokens.Aurora.muted)
            Spacer(minLength: 0)
            Text(value)
                .scaledSystemFont(11, weight: .semibold, design: .monospaced,
                                  relativeTo: .caption)
                .monospacedDigit()
                .foregroundStyle(.primary)
        }
    }

    private func temperatureText(_ value: Double?) -> String {
        guard let value else { return "--" }
        return MetricFormat.temperatureCompact(value, unit: unit)
    }

    private func usageText(_ value: Double?) -> String {
        guard let value else { return "--" }
        return MetricFormat.percent(value)
    }

    private var gpuCombinedText: String {
        let usage = monitor.snapshot.gpuUsage.map { usageText($0) }
        let temp = monitor.snapshot.gpuTemperature.map { temperatureText($0) }
        switch (usage, temp) {
        case let (u?, t?): return "\(u)｜\(t)"
        case let (u?, nil): return u
        case let (nil, t?): return t
        case (nil, nil): return "--"
        }
    }

    private var memoryText: String {
        let used = monitor.snapshot.memoryUsed
        let total = monitor.snapshot.memoryTotal
        guard let used, let total, total > 0 else { return "--" }
        return "\(MetricFormat.bytes(used)) / \(MetricFormat.bytes(total))"
    }

    private func primaryDisk(from reading: DiskReading?) -> DiskDeviceReading? {
        guard let devices = reading?.devices, !devices.isEmpty else { return nil }
        return devices.first(where: { $0.isInternal }) ?? devices.first
    }
}

/// All three trends are backed by the monitor's existing bounded history.
struct MonitorSummary: View {
    let snapshot: SystemSnapshot

    var body: some View {
        VStack(spacing: 12) {
            metric("cpu", "CPU", snapshot.cpuUsage.map(MetricFormat.percent) ?? "—", snapshot.cpuHistory)
            let used = Double(snapshot.memoryUsed ?? 0)
            let total = Double(snapshot.memoryTotal ?? 0)
            metric("memorychip", "内存", total > 0 ? MetricFormat.percent(used / total) : "—", snapshot.memoryHistory)
            if let down = snapshot.netDownBytesPerSec, let up = snapshot.netUpBytesPerSec {
                metric("network", "网络", "↓ \(MetricFormat.bytesPerSecCompact(down))\n↑ \(MetricFormat.bytesPerSecCompact(up))",
                       snapshot.netDownHistory)
            }
        }.padding(.bottom, 4)
    }

    private func metric(_ icon: String, _ name: String, _ value: String, _ history: [Double]) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).frame(width: 18)
            Text(name).fontWeight(.medium)
            Spacer(minLength: 0)
            Text(value).font(.system(size: name == "网络" ? 11 : 16, weight: .semibold))
                .monospacedDigit().multilineTextAlignment(.trailing).fixedSize()
            Canvas { context, size in
                let values = history.suffix(36)
                guard values.count > 1 else { return }
                let peak = max(values.max() ?? 0, 0.0001)
                var path = Path()
                for (i, y) in values.enumerated() {
                    let pt = CGPoint(x: CGFloat(i) * size.width / CGFloat(values.count - 1),
                                     y: 2 + (1 - max(0, y) / peak) * (size.height - 4))
                    if i == 0 { path.move(to: pt) } else { path.addLine(to: pt) }
                }
                context.stroke(path, with: .color(DesignTokens.Aurora.accent), lineWidth: 1.6)
            }
            .frame(width: 76, height: 26).accessibilityHidden(true)
        }
    }
}

/// 活动应用内存行：图标 + 名称 + 内存大小；hover 时行尾出现关闭按钮，点击退出该应用。
private struct ActiveAppRow: View {
    let app: ActiveAppMemoryInfo
    let onRequestTermination: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            if let icon = app.icon {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 16, height: 16)
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            } else {
                Image(systemName: "app")
                    .frame(width: 16, height: 16)
                    .foregroundStyle(DesignTokens.Aurora.muted)
            }
            Text(app.name)
                .scaledSystemFont(11, weight: .medium, relativeTo: .caption)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            Text(MetricFormat.bytes(app.memoryBytes))
                .scaledSystemFont(11, weight: .semibold, design: .monospaced,
                                  relativeTo: .caption)
                .monospacedDigit()
                .foregroundStyle(isHovered ? DesignTokens.Colors.foreground : DesignTokens.Aurora.muted)
            if isHovered {
                Button {
                    onRequestTermination()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(DesignTokens.Aurora.tint)
                }
                .buttonStyle(.plain)
                .help("关闭将直接退出应用，请注意保存数据")
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered
                      ? AnyShapeStyle(DesignTokens.Aurora.accent.opacity(0.10))
                      : AnyShapeStyle(.clear))
        )
        .auroraHover($isHovered)
        .accessibilityLabel(app.name)
    }
}
