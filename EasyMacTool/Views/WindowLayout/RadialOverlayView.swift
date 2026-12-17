import AppKit
import SwiftUI

/// The radial menu shown while a layout trigger is held. It appears centered on
/// the mouse position. A center circle with the app logo (full screen) is
/// surrounded by 8 sectors; the sector matching the current mouse direction is
/// highlighted. Purely visual (the panel is click-through).
struct RadialOverlayView: View {
    @ObservedObject var controller: RadialLayoutController

    var body: some View {
        GeometryReader { geo in
            // 面板以鼠标为中心，拨盘绘制在面板几何中心即鼠标位置。
            let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
            ZStack {
                Color.clear
                RadialDial(center: center,
                           activeAction: controller.activeAction)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
    }
}

/// Draws the compact radial dial: 8 directional wedges around a center circle
/// that shows the app logo.
struct RadialDial: View {
    let center: CGPoint
    let activeAction: WindowLayoutAction?

    private let outerRadius: CGFloat = 56
    private let innerRadius: CGFloat = 20
    private let wedgeHalfSpan: Double = 22.5
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// 拨盘直径（外圈直径）。
    private var dialDiameter: CGFloat { outerRadius * 2 }
    /// 拨盘几何中心（相对拨盘 frame 的原点，即 frame 的中点）。
    private var dialCenter: CGPoint { CGPoint(x: outerRadius, y: outerRadius) }

    var body: some View {
        ZStack {
            ForEach(RadialSector.allCases, id: \.self) { sector in
                wedge(for: sector)
            }
            centerCircle
        }
        .frame(width: dialDiameter, height: dialDiameter)
        .position(center)
    }

    private func wedge(for sector: RadialSector) -> some View {
        let action = sector.action
        let isActive = activeAction == action
        let centerAngle = Self.swiftUIAngle(for: sector)
        let c = dialCenter
        let path = wedgePath(center: c, centerAngle: centerAngle)
        return ZStack {
            path
            .fill(isActive ? AnyShapeStyle(DesignTokens.Aurora.accent)
                           : AnyShapeStyle(DesignTokens.Aurora.cardSurface))
            .overlay(
                path.stroke(DesignTokens.Aurora.cardBorder, lineWidth: 1)
            )
            .animation(reduceMotion ? nil : DesignTokens.Aurora.standard, value: isActive)
            LayoutGlyph(action: action)
                .foregroundStyle(isActive ? DesignTokens.Aurora.onAction : DesignTokens.Colors.foreground)
                .frame(width: 15, height: 11)
                .position(x: c.x + 38 * cos(radians(centerAngle)), y: c.y + 38 * sin(radians(centerAngle)))
        }
    }

    private func wedgePath(center: CGPoint, centerAngle: Double) -> Path {
        Path { path in
            path.addArc(center: center,
                        radius: outerRadius,
                        startAngle: .degrees(centerAngle - wedgeHalfSpan),
                        endAngle: .degrees(centerAngle + wedgeHalfSpan),
                        clockwise: false)
            path.addLine(to: CGPoint(
                x: center.x + innerRadius * cos(radians(centerAngle + wedgeHalfSpan)),
                y: center.y + innerRadius * sin(radians(centerAngle + wedgeHalfSpan))
            ))
            path.addArc(center: center,
                        radius: innerRadius,
                        startAngle: .degrees(centerAngle + wedgeHalfSpan),
                        endAngle: .degrees(centerAngle - wedgeHalfSpan),
                        clockwise: true)
            path.closeSubpath()
        }
    }

    private var centerCircle: some View {
        let isActive = activeAction == .fullScreen
        return ZStack {
            Circle()
                .fill(isActive ? AnyShapeStyle(DesignTokens.Aurora.accent)
                               : AnyShapeStyle(DesignTokens.Aurora.cardSurface))
                .overlay(
                    Circle().strokeBorder(DesignTokens.Aurora.cardBorder, lineWidth: 1)
                )
                .frame(width: innerRadius * 2, height: innerRadius * 2)
                    .animation(reduceMotion ? nil : DesignTokens.Aurora.standard, value: isActive)
            Image(systemName: "bolt.fill")
                .font(.system(size: 19, weight: .semibold))
                .foregroundStyle(isActive ? DesignTokens.Aurora.onAction : DesignTokens.Aurora.tint)
        }
    }

    /// Visual (y-down) center angle in degrees for each sector.
    private static func swiftUIAngle(for sector: RadialSector) -> Double {
        switch sector {
        case .top: return -90
        case .topRight: return -45
        case .right: return 0
        case .bottomRight: return 45
        case .bottom: return 90
        case .bottomLeft: return 135
        case .left: return 180
        case .topLeft: return -135
        }
    }

    private func radians(_ degrees: Double) -> CGFloat {
        CGFloat(degrees * .pi / 180)
    }
}

/// Render the actual window fraction, converting from AppKit bottom-left coordinates.
struct LayoutGlyph: View {
    let action: WindowLayoutAction
    var body: some View {
        GeometryReader { geo in
            let rect = action.multiplyValues ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 2).strokeBorder(lineWidth: 1.2)
                Rectangle()
                    .frame(width: geo.size.width * rect.width, height: geo.size.height * rect.height)
                    .offset(x: rect.minX * geo.size.width, y: (1 - rect.maxY) * geo.size.height)
            }.clipShape(RoundedRectangle(cornerRadius: 2))
        }
        .accessibilityLabel(action.displayName)
    }
}
