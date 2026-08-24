import AppKit
import QuartzCore

/// Post-processing for window captures: clip the four corners to the rounded
/// shape of a real macOS window, and add a soft system-style drop shadow.
/// Applied only to single-window screenshots, never to free-drag regions.
/// 纯 CG/位图处理，标记 nonisolated 供后台合成线程调用。
nonisolated enum WindowEffects {
    /// Fallback corner radius when a real WindowServer alpha mask is not
    /// available. Normal clicked-window captures use the system-provided mask
    /// instead, because macOS varies the actual corner shape by OS/window style.
    static let cornerRadiusPoints: CGFloat = 16

    private struct ShadowLayer {
        let blur: CGFloat
        let opacity: CGFloat
        let offset: CGSize
    }

    /// Pixels-per-point of the image's backing bitmap (2 on Retina displays).
    private static func scale(of image: NSImage) -> CGFloat {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return 2
        }
        return CGFloat(cg.width) / max(image.size.width, 1)
    }

    /// Mask the four corners of a window screenshot to transparent. This is a
    /// fallback for cases where a clicked-window capture could not provide the
    /// real WindowServer alpha mask.
    static func roundedCorners(_ image: NSImage, radiusPoints: CGFloat = cornerRadiusPoints) -> NSImage {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return image
        }
        let pw = cg.width
        let ph = cg.height
        guard pw > 0, ph > 0 else { return image }

        guard let mask = continuousCornerMask(
            pixelWidth: pw,
            pixelHeight: ph,
            pointSize: image.size,
            radiusPoints: radiusPoints
        ) else {
            return image
        }

        return applyMask(mask, to: image)
    }

    /// Clip the supplied context to the alpha silhouette of `maskImage`.
    /// The clip is scaled into `rect`, so callers can use an image whose pixel
    /// dimensions differ from the current CGContext backing store.
    @discardableResult
    static func clip(_ context: CGContext, toAlphaOf maskImage: NSImage, in rect: CGRect) -> Bool {
        guard let maskCG = maskImage.cgImagePreservingBacking(),
              let alphaMask = alphaMask(from: maskCG, width: maskCG.width, height: maskCG.height)
        else {
            return false
        }

        context.clip(to: rect, mask: alphaMask)
        return true
    }

    /// Preserve the visible pixels from `image` while borrowing the real
    /// WindowServer alpha silhouette from `maskImage`.
    static func applyingAlphaMask(from maskImage: NSImage, to image: NSImage) -> NSImage? {
        guard let maskCG = maskImage.cgImagePreservingBacking(),
              hasAlpha(maskCG),
              let cg = image.cgImagePreservingBacking()
        else {
            return nil
        }

        let pw = cg.width
        let ph = cg.height
        guard pw > 0, ph > 0 else { return image }

        // Keep the screenshot's own color space (often Display P3) so applying
        // the WindowServer alpha silhouette does not shift the captured pixels.
        let colorSpace: CGColorSpace = {
            if let cs = cg.colorSpace, cs.model == .rgb { return cs }
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }()

        guard let context = CGContext(
            data: nil,
            width: pw,
            height: ph,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let rect = CGRect(x: 0, y: 0, width: pw, height: ph)
        context.interpolationQuality = .high
        context.draw(cg, in: rect)
        context.setBlendMode(.destinationIn)
        context.draw(maskCG, in: rect)

        guard let out = context.makeImage() else { return nil }
        return NSImage(cgImage: out, size: image.size)
    }

    /// Shape pixels cropped from the frozen display as a clicked window.
    ///
    /// For an ordinary window, the independent ScreenCaptureKit image provides
    /// the most accurate system corner/transparency mask. A display-filling
    /// window is different: its frozen display crop already defines the full
    /// visible target, while the independent-window alpha can contain
    /// compositor-only transparent bands (notably full-screen Chromium on
    /// macOS Tahoe). Applying that unrelated alpha byte-for-byte punches holes
    /// into otherwise valid screen pixels and later clips annotations to the
    /// same holes (issue #153).
    ///
    /// When the selected window spans the display width and at least 90% of its
    /// height, keep the display crop and synthesize only the outer rounded
    /// silhouette. This preserves the normal exact-mask path for ordinary and
    /// partially off-screen windows.
    static func compositedWindowImage(
        snapshotImage: NSImage,
        directWindowImage: NSImage?,
        captureRect: CGRect,
        displayBounds: CGRect
    ) -> NSImage {
        if shouldBorrowDirectWindowAlpha(
            captureRect: captureRect,
            displayBounds: displayBounds
        ),
           let directWindowImage,
           let maskedImage = applyingAlphaMask(from: directWindowImage, to: snapshotImage) {
            return maskedImage
        }

        return roundedCorners(snapshotImage)
    }

    static func shouldBorrowDirectWindowAlpha(
        captureRect: CGRect,
        displayBounds: CGRect
    ) -> Bool {
        let capture = captureRect.standardized
        let display = displayBounds.standardized
        guard capture.width > 0,
              capture.height > 0,
              display.width > 0,
              display.height > 0,
              !capture.isInfinite,
              !display.isInfinite else {
            return true
        }

        let edgeTolerance: CGFloat = 1
        let spansDisplayWidth = capture.minX <= display.minX + edgeTolerance
            && capture.maxX >= display.maxX - edgeTolerance
        let visibleCapture = capture.intersection(display)
        let fillsMostOfDisplayHeight = !visibleCapture.isNull
            && visibleCapture.height >= display.height * 0.9

        return !(spansDisplayWidth && fillsMostOfDisplayHeight)
    }

    private static func continuousCornerMask(
        pixelWidth: Int,
        pixelHeight: Int,
        pointSize: NSSize,
        radiusPoints: CGFloat
    ) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let scaleX = CGFloat(pixelWidth) / max(pointSize.width, 1)
        let scaleY = CGFloat(pixelHeight) / max(pointSize.height, 1)

        context.clear(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight))
        context.scaleBy(x: scaleX, y: scaleY)

        // P2: 原实现创建无宿主 window 的 CALayer 并 layer.render(in:)——
        // layer 树脱离窗口上下文的渲染路径未定义（依赖 Core Animation 的
        // 隐式渲染环境）。改为纯 CGPath 填充：16pt 级圆角下普通圆角与
        // 连续曲率圆角的视觉差异 <1px。
        let radius = min(radiusPoints, min(pointSize.width, pointSize.height) / 2)
        let fillPath = CGPath(
            roundedRect: CGRect(origin: .zero, size: pointSize),
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )
        context.setFillColor(NSColor.white.cgColor)
        context.addPath(fillPath)
        context.fillPath()

        return context.makeImage()
    }

    private static func alphaMask(from source: CGImage, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0 else { return nil }
        // P1-19(4): alpha-only 位图上下文直接提取 alpha（原实现先绘制到
        // RGBA 缓冲再双层循环逐像素抽取 alpha——4K 窗口约 800 万次迭代）。
        // draw 把 source 的 alpha 写入上下文，makeImage 即得 mask。
        // alpha-only 格式不消费色彩空间（C API 允许 NULL）；Swift 桥接的
        // space 参数为非可选，传 deviceGray 占位。格式不被运行时接受时
        // 回退原逐像素路径。
        if let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
        ) {
            context.interpolationQuality = .high
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            if let mask = context.makeImage() {
                return mask
            }
        }
        return legacyAlphaMask(from: source, width: width, height: height)
    }

    /// P1-19(4): alpha-only 上下文不可用时的回退路径（原实现）。
    private static func legacyAlphaMask(from source: CGImage, width: Int, height: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * height)

        let drewSource = rgba.withUnsafeMutableBytes { ptr -> Bool in
            guard let context = CGContext(
                data: ptr.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }

            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            context.interpolationQuality = .high
            context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }

        guard drewSource else { return nil }

        var alpha = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            let rgbaRow = y * bytesPerRow
            let alphaRow = y * width
            for x in 0..<width {
                alpha[alphaRow + x] = rgba[rgbaRow + x * bytesPerPixel + 3]
            }
        }

        let data = Data(alpha)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    private static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            return true
        }
    }

    private static func applyMask(_ mask: CGImage, to image: NSImage) -> NSImage {
        guard let cg = image.cgImagePreservingBacking() else { return image }
        let pw = cg.width
        let ph = cg.height
        guard pw > 0, ph > 0 else { return image }

        // Keep the screenshot's own color space (often Display P3) so the
        // corner mask doesn't shift the gamut.
        let colorSpace: CGColorSpace = {
            if let cs = cg.colorSpace, cs.model == .rgb { return cs }
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }()

        guard let context = CGContext(
            data: nil,
            width: pw,
            height: ph,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }

        let rect = CGRect(x: 0, y: 0, width: pw, height: ph)
        context.interpolationQuality = .high
        context.clip(to: rect, mask: mask)
        context.draw(cg, in: rect)

        guard let out = context.makeImage() else { return image }
        return NSImage(cgImage: out, size: image.size)
    }

    /// Draw `image` (already corner-masked) onto a larger transparent canvas
    /// with a soft drop shadow. `size` is the shadow magnitude in points —
    /// larger values blur wider and offset further, so the window reads as
    /// floating higher above the background. `size <= 0` is a no-op.
    static func withShadow(_ image: NSImage, size: CGFloat) -> NSImage {
        guard size > 0 else { return image }

        let pxScale = scale(of: image)
        let shadowLayers = layers(forShadowSize: size)
        let outsets = shadowOutsets(for: shadowLayers)

        let padLeft = ceil(outsets.left)
        let padRight = ceil(outsets.right)
        let padTop = ceil(outsets.top)
        let padBottom = ceil(outsets.bottom)

        let canvasSize = NSSize(
            width: image.size.width + padLeft + padRight,
            height: image.size.height + padTop + padBottom
        )
        let pixelW = Int((canvasSize.width * pxScale).rounded())
        let pixelH = Int((canvasSize.height * pxScale).rounded())
        guard pixelW > 0, pixelH > 0 else { return image }

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return image
        }
        rep.size = canvasSize

        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return image }

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high

        let drawRect = NSRect(
            x: padLeft,
            y: padBottom,
            width: image.size.width,
            height: image.size.height
        )
        let radius = min(cornerRadiusPoints, min(drawRect.width, drawRect.height) / 2)
        let shadowPath = CGPath(
            roundedRect: drawRect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )

        for layer in shadowLayers {
            drawShadowOnly(
                path: shadowPath,
                sourceRect: drawRect,
                layer: layer,
                context: context.cgContext
            )
        }

        image.draw(in: drawRect, from: .zero, operation: .sourceOver, fraction: 1.0)

        NSGraphicsContext.restoreGraphicsState()

        let out = NSImage(size: canvasSize)
        out.addRepresentation(rep)
        return out
    }

    private static func layers(forShadowSize size: CGFloat) -> [ShadowLayer] {
        let s = max(size, 0)
        guard s > 0 else { return [] }

        return [
            // Tight ambient bloom keeps depth visible without forcing a large
            // transparent border around the exported screenshot.
            ShadowLayer(
                blur: s * 0.45,
                opacity: 0.20,
                offset: .zero
            ),
            // Concentrated key shadow: stronger than the preview, but with
            // less blur so the required output padding stays small.
            ShadowLayer(
                blur: s * 0.52,
                opacity: 0.56,
                offset: CGSize(width: 0, height: -s * 0.24)
            ),
            // A crisp contact layer gives the edge weight after the wider
            // shadow fringe has been trimmed aggressively.
            ShadowLayer(
                blur: max(s * 0.12, 2),
                opacity: 0.24,
                offset: CGSize(width: 0, height: -max(s * 0.07, 1))
            ),
        ]
    }

    private static func shadowOutsets(
        for layers: [ShadowLayer]
    ) -> (left: CGFloat, right: CGFloat, top: CGFloat, bottom: CGFloat) {
        var left: CGFloat = 0
        var right: CGFloat = 0
        var top: CGFloat = 0
        var bottom: CGFloat = 0

        for layer in layers {
            let fringe = shadowFringe(forBlur: layer.blur)
            left = max(left, fringe + max(-layer.offset.width, 0))
            right = max(right, fringe + max(layer.offset.width, 0))
            top = max(top, fringe + max(layer.offset.height, 0))
            bottom = max(bottom, fringe + max(-layer.offset.height, 0))
        }

        return (left, right, top, bottom)
    }

    private static func shadowFringe(forBlur blur: CGFloat) -> CGFloat {
        blur * 1.2 + 5
    }

    private static func drawShadowOnly(
        path: CGPath,
        sourceRect: CGRect,
        layer: ShadowLayer,
        context: CGContext
    ) {
        let clipOutset = shadowFringe(forBlur: layer.blur)
            + max(abs(layer.offset.width), abs(layer.offset.height))

        context.saveGState()
        context.addRect(sourceRect.insetBy(dx: -clipOutset, dy: -clipOutset))
        context.addPath(path)
        context.clip(using: .evenOdd)
        context.setShadow(
            offset: layer.offset,
            blur: layer.blur,
            color: NSColor.black.withAlphaComponent(layer.opacity).cgColor
        )
        context.addPath(path)
        context.setFillColor(NSColor.black.cgColor)
        context.fillPath()
        context.restoreGState()
    }
}
