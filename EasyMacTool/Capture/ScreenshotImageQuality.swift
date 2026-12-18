import Foundation

nonisolated enum ScreenshotImageQuality: String, CaseIterable {
    case original
    case compressed

    static let defaultValue: ScreenshotImageQuality = .original

    @MainActor var localizedTitle: String {
        switch self {
        case .original: return L10n.screenshotQualityOriginal
        case .compressed: return L10n.screenshotQualityCompressed
        }
    }

    @MainActor var localizedHint: String {
        switch self {
        case .original: return L10n.screenshotQualityOriginalHint
        case .compressed: return L10n.screenshotQualityCompressedHint
        }
    }

    var fileExtension: String {
        switch self {
        case .original: return "png"
        case .compressed: return "compressed.png"
        }
    }

    /// fileExtension 的单段规范形式（"compressed.png" → "png"），
    /// 供 NSSavePanel allowedContentTypes 等只接受单一扩展名的 API 使用。
    var canonicalFileExtension: String {
        fileExtension.split(separator: ".").last.map(String.init) ?? "png"
    }

    var contentType: String {
        "image/png"
    }

    var usesLossyCompression: Bool {
        self == .compressed
    }
}
