import SwiftUI

/// Normalized to the complete, uncropped device image including its transparent margin.
nonisolated enum MouseDiagramModel {
    static let compactWidth: CGFloat = 176
    static let targetSize: CGFloat = 26
    static let masterPoints: [Int: CGPoint] = [
        0: CGPoint(x: 0.255, y: 0.210), 1: CGPoint(x: 0.615, y: 0.283),
        2: CGPoint(x: 0.493, y: 0.213), 3: CGPoint(x: 0.358, y: 0.59),
        4: CGPoint(x: 0.264, y: 0.497), 5: CGPoint(x: 0.170, y: 0.671)
    ]
    static func isMaster(_ name: String?) -> Bool {
        // MouseTransport appends the transport or receiver slot after a middle dot.
        guard let product = name?.split(separator: "·", maxSplits: 1).first else { return false }
        let model = product.lowercased().filter { $0.isLetter || $0.isNumber }
        return model.hasSuffix("mxmaster3") || model.hasSuffix("mxmaster3s")
    }

    static func rules(_ rules: [MouseRule], button: Int?) -> [MouseRule] {
        rules.filter { $0.trigger != .key && (button == nil || $0.button == button) }
    }

    static func name(_ key: Int) -> String {
        let names = ["左键", "右键", "中键", "后退侧键", "前进侧键", "拇指键"]
        return names.indices.contains(key) ? names[key] : "扩展键 \(key)"
    }
}

struct MouseDiagram: View {
    let device: MouseHardware?
    let active: Int?
    let select: (Int) -> Void

    var body: some View {
        VStack(spacing: 6) {
            if MouseDiagramModel.isMaster(device?.name) {
                Image("MXMaster3").resizable().aspectRatio(2/3, contentMode: .fit)
                    .overlay {
                        GeometryReader { proxy in
                            if let active, let point = MouseDiagramModel.masterPoints[active], proxy.size.width >= 230 {
                                let x = point.x * proxy.size.width
                                let y = point.y * proxy.size.height
                                Path { path in
                                    path.move(to: CGPoint(x: x, y: y))
                                    path.addLine(to: CGPoint(x: x + 28, y: y - 35))
                                    path.addLine(to: CGPoint(x: proxy.size.width - 60, y: y - 35))
                                }
                                .stroke(DesignTokens.Aurora.accent, lineWidth: 1.5).allowsHitTesting(false)
                                Text(MouseDiagramModel.name(active))
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(DesignTokens.Aurora.tint)
                                    .padding(.horizontal, 6).padding(.vertical, 3)
                                    .background(DesignTokens.Aurora.pageBackground, in: Capsule())
                                    .position(x: proxy.size.width - 30, y: y - 35)
                                    .allowsHitTesting(false).accessibilityHidden(true)
                            }
                            ForEach(MouseDiagramModel.masterPoints.keys.sorted(), id: \.self) { button in
                                if let p = MouseDiagramModel.masterPoints[button] {
                                    hotspot(button)
                                        .position(x: p.x * proxy.size.width, y: p.y * proxy.size.height)
                                }
                            }
                        }
                    }
            } else {
                Image(systemName: "computermouse.fill").resizable().scaledToFit()
                    .foregroundStyle(DesignTokens.Aurora.muted)
                    .frame(height: 136)
                HStack {
                    ForEach([0, 2, 1], id: \.self) { key in
                        Button(MouseDiagramModel.name(key)) { select(key) }
                            .tint(active == key ? DesignTokens.Aurora.tint : DesignTokens.Colors.foreground)
                            .buttonStyle(.borderless)
                    }
                }.padding(.top, 8)
            }
            if let active, !MouseDiagramModel.isMaster(device?.name) {
                Text(MouseDiagramModel.name(active))
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(DesignTokens.Aurora.tint)
            }
            if let level = device?.battery {
                Label("\(level)%", systemImage: "battery.75percent").font(.caption).foregroundStyle(DesignTokens.Aurora.muted)
            }
        }
    }

    private func hotspot(_ button: Int) -> some View {
        let chosen = active == button
        return Button { select(button) } label: {
            Circle()
                .fill(chosen ? DesignTokens.Aurora.accent : Color.black.opacity(0.5))
                .overlay(Circle().strokeBorder(.white, lineWidth: 1.5))
                .frame(width: chosen ? 16 : 10, height: chosen ? 16 : 10)
                .background(Circle().fill(chosen ? DesignTokens.Aurora.accent.opacity(0.35) : .clear).padding(-6))
                .frame(width: MouseDiagramModel.targetSize, height: MouseDiagramModel.targetSize).contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(MouseDiagramModel.name(button))
        .accessibilityAddTraits(chosen ? .isSelected : [])
        .help("查看" + MouseDiagramModel.name(button) + "映射")
    }
}
