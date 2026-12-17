import AppKit
import SwiftUI

/// Shared sRGB palette. NSColor stays dynamic for both SwiftUI and AppKit.
nonisolated enum WarmPalette {
    static func rgb(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255,
                green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    static func pair(_ light: Int, _ dark: Int, contrast: (Int, Int)? = nil) -> NSColor {
        let normal = (rgb(light), rgb(dark))
        let strong = contrast.map { (rgb($0.0), rgb($0.1)) } ?? normal
        return NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua,
                                                     .accessibilityHighContrastDarkAqua])
            switch match {
            case .accessibilityHighContrastAqua: return strong.0
            case .accessibilityHighContrastDarkAqua: return strong.1
            case .darkAqua: return normal.1
            default: return normal.0
            }
        }
    }

    static let page = pair(0xFCF8F4, 0x211E1B)
    static let sidebar = pair(0xF3EBE3, 0x292521)
    static let surface = pair(0xFFFCF9, 0x312C27)
    static let accent = pair(0xE94B0A, 0xFF8048)
    static let selection = pair(0xFFE1D0, 0x543325)
    static let ink = pair(0x241E19, 0xF7EFE8, contrast: (0x000000, 0xFFFFFF))
    static let secondary = pair(0x76695F, 0xBDAFA4, contrast: (0x45382E, 0xF5E8DF))
    static let line = pair(0xE8DED5, 0x463D35, contrast: (0x8A7B70, 0xA58D7A))
    static let link = pair(0xA33407, 0xFFAB7D, contrast: (0x822300, 0xFFD3B8))
    static let action = pair(0xC63E06, 0xFF8048)
    static let onAction = pair(0xFFFFFF, 0x241E19)
}

enum DesignTokens {
    // MARK: - Radii
    enum Radius {
        static let card: CGFloat = 12
        static let cell: CGFloat = 14
        static let control: CGFloat = 8
        static let small: CGFloat = 6
        static let panel: CGFloat = 16
    }

    // MARK: - Spacing
    enum Spacing {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 20
        static let xl: CGFloat = 24
    }

    // MARK: - Semantic colors
    enum Colors {
        /// Primary text on warm backgrounds.
        static let foreground = Color(nsColor: WarmPalette.ink)
        /// `--state-success` — granted status / toggle-on.
        static let success = Color(nsColor: WarmPalette.pair(0x237349, 0x2A724E))
        /// `--state-error` — denied status / destructive.
        static let error = Color(nsColor: WarmPalette.pair(0xB22F29, 0xFF918B))
        /// `--state-error-surface` #ffecea — destructive hover background.
        static let errorSurface = dynamicColor(
            light: Color(red: 1.000, green: 0.925, blue: 0.918),     // #ffecea
            dark: Color(red: 0.290, green: 0.149, blue: 0.149)
        )
    }

    // MARK: - Settings typography
    enum SettingsTypography {
        static let navItem: CGFloat = 14
        /// Sidebar title (EasyMacTool) — 13pt semibold.
        static let sidebarTitle: CGFloat = 13
        static let pageTitle: CGFloat = 24
        static let sectionHeader: CGFloat = 16
        /// Group header (通用) — 13pt semibold.
        static let groupHeader: CGFloat = 13
        static let subHeader: CGFloat = 16
        /// Section caption / footer / desc — 12pt.
        static let caption: CGFloat = 12
        /// Form label — 13pt.
        static let formLabel: CGFloat = 13
        static let toggleTitle: CGFloat = 14
        /// Row label — 13pt.
        static let rowLabel: CGFloat = 13
        /// Slider range labels — 11pt.
        static let sliderRange: CGFloat = 11
        /// Slider value (mono) — 13pt.
        static let sliderValue: CGFloat = 13
        /// Key recorder kbd (mono) — 14pt.
        static let kbd: CGFloat = 14
        /// Permission title — 15pt semibold.
        static let permTitle: CGFloat = 15
        /// Small button — 12pt.
        static let buttonSmall: CGFloat = 12
    }

    // MARK: - Settings layout constants
    enum Settings {
        static let sidebarWidth: CGFloat = 180
        static let toolbarHeight: CGFloat = 48
        static let navItemHeight: CGFloat = 42
        static let navItemRadius: CGFloat = 6
        static let navItemHPadding: CGFloat = 10
        static let navItemVPadding: CGFloat = 0
        static let navItemIconSize: CGFloat = 16
        static let navItemGap: CGFloat = 8
        static let formRowMinHeight: CGFloat = 36
        static let formSectionRadius: CGFloat = 8
        static let splitRadius: CGFloat = 8
        static let contentPadding = EdgeInsets(top: 20, leading: 24, bottom: 20, trailing: 24)
        static let contentSpacing: CGFloat = 20
        /// Section body margin-top + inter-row gap (design: mt 14, gap 12).
        static let sectionBodyTop: CGFloat = 14
        static let sectionBodyGap: CGFloat = 12
        /// Form row label width + row gap (design: label 80, gap 14).
        static let formLabelWidth: CGFloat = 80
        static let formRowGap: CGFloat = 14
        /// Group card padding/row metrics (design: row padding 10/14, min-h 34).
        static let groupCardRadius: CGFloat = 12
        static let groupRowHPadding: CGFloat = 14
        static let groupRowVPadding: CGFloat = 10
        /// Permission card metrics (design: padding 12, gap 12, status 20).
        static let permCardPadding: CGFloat = 12
        static let permCardGap: CGFloat = 12
        static let permStatusSize: CGFloat = 20
        static let permActionsGap: CGFloat = 6
        static let permActionsTop: CGFloat = 10
    }

