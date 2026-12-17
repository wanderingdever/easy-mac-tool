import Combine
import Foundation
import SwiftUI

/// 吸附预览的状态：目标区域的局部矩形（面板左上角为原点、y 向下）与显隐。
@MainActor
final class SnapPreviewModel: ObservableObject {
    /// 目标区域在预览面板内的局部矩形（SwiftUI 顶左原点坐标）。
    @Published var rect: CGRect = .zero
    @Published var isShown: Bool = false
}

struct SnapPreviewView: View {
    @ObservedObject var model: SnapPreviewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.clear
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(reduceTransparency
                      ? AnyShapeStyle(DesignTokens.Aurora.selected)
                      : AnyShapeStyle(DesignTokens.Aurora.accent.opacity(0.18)))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(DesignTokens.Aurora.accent, lineWidth: 2)
                )
                .shadow(color: DesignTokens.Aurora.floatShadowColor, radius: 10, y: 4)
                .frame(width: model.rect.width, height: model.rect.height)
                .offset(x: model.rect.minX, y: model.rect.minY)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .opacity(model.isShown ? 1 : 0)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: model.isShown)
        .allowsHitTesting(false)
    }
}
