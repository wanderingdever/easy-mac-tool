import AppKit
import UniformTypeIdentifiers

// 合并的值类型输入整体 nonisolated：纯数据（UUID/String/NSImage/几何值），
// 后台渲染线程（ImageMergeRenderer.render(snapshot:)）直接消费。
nonisolated enum ImageMergeTemplate: Int, CaseIterable {
    case horizontal
    case vertical
    case grid
    case longStitch

    @MainActor var title: String {
        switch self {
        case .horizontal: return L10n.imageMergeTemplateHorizontal
        case .vertical: return L10n.imageMergeTemplateVertical
        case .grid: return L10n.imageMergeTemplateGrid
        case .longStitch: return L10n.imageMergeTemplateLongStitch
        }
    }
}

nonisolated enum ImageMergeBackground {
    case transparent
    case solid(NSColor)
}

nonisolated struct ImageMergeItem {
    let id: UUID
    let displayName: String
    let image: NSImage
    let originalSize: NSSize
    var offset: NSPoint
    var scale: CGFloat

    init(displayName: String, image: NSImage) {
        id = UUID()
        self.displayName = displayName
        self.image = image
        originalSize = image.size
        offset = .zero
        scale = 1.0
    }
}

/// 渲染快照：值拷贝全部渲染输入（NSImage 引用共享，快照后主线程
/// 不再改动绘制用法），供后台渲染线程独占消费。
nonisolated struct ImageMergeRenderSnapshot: @unchecked Sendable {
    let items: [ImageMergeItem]
    let template: ImageMergeTemplate
    let spacing: CGFloat
    let margin: CGFloat
    let background: ImageMergeBackground
    let cornerRadius: CGFloat
}

final class ImageMergeDocument {
    var items: [ImageMergeItem]
    var template: ImageMergeTemplate {
        didSet {
            if oldValue != template {
                resetAdjustments()
            }
        }
    }
    var spacing: CGFloat
    var margin: CGFloat
    var background: ImageMergeBackground
    var cornerRadius: CGFloat
    var selectedItemID: UUID?

    init(items: [ImageMergeItem] = []) {
        self.items = items
        template = Defaults.imageMergeTemplate
        spacing = CGFloat(Defaults.imageMergeSpacing)
        margin = CGFloat(Defaults.imageMergeMargin)
        background = Self.savedBackground()
        cornerRadius = CGFloat(Defaults.imageMergeCornerRadius)
        selectedItemID = items.first?.id
    }

    var canOutput: Bool {
        items.count >= 2
    }

    /// 主线程调用：生成后台渲染所需的不可变值快照。
    func renderSnapshot() -> ImageMergeRenderSnapshot {
        ImageMergeRenderSnapshot(
            items: items,
            template: template,
            spacing: spacing,
            margin: margin,
            background: background,
            cornerRadius: cornerRadius
        )
    }

    func append(_ newItems: [ImageMergeItem]) {
        guard !newItems.isEmpty else { return }
        items.append(contentsOf: newItems)
        if selectedItemID == nil {
            selectedItemID = newItems.first?.id
        }
    }

    func removeInvalidSelectionIfNeeded() {
        guard let selectedItemID else { return }
        if !items.contains(where: { $0.id == selectedItemID }) {
            self.selectedItemID = items.first?.id
        }
    }

    func resetAdjustments() {
        for index in items.indices {
            items[index].offset = .zero
            items[index].scale = 1.0
        }
    }

    func select(_ id: UUID?) {
        selectedItemID = id
    }

    func removeItem(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        let removedWasSelected = selectedItemID == id
        items.remove(at: index)

        if removedWasSelected {
            if items.isEmpty {
                selectedItemID = nil
            } else {
                selectedItemID = items[min(index, items.count - 1)].id
            }
        } else {
            removeInvalidSelectionIfNeeded()
        }
    }

    func updateAdjustment(for id: UUID, offset: NSPoint? = nil, scale: CGFloat? = nil) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        if let offset {
            items[index].offset = offset
        }
        if let scale {
            items[index].scale = min(max(scale, 0.2), 4.0)
        }
    }

    func reorderItem(from sourceIndex: Int, to targetIndex: Int) {
        guard sourceIndex != targetIndex,
              items.indices.contains(sourceIndex),
              items.indices.contains(targetIndex)
        else { return }
        let item = items.remove(at: sourceIndex)
        items.insert(item, at: targetIndex)
    }

    /// P1-26: 读盘 + 解码纯文件操作，标 nonisolated 供调用方后台执行
    /// （原主线程逐个同步解码多张大图卡 UI）。
    nonisolated static func loadItems(from urls: [URL]) -> (items: [ImageMergeItem], failedCount: Int) {
        var loaded: [ImageMergeItem] = []
        var failed = 0

        for url in urls {
            guard isImageFile(url),
                  let data = try? Data(contentsOf: url),
                  let image = image(from: data)
            else {
                failed += 1
                continue
            }
            loaded.append(ImageMergeItem(displayName: url.lastPathComponent, image: image))
        }

        return (loaded, failed)
    }

    static func item(fromClipboardImage image: NSImage) -> ImageMergeItem? {
        guard image.size.width > 0, image.size.height > 0 else { return nil }
        return ImageMergeItem(displayName: L10n.imageMergeClipboardSourceName, image: normalizedImage(image) ?? image)
    }

    static func hexString(from color: NSColor) -> String? {
        guard let rgb = color.usingColorSpace(.deviceRGB) ?? color.usingColorSpace(.sRGB) else {
            return nil
        }
        let red = min(max(Int(round(rgb.redComponent * 255)), 0), 255)
        let green = min(max(Int(round(rgb.greenComponent * 255)), 0), 255)
        let blue = min(max(Int(round(rgb.blueComponent * 255)), 0), 255)
        return String(format: "#%02X%02X%02X", red, green, blue)
    }

    private static func savedBackground() -> ImageMergeBackground {
        guard Defaults.imageMergeBackgroundIsSolid else { return .transparent }
        return .solid(color(fromHex: Defaults.imageMergeBackgroundColorHex) ?? .white)
    }

    static func color(fromHex hex: String) -> NSColor? {
        var value = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("#") { value.removeFirst() }
        guard value.count == 6,
              let raw = UInt32(value, radix: 16) else {
            return nil
        }
        return NSColor(
            calibratedRed: CGFloat((raw >> 16) & 0xFF) / 255,
            green: CGFloat((raw >> 8) & 0xFF) / 255,
            blue: CGFloat(raw & 0xFF) / 255,
            alpha: 1
        )
    }

    nonisolated private static func isImageFile(_ url: URL) -> Bool {
        let values = try? url.resourceValues(forKeys: [.contentTypeKey])
        guard let type = values?.contentType else { return false }
        return type.conforms(to: .image)
    }

    nonisolated private static func image(from data: Data) -> NSImage? {
        if let rep = NSBitmapImageRep(data: data) {
            let size = NSSize(width: rep.pixelsWide, height: rep.pixelsHigh)
            guard size.width > 0, size.height > 0 else { return nil }
            rep.size = size
            let image = NSImage(size: size)
            image.addRepresentation(rep)
            return image
        }

        guard let source = NSImage(data: data) else { return nil }
        return normalizedImage(source)
    }

    nonisolated private static func normalizedImage(_ source: NSImage) -> NSImage? {
        guard let cgImage = source.cgImagePreservingBacking() else { return nil }
        let size = NSSize(width: cgImage.width, height: cgImage.height)
        guard size.width > 0, size.height > 0 else { return nil }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        rep.size = size
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return image
    }
}