    enum ClipboardLayout {
        static let cardWidth: CGFloat = 230
        static let cardSpacing: CGFloat = 12
        static let stripHorizontalPadding: CGFloat = 16
    }

    /// Builds an adaptive `Color` from explicit light/dark values.
    /// Used for design tokens that have no exact native semantic equivalent.
    static func dynamicColor(light: Color, dark: Color) -> Color {
        Color(NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [
                .darkAqua,
                .vibrantDark,
                .accessibilityHighContrastDarkAqua,
                .accessibilityHighContrastVibrantDark
            ]) != nil {
                return NSColor(dark)
            }
            return NSColor(light)
        })
    }

    enum FilterDot {
        static let all = Aurora.muted
        static let text = Aurora.accent
        static let link = Color(nsColor: WarmPalette.pair(0x427764, 0x8AC7A8))
        static let image = Color(nsColor: WarmPalette.pair(0x99583D, 0xE9A183))
        static let file = Color(nsColor: WarmPalette.pair(0xAF6A0B, 0xFFBE61))
        static let color = Color(nsColor: WarmPalette.pair(0xAA455C, 0xFB91A1))
    }

    enum Aurora {
        static let accent = Color(nsColor: WarmPalette.accent)
        static let selected = Color(nsColor: WarmPalette.selection)
        static let muted = Color(nsColor: WarmPalette.secondary)
        static let tint = Color(nsColor: WarmPalette.link)
        static let controlOn = accent
        static let action = Color(nsColor: WarmPalette.action)
        static let onAction = Color(nsColor: WarmPalette.onAction)
        static let pageBackground = Color(nsColor: WarmPalette.page)
        static let cardSurface = Color(nsColor: WarmPalette.surface)
        static let cardBorder = Color(nsColor: WarmPalette.line)
        static let sidebarBackground = Color(nsColor: WarmPalette.sidebar)
        static let insetSeparator = cardBorder
        static let floatShadowColor = Color.black.opacity(0.14)
        static let glassSheen = cardSurface.opacity(0.86)

        // MARK: 动画曲线（全应用统一）
        /// 标准过渡：hover / 选中切换。
        static let standard = Animation.easeOut(duration: 0.16)
        /// 弹性入场：浮层、预览弹入。
        static let springy = Animation.spring(response: 0.35, dampingFraction: 0.82)
    }
}

// MARK: - Aurora 共享组件

/// Shared icon treatment for section headings and utility panels.
struct AuroraIconChip: View {
    let systemName: String
    var size: CGFloat = 26
    var solid: Bool = false

    var body: some View {
        let radius = size * 0.28
        ZStack {
            if solid {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(DesignTokens.Aurora.accent)
                Image(systemName: systemName)
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
            } else {
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(DesignTokens.Aurora.accent.opacity(0.14))
                Image(systemName: systemName)
                    .font(.system(size: size * 0.46, weight: .semibold))
                    .foregroundStyle(DesignTokens.Aurora.tint)
            }
        }
        .frame(width: size, height: size)
    }
}

/// kbd 快捷键胶囊：等宽字体 + 表面填充 + 发丝描边。
/// 用于菜单快捷键、切换器底部操作提示。
struct AuroraKbd: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(DesignTokens.Aurora.muted)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(DesignTokens.Aurora.cardBorder, lineWidth: 1)
            )
    }
}

struct AuroraPrimaryButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(DesignTokens.Aurora.onAction)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(DesignTokens.Aurora.action)
            )
            .opacity(isEnabled ? 1 : 0.5)
            .scaleEffect(reduceMotion ? 1 : (configuration.isPressed ? 0.97 : 1.0))
            .animation(reduceMotion ? nil : DesignTokens.Aurora.standard,
                       value: configuration.isPressed)
    }
}

/// View 扩展：设置分组卡片容器样式（表面填充 + 发丝描边 + 浮起阴影）。
extension View {
    func scaledSystemFont(_ size: CGFloat,
                          weight: Font.Weight = .regular,
                          design: Font.Design = .default,
                          relativeTo textStyle: Font.TextStyle = .body) -> some View {
        modifier(ScaledSystemFontModifier(size: size,
                                          weight: weight,
                                          design: design,
                                          relativeTo: textStyle))
    }
    func auroraSettingsCard(cornerRadius: CGFloat = 12) -> some View {
        self
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(DesignTokens.Aurora.cardSurface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(DesignTokens.Aurora.cardBorder, lineWidth: 1)
            )
    }

    /// Standard hover-state plumbing used by controls across the app. Controls
    /// keep ownership of styling while animation and Reduce Motion behavior
    /// stay consistent.
    func auroraHover(
        _ isHovered: Binding<Bool>,
        animated: Bool = true,
        onHoverChange: ((Bool) -> Void)? = nil
    ) -> some View {
        modifier(AuroraHoverModifier(
            isHovered: isHovered,
            animated: animated,
            onHoverChange: onHoverChange
        ))
    }
}

private struct ScaledSystemFontModifier: ViewModifier {
    @ScaledMetric private var size: CGFloat
    let weight: Font.Weight
    let design: Font.Design

    init(size: CGFloat, weight: Font.Weight, design: Font.Design, relativeTo: Font.TextStyle) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: relativeTo)
        self.weight = weight
        self.design = design
    }

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: weight, design: design))
    }
}

private struct AuroraHoverModifier: ViewModifier {
    @Binding var isHovered: Bool
    let animated: Bool
    let onHoverChange: ((Bool) -> Void)?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.onHover { hovering in
            onHoverChange?(hovering)
            if animated, !reduceMotion {
                withAnimation(DesignTokens.Aurora.standard) { isHovered = hovering }
            } else {
                isHovered = hovering
            }
        }
    }
}
