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
                SystemMonitorPanel(snapshot: monitor.snapshot, apps: monitor.topMemoryApps,
                                   unit: TemperatureUnit(rawValue: settings.temperatureUnit) ?? .celsius,
                                   visibility: MonitorVisibility(settings))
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
        .background(SceneWindowReader { SettingsWindowSession.shared.menuWindow = $0 })
        .padding(12)
        .frame(width: settings.systemMonitorEnabled ? 360 : 216)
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
        SettingsWindowSession.shared.open(using: openWindow)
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

struct MonitorVisibility {
    enum Field: CaseIterable { case cpu, memory, gpu, disk, power, fan, network }
    let enabled: Set<Field>
    var hardware: [Field] { Field.allCases.filter { $0 != .network && enabled.contains($0) } }
    var hasTrends: Bool { !enabled.isDisjoint(with: [.cpu, .memory, .network]) }

    init(_ settings: AppSettings? = nil) {
        guard let settings else { enabled = Set(Field.allCases); return }
        enabled = Set(Field.allCases.filter {
            switch $0 {
            case .cpu: settings.monitorShowCPU
            case .memory: settings.monitorShowMemory
            case .gpu: settings.monitorShowGPU
            case .disk: settings.monitorShowDisk
            case .power: settings.monitorShowPower
            case .fan: settings.monitorShowFan
            case .network: settings.monitorShowNetwork
            }
        })
    }
}

struct SystemMonitorReadings: View {
    let snapshot: SystemSnapshot
    let unit: TemperatureUnit
    let visibility: MonitorVisibility

    var body: some View {
        if visibility.hasTrends {
            MonitorSummary(snapshot: snapshot, visibility: visibility)
            if !visibility.hardware.isEmpty { SettingsRowDivider() }
        }
        if !visibility.hardware.isEmpty {
            MonitorHardwareGrid(snapshot: snapshot, unit: unit, visibility: visibility)
        }
    }
}

struct SystemMonitorPanel: View {
    let snapshot: SystemSnapshot
    let apps: [ActiveAppMemoryInfo]
    let unit: TemperatureUnit
    var visibility = MonitorVisibility()
    @State private var pendingTermination: ActiveAppMemoryInfo?
    @ScaledMetric(relativeTo: .caption) private var rowHeight: CGFloat = 26

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !visibility.enabled.isEmpty {
                SystemMonitorReadings(snapshot: snapshot, unit: unit, visibility: visibility)
                SettingsRowDivider()
            }
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(DesignTokens.Aurora.tint)
                        .frame(width: 18)
                    Text("活动应用内存")
                        .scaledSystemFont(12, weight: .semibold)
                    Spacer()
                    if !apps.isEmpty {
                        Text("\(apps.count) 个应用")
                            .scaledSystemFont(11, relativeTo: .caption)
                            .foregroundStyle(DesignTokens.Aurora.muted)
                            .monospacedDigit()
                    }
                }
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(apps) { app in
                            ActiveAppRow(app: app) { pendingTermination = app }
                                .frame(height: rowHeight)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: rowHeight * CGFloat(apps.isEmpty ? 7 : min(7, apps.count)))
                .overlay {
                    if apps.isEmpty {
                        Text("暂无应用内存数据")
                            .font(.caption)
                            .foregroundStyle(DesignTokens.Aurora.muted)
                    }
                }
                .padding(.horizontal, -6)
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
        .padding(.horizontal, 6)
    }
}

struct MonitorHardwareGrid: View {
    let snapshot: SystemSnapshot
    let unit: TemperatureUnit

    var visibility = MonitorVisibility()

