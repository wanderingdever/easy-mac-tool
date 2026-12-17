import SwiftUI

/// Shared Aurora settings primitives. Feature-specific side effects remain in
/// each page's bindings; these views own presentation only.
struct SettingsSectionHeader: View {
    let title: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 8) {
            AuroraIconChip(systemName: systemImage, size: 26)
            Text(title)
                .scaledSystemFont(DesignTokens.SettingsTypography.sectionHeader, weight: .semibold)
                .foregroundStyle(.primary)
        }
    }
}

struct SettingsCard<Content: View>: View {
    private let spacing: CGFloat
    private let contentInsets: EdgeInsets
    private let content: Content

    init(
        spacing: CGFloat = 12,
        contentInsets: EdgeInsets = EdgeInsets(top: 14, leading: 14, bottom: 14, trailing: 14),
        @ViewBuilder content: () -> Content
    ) {
        self.spacing = spacing
        self.contentInsets = contentInsets
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            content
        }
        .padding(contentInsets)
        .frame(maxWidth: .infinity, alignment: .leading)
        .auroraSettingsCard()
    }
}

struct SettingsToggleRow: View {
    let title: String
    let description: String?
    @Binding var isOn: Bool

    init(title: String, description: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.description = description
        _isOn = isOn
    }

    var body: some View {
        HStack(alignment: description == nil ? .center : .top,
               spacing: DesignTokens.Settings.formRowGap) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .scaledSystemFont(DesignTokens.SettingsTypography.toggleTitle, weight: .medium)
                    .foregroundStyle(.primary)
                if let description {
                    Text(description)
                        .scaledSystemFont(DesignTokens.SettingsTypography.caption)
                        .foregroundStyle(DesignTokens.Aurora.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .accessibilityLabel(title)
                .accessibilityHint(description ?? "")
                .toggleStyle(MasterSwitchStyle(compact: true))
                .controlSize(.small)
                .padding(.top, description == nil ? 0 : 2)
        }
    }
}

struct SettingsRowDivider: View {
    var body: some View {
        Rectangle()
            .fill(DesignTokens.Aurora.insetSeparator)
            .frame(height: 1)
    }
}

/// Use the same tab order at narrow widths and during keyboard navigation.
struct SettingsTabs<Page: Hashable & RawRepresentable>: View where Page.RawValue == String {
    let pages: [Page]
    @Binding var selection: Page

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 4) {
                ForEach(pages, id: \.self) { item in
                    Button { selection = item } label: {
                        Text(item.rawValue)
                            .font(.system(size: 13, weight: item == selection ? .semibold : .medium))
                            .fixedSize()
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .foregroundStyle(item == selection ? DesignTokens.Aurora.onAction : DesignTokens.Colors.foreground)
                            .background(item == selection ? DesignTokens.Aurora.action : .clear, in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(item == selection ? .isSelected : [])
                    if item != pages.last { Divider().frame(height: 14).padding(.horizontal, 2) }
                }
            }.fixedSize()
            Picker("设置类别", selection: $selection) {
                ForEach(pages, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden()
        }
        .padding(.bottom, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { SettingsRowDivider() }
    }
}

/// Keep the main switch legible when the window is inactive.
struct MasterSwitchStyle: ToggleStyle {
    var compact = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            Capsule()
                .fill(configuration.isOn ? DesignTokens.Aurora.accent : DesignTokens.Aurora.muted)
                .frame(width: compact ? 36 : 46, height: compact ? 20 : 26)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle().fill(.white).frame(width: compact ? 16 : 22, height: compact ? 16 : 22).padding(2)
                }
                .overlay(Capsule().strokeBorder(DesignTokens.Colors.foreground.opacity(contrast == .increased ? 1 : 0.12)))
                .animation(reduceMotion ? nil : DesignTokens.Aurora.standard, value: configuration.isOn)
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.switch)
        }
    }
}
