import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SystemMonitorSettingsView: View {
    @EnvironmentObject private var settings: AppSettings
    @State private var metricDropTarget: MenuBarMetric?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Settings.contentSpacing) {
                if settings.systemMonitorEnabled {
                    MonitorPreview(visibility: MonitorVisibility(settings), metrics: orderedMetrics.filter { settings.menuBarMetrics[$0.settingsKey] == true },
                                   unit: TemperatureUnit(rawValue: settings.temperatureUnit) ?? .celsius)
                    samplingSection
                    menuBarMetricsSection
                    showSectionsSection
                } else {
                    ContentUnavailableView("系统监控已关闭", systemImage: "gauge",
                                           description: Text("开启后可查看实时数据并配置菜单栏指标。"))
                }
            }
            .padding(DesignTokens.Settings.contentPadding)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(DesignTokens.Aurora.pageBackground)
        .onAppear { SystemMonitor.shared.panelDidAppear() }
        .onDisappear { SystemMonitor.shared.panelDidDisappear() }
    }

    // MARK: - Sampling

    private var samplingSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "采样", systemImage: "timer")
            SettingsCard {
                HStack(spacing: DesignTokens.Settings.formRowGap) {
                    Text("刷新间隔")
                        .scaledSystemFont(DesignTokens.SettingsTypography.formLabel)
                        .foregroundStyle(.primary)
                        .frame(width: DesignTokens.Settings.formLabelWidth, alignment: .leading)
                    Picker("刷新间隔", selection: $settings.monitorInterval) {
                        Text("1 秒").tag(1)
                        Text("2 秒").tag(2)
                        Text("5 秒").tag(5)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 260)
                    Spacer(minLength: 0)
                }
                SettingsRowDivider()
                HStack(spacing: DesignTokens.Settings.formRowGap) {
                    Text("温度单位")
                        .scaledSystemFont(DesignTokens.SettingsTypography.formLabel)
                        .foregroundStyle(.primary)
                        .frame(width: DesignTokens.Settings.formLabelWidth, alignment: .leading)
                    Picker("温度单位", selection: $settings.temperatureUnit) {
                        Text("°C").tag(TemperatureUnit.celsius.rawValue)
                        Text("°F").tag(TemperatureUnit.fahrenheit.rawValue)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 160)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    // MARK: - Menu bar metrics

    private var menuBarMetricsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "菜单栏指标", systemImage: "menubar.rectangle")
            SettingsCard {
                Text("选择要在菜单栏显示的指标，可按住拖拽排序。")
                    .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                    .foregroundStyle(DesignTokens.Aurora.muted)
                ForEach(orderedMetrics) { metric in
                    metricRow(metric: metric)
                    if metric != orderedMetrics.last {
                        SettingsRowDivider()
                    }
                }
            }
        }
    }

    /// Metrics in persisted order, falling back to the default order.
    private var orderedMetrics: [MenuBarMetric] {
        MenuBarMetric.ordered(using: settings.menuBarMetricOrder).filter {
            $0.isAvailableOnCurrentHardware
        }
    }

    private func metricRow(metric: MenuBarMetric) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(DesignTokens.Aurora.muted)
                .padding(4)
                .contentShape(Rectangle())
                .draggable(MenuBarMetricDrag(metric: metric))
                .help("拖动以调整\(metric.title)的顺序")
                .accessibilityLabel("拖动\(metric.title)")
            Image(systemName: metric.symbolName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(DesignTokens.Aurora.muted)
                .frame(width: 20)
            Text(metric.title)
                .scaledSystemFont(DesignTokens.SettingsTypography.toggleTitle, weight: .medium)
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
            Toggle("", isOn: metricIsOn(metric))
                .labelsHidden()
                .accessibilityLabel("在菜单栏显示\(metric.title)")
                .toggleStyle(.switch)
                .tint(DesignTokens.Aurora.controlOn)
                .controlSize(.small)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .background(metricDropTarget == metric ? DesignTokens.Aurora.tint.opacity(0.12) : .clear)
        .dropDestination(for: MenuBarMetricDrag.self) { items, _ in
            metricDropTarget = nil
            guard let source = items.first?.metric,
                  orderedMetrics.contains(source),
                  let order = MenuBarMetric.moving(source, to: metric, in: settings.menuBarMetricOrder)
            else { return false }
            settings.menuBarMetricOrder = order
            return true
        } isTargeted: { targeted in
            if targeted {
                metricDropTarget = metric
            } else if metricDropTarget == metric {
                metricDropTarget = nil
            }
        }
    }

    private func metricIsOn(_ metric: MenuBarMetric) -> Binding<Bool> {
        Binding(
            get: { settings.menuBarMetrics[metric.settingsKey] ?? false },
            set: { newValue in
                settings.menuBarMetrics[metric.settingsKey] = newValue
            }
        )
    }

    // MARK: - Show sections (preview surface)

    private var showSectionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SettingsSectionHeader(title: "弹窗监控内容", systemImage: "chart.bar")
            SettingsCard {
                SettingsToggleRow(
                    title: "CPU 使用率与温度",
                    description: "显示 CPU 使用率、CPU 温度。",
                    isOn: $settings.monitorShowCPU)
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "GPU 使用率与温度",
                    description: "显示 GPU 使用率、GPU 温度。",
                    isOn: $settings.monitorShowGPU)
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "内存",
                    description: "显示内存用量与使用率，活动应用列表始终保留。",
                    isOn: $settings.monitorShowMemory)
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "网络",
                    description: "显示上行/下行速率。",
                    isOn: $settings.monitorShowNetwork)
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "磁盘",
                    description: "显示主磁盘空间占用率。",
                    isOn: $settings.monitorShowDisk)
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "功耗",
                    description: "显示整机功耗。",
                    isOn: $settings.monitorShowPower)
                SettingsRowDivider()
                SettingsToggleRow(title: "风扇转速", description: "显示风扇每分钟转数。",
                                  isOn: $settings.monitorShowFan)
            }
        }
    }
}