    var body: some View {
        let fields = visibility.hardware
        VStack(spacing: 8) {
            ForEach(Array(stride(from: 0, to: fields.count, by: 2)), id: \.self) { i in
                HStack(spacing: 12) {
                    cell(fields[i]).frame(maxWidth: .infinity)
                    if i + 1 < fields.count {
                        Rectangle().fill(DesignTokens.Aurora.insetSeparator).frame(width: 1)
                        cell(fields[i + 1]).frame(maxWidth: .infinity)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder private func cell(_ field: MonitorVisibility.Field) -> some View {
        switch field {
        case .cpu: reading("thermometer.medium", "CPU 温度", temperature(snapshot.cpuTemperature))
        case .memory: reading("memorychip", "内存", memoryText)
        case .gpu: reading("display", "GPU", gpuText)
        case .disk: reading("internaldrive", "磁盘占用", diskText)
        case .power: reading("bolt", "功耗", snapshot.power?.systemWatts.map(MetricFormat.watts))
        case .fan: reading("fanblades", "风扇转速", fanText, detail: fanDetail)
        case .network: EmptyView()
        }
    }

    private func reading(_ icon: String, _ label: String, _ value: String?, detail: String? = nil) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(DesignTokens.Aurora.tint)
                .frame(width: 16)
                .accessibilityHidden(true)
            Text(label)
                .scaledSystemFont(11, weight: .medium, relativeTo: .caption)
                .foregroundStyle(DesignTokens.Aurora.muted)
                .fixedSize()
            Spacer(minLength: 0)
            Text(value ?? "—")
                .scaledSystemFont(12, weight: .semibold, relativeTo: .caption)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .foregroundStyle(value == nil ? DesignTokens.Aurora.muted : DesignTokens.Colors.foreground)
        }
        .frame(minHeight: 16)
        .accessibilityElement(children: .combine)
        .help(label + "  " + (detail ?? value ?? "暂无数据"))
    }

    private func temperature(_ value: Double?) -> String? {
        value.map { MetricFormat.temperatureCompact($0, unit: unit) }
    }

    var gpuText: String? {
        let parts = [snapshot.gpuUsage.map(MetricFormat.percent), temperature(snapshot.gpuTemperature)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var memoryText: String? {
        guard let used = snapshot.memoryUsed, let total = snapshot.memoryTotal, total > 0 else { return nil }
        let usedText = MetricFormat.bytes(used)
        let totalText = MetricFormat.bytes(total)
        let suffix = " " + MetricFormat.scale(Double(total)).unit
        let amount = usedText.hasSuffix(suffix) ? String(usedText.dropLast(suffix.count)) : usedText
        return amount + " / " + totalText
    }

    private var diskText: String? {
        guard let devices = snapshot.disk?.devices,
              let disk = devices.first(where: { $0.isInternal }) ?? devices.first,
              let total = disk.totalBytes, total > 0, disk.usedBytes != nil else { return nil }
        return MetricFormat.percent(disk.usedFraction)
    }

    private var fans: [Double] {
        snapshot.fanSpeeds.filter { $0.isFinite && $0 >= 0 }
    }

    var fanText: String? {
        let speeds = fans
        guard let first = speeds.first else { return nil }
        if speeds.count == 1 { return String(format: "%.0f rpm", first) }
        if speeds.count == 2 { return String(format: "%.0f / %.0f", first, speeds[1]) }
        return String(format: "%.0f–%.0f", speeds.min() ?? first, speeds.max() ?? first)
    }

    private var fanDetail: String? {
        let speeds = fans
        return speeds.isEmpty ? nil : speeds.map { String(format: "%.0f", $0) }.joined(separator: " / ") + " rpm"
    }
}

/// All three trends are backed by the monitor's existing bounded history.
struct MonitorSummary: View {
    let snapshot: SystemSnapshot

    var visibility = MonitorVisibility()

    var body: some View {
        VStack(spacing: 12) {
            if visibility.enabled.contains(.cpu) {
                metric("cpu", "CPU", snapshot.cpuUsage.map(MetricFormat.percent) ?? "—", snapshot.cpuHistory)
            }
            if visibility.enabled.contains(.memory) {
                let used = Double(snapshot.memoryUsed ?? 0)
                let total = Double(snapshot.memoryTotal ?? 0)
                metric("memorychip", "内存", total > 0 ? MetricFormat.percent(used / total) : "—", snapshot.memoryHistory)
            }
            if visibility.enabled.contains(.network) {
                let down = snapshot.netDownBytesPerSec.map(MetricFormat.bytesPerSecCompact) ?? "—"
                let up = snapshot.netUpBytesPerSec.map(MetricFormat.bytesPerSecCompact) ?? "—"
                metric("network", "网络", "↓ \(down)\n↑ \(up)", snapshot.netDownHistory)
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

/// 悬停时在内存数值左侧显示退出按钮，保持数值列对齐。
private struct ActiveAppRow: View {
    let app: ActiveAppMemoryInfo
    let onRequestTermination: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            if let icon = app.icon {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 18, height: 18)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            } else {
                Image(systemName: "app")
                    .frame(width: 18, height: 18)
                    .foregroundStyle(DesignTokens.Aurora.muted)
            }
            Text(app.name)
                .scaledSystemFont(12, weight: .medium, relativeTo: .caption)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(app.name)
            Spacer(minLength: 0)
            Button(action: onRequestTermination) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DesignTokens.Aurora.tint)
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("退出" + app.name)
            .help("请求退出" + app.name)
            .opacity(isHovered ? 1 : 0)
            .allowsHitTesting(isHovered)
            Text(MetricFormat.bytes(app.memoryBytes))
                .scaledSystemFont(12, weight: .medium, relativeTo: .caption)
                .monospacedDigit()
                .foregroundStyle(isHovered ? DesignTokens.Colors.foreground : DesignTokens.Aurora.muted)
                .fixedSize()
                .frame(minWidth: 60, alignment: .trailing)
        }
        .padding(.horizontal, 6)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered
                      ? AnyShapeStyle(DesignTokens.Aurora.accent.opacity(0.10))
                      : AnyShapeStyle(.clear))
        )
        .auroraHover($isHovered)
        .accessibilityElement(children: .contain)
    }
}
