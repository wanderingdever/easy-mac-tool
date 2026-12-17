import SwiftUI

/// 切换器大预览面板内容：等比放大的窗口预览图 + 玻璃圆角背景 + 底部标题。
/// 无缓存预览的离屏窗口回退到应用图标，并按开关叠加状态角标。
struct SwitcherPreviewView: View {
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @ObservedObject var item: WindowItem
    /// 是否显示离屏状态角标（复用全局角标开关）。
    var showStatusBadges: Bool = true

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(DesignTokens.Aurora.cardSurface.opacity(opaque ? 1 : 0.96))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(DesignTokens.Aurora.cardBorder, lineWidth: 1)
                )

            VStack(spacing: 10) {
                previewImage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Text(item.title)
                    .scaledSystemFont(13, weight: .medium)
                    .lineLimit(1)
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
            }
            .padding(14)
        }
        .overlay(alignment: .topTrailing) {
            if showStatusBadges, let symbol = stateSymbol {
                Image(systemName: symbol)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(.regularMaterial))
                    .overlay(Circle().stroke(Color.primary.opacity(0.12), lineWidth: 1))
                    .padding(12)
            }
        }
    }

    @ViewBuilder
    private var previewImage: some View {
        if let image = item.latestImage {
            Image(decorative: image, scale: 1.0)
                .resizable()
                .aspectRatio(contentMode: .fit)
        } else if let icon = item.appIcon {
            Image(nsImage: icon)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 180, height: 180)
        } else {
            Image(systemName: "rectangle.slash")
                .font(.system(size: 60))
                .foregroundStyle(DesignTokens.Aurora.muted)
        }
    }

    private var stateSymbol: String? {
        switch item.windowState {
        case .minimized: return "minus.rectangle.fill"
        case .hidden: return "eye.slash.fill"
        case .visible: return nil
        }
    }
}