private struct MenuBarMetricDrag: Codable, Transferable {
    let metric: MenuBarMetric

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(exportedAs: "com.easy.easymactool.menu-bar-metric",
                                                   conformingTo: .data))
    }
}

private struct MonitorPreview: View {
    @ObservedObject private var monitor = SystemMonitor.shared
    let visibility: MonitorVisibility
    let metrics: [MenuBarMetric]
    let unit: TemperatureUnit

    var body: some View {
        SettingsCard {
            HStack {
                Text("菜单栏预览").font(.headline)
                Spacer()
                Image(systemName: "bolt.square.fill")
                ScrollView(.horizontal, showsIndicators: false) {
                    MetricLabel(snapshot: monitor.snapshot, metrics: metrics, unit: unit)
                        .fixedSize()
                }.frame(height: 26)
            }
            SettingsRowDivider()
            if visibility.enabled.isEmpty {
                Text("已隐藏全部监控指标，弹窗仅显示活动应用内存。").foregroundStyle(.secondary)
            } else {
                VStack(spacing: 10) {
                    SystemMonitorReadings(snapshot: monitor.snapshot, unit: unit, visibility: visibility)
                }.frame(maxWidth: 350)
            }
        }
    }

    private struct MetricLabel: NSViewRepresentable {
        let snapshot: SystemSnapshot
        let metrics: [MenuBarMetric]
        let unit: TemperatureUnit
        func makeNSView(context: Context) -> NSTextField { NSTextField(labelWithString: "") }
        func updateNSView(_ view: NSTextField, context: Context) {
            view.attributedStringValue = MenuBarMetricsRenderer.attributed(for: snapshot, metrics: metrics, temperatureUnit: unit)
        }
    }
}
