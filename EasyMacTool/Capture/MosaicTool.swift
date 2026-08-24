import AppKit
import CoreImage

struct MosaicRegion {
    let rect: NSRect
    let pixelatedImage: NSImage
}

struct MosaicTool {
    /// P1-17: 复用单个 CIContext（原每次调用新建，反复初始化 GPU/CPU 上下文，
    /// 拖拽/滑杆 live 路径每事件一次的开销被放大）。CIContext 线程安全。
    private static let sharedContext = CIContext()

    /// Pixelate the part of `baseImage` framed by `rect` (drag-rectangle).
    static func createMosaicRegion(
        rect: NSRect,
        imageSize: NSSize,
        baseImage: NSImage,
        blockSize: CGFloat = 12
    ) -> MosaicRegion? {
        // Clamp the dragged rect to the image bounds.
        let clamped = rect.intersection(NSRect(origin: .zero, size: imageSize))
        guard clamped.width > 0, clamped.height > 0 else { return nil }

        // Extract the sub-image for this region.
        guard let cgImage = baseImage.cgImagePreservingBacking() else { return nil }

        // Convert to CG coordinates (flip Y).
        let scale = CGFloat(cgImage.width) / imageSize.width
        let cgRegion = CGRect(
            x: clamped.origin.x * scale,
            y: (imageSize.height - clamped.origin.y - clamped.height) * scale,
            width: clamped.width * scale,
            height: clamped.height * scale
        )

        guard let croppedCG = cgImage.cropping(to: cgRegion) else { return nil }

        // Apply pixelation using CIFilter.
        let ciImage = CIImage(cgImage: croppedCG)
        guard let pixelateFilter = CIFilter(name: "CIPixellate") else { return nil }
        pixelateFilter.setValue(ciImage, forKey: kCIInputImageKey)
        // P1-17: cgRegion 已是像素坐标，kCIInputScaleKey 作用于像素空间，
        // 点单位 blockSize 须乘 backing scale，否则 Retina 上实际块尺寸减半。
        pixelateFilter.setValue(max(blockSize * scale, 4 * scale), forKey: kCIInputScaleKey)
        pixelateFilter.setValue(CIVector(x: ciImage.extent.midX, y: ciImage.extent.midY), forKey: kCIInputCenterKey)

        guard let outputCI = pixelateFilter.outputImage else { return nil }

        guard let outputCG = sharedContext.createCGImage(outputCI, from: ciImage.extent) else { return nil }

        let pixelatedImage = NSImage(cgImage: outputCG, size: clamped.size)
        return MosaicRegion(rect: clamped, pixelatedImage: pixelatedImage)
    }
}
