import AppKit
import CoreGraphics
import ImageIO

/// 渲染管线为纯 CG/位图绘制，标记 nonisolated 供后台合成线程调用；
/// 壁纸查询接口因使用 NSWorkspace 保持 @MainActor。
nonisolated enum BeautifyRenderer {
    // MARK: - Layout constants

    static let paddingRatio: CGFloat = 0.10
    static let paddingMin: CGFloat = 16
    static let paddingMax: CGFloat = 220
    static let innerCornerRadius: CGFloat = 12
    // Ambient shadow (uniform glow around all edges)
    static let ambientShadowBlur: CGFloat = 24
    static let ambientShadowOpacity: CGFloat = 0.30
    static let ambientShadowOffset: CGSize = CGSize(width: 0, height: 0)
    // Key shadow (slight downward bias for natural depth)
    static let keyShadowBlur: CGFloat = 38
    static let keyShadowOpacity: CGFloat = 0.36
    static let keyShadowOffset: CGSize = CGSize(width: 0, height: -7)
    /// Window captures already carry the real system corner alpha. Their
    /// beautify shadow only needs to start slightly inside that edge so the
    /// light background does not peek through corner mismatches.
    static let windowInnerShadowInset: CGFloat = 5

    // MARK: - Slider bounds (user-controlled padding)
    static let paddingSliderMin: CGFloat = 0
    static let paddingSliderMax: CGFloat = 56
    static let paddingSliderDefault: CGFloat = 24

    // MARK: - Geometry

    static func padding(for innerSize: CGSize) -> CGFloat {
        let shortEdge = min(innerSize.width, innerSize.height)
        guard shortEdge > 0 else { return paddingMin }
        let base = shortEdge * paddingRatio
        return max(paddingMin, min(paddingMax, base))
    }

    static func outputSize(for innerSize: CGSize) -> CGSize {
        let p = padding(for: innerSize)
        return CGSize(width: innerSize.width + 2 * p, height: innerSize.height + 2 * p)
    }

    static func innerRect(for innerSize: CGSize) -> CGRect {
        let p = padding(for: innerSize)
        return CGRect(x: p, y: p, width: innerSize.width, height: innerSize.height)
    }

    static func outputSize(innerSize: CGSize, padding: CGFloat) -> CGSize {
        return CGSize(
            width: innerSize.width + 2 * padding,
            height: innerSize.height + 2 * padding
        )
    }

    static func innerRect(innerSize: CGSize, padding: CGFloat) -> CGRect {
        return CGRect(x: padding, y: padding, width: innerSize.width, height: innerSize.height)
    }

    // MARK: - Wallpaper

    /// Longest-edge pixel cap for the cached wallpaper bitmap. The raw desktop
    /// image is often a multi-frame "dynamic" HEIC well over 100 MB; that only
    /// ever fills the thin padding band, so a 2560 px copy is plenty.
    private static let wallpaperMaxEdge: CGFloat = 2560

    /// Decoded + downscaled wallpaper bitmaps, keyed by source file path.
    /// Access serialized by `wallpaperCacheLock`（nonisolated(unsafe) 声明）。
    private struct WallpaperCacheEntry {
        let image: NSImage
        let modificationDate: Date?
    }
    private nonisolated(unsafe) static var wallpaperCache: [String: WallpaperCacheEntry] = [:]
    /// P1-22(1): LRU 访问序 + 上限（每条 ~2560px 位图）。轮换壁纸后旧
    /// 壁纸不再常驻。
    private nonisolated(unsafe) static var wallpaperAccessOrder: [String] = []
    private static let wallpaperCacheLimit = 4
    private nonisolated(unsafe) static var wallpaperLoadCallbacks: [String: [(NSImage?) -> Void]] = [:]
    private static let wallpaperCacheLock = NSLock()
    private static let wallpaperDecodeQueue = DispatchQueue(
        label: "EasyMacTool.beautify.wallpaper.decode",
        qos: .userInitiated
    )

    /// Asynchronously loads the desktop wallpaper image for the given screen.
    /// Completion is always delivered on the main queue.
    @MainActor static func loadWallpaperImage(for screen: NSScreen, completion: @escaping (NSImage?) -> Void) {
        guard let url = NSWorkspace.shared.desktopImageURL(for: screen) else {
            DispatchQueue.main.async {
                completion(nil)
            }
            return
        }

        if let cached = cachedWallpaper(url: url) {
            DispatchQueue.main.async {
                completion(cached)
            }
            return
        }

        let key = url.path
        wallpaperCacheLock.lock()
        if var callbacks = wallpaperLoadCallbacks[key] {
            callbacks.append(completion)
            wallpaperLoadCallbacks[key] = callbacks
            wallpaperCacheLock.unlock()
            return
        }
        wallpaperLoadCallbacks[key] = [completion]
        wallpaperCacheLock.unlock()

        wallpaperDecodeQueue.async {
            let image = autoreleasepool {
                downscaledWallpaper(url: url)
            }
            if let image {
                storeWallpaper(image, url: url)
            }

            wallpaperCacheLock.lock()
            let callbacks = wallpaperLoadCallbacks.removeValue(forKey: key) ?? []
            wallpaperCacheLock.unlock()

            DispatchQueue.main.async {
                callbacks.forEach { $0(image) }
            }
        }
    }

    private static func wallpaperModificationDate(_ url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    private static func cachedWallpaper(url: URL) -> NSImage? {
        let key = url.path
        wallpaperCacheLock.lock()
        defer { wallpaperCacheLock.unlock() }
        guard let entry = wallpaperCache[key] else { return nil }
        // P1-22(1): 无系统壁纸更换通知（SDK 无 desktopImageChanged 事件），
        // 以文件 mtime 变化判定壁纸更换——命中但 mtime 不符的条目失效。
        if let current = wallpaperModificationDate(url),
           let cached = entry.modificationDate,
           current != cached {
            wallpaperCache[key] = nil
            wallpaperAccessOrder.removeAll { $0 == key }
            return nil
        }
        touchWallpaperAccessOrderLocked(key)
        return entry.image
    }

    private static func storeWallpaper(_ image: NSImage, url: URL) {
        let key = url.path
        let entry = WallpaperCacheEntry(
            image: image,
            modificationDate: wallpaperModificationDate(url)
        )
        wallpaperCacheLock.lock()
        wallpaperCache[key] = entry
        touchWallpaperAccessOrderLocked(key)
        // P1-22(1): LRU 上限淘汰。
        while wallpaperAccessOrder.count > wallpaperCacheLimit {
            let evicted = wallpaperAccessOrder.removeFirst()
            wallpaperCache[evicted] = nil
        }
        wallpaperCacheLock.unlock()
    }

    /// LRU 触碰（须持锁）。
    private static func touchWallpaperAccessOrderLocked(_ key: String) {
        wallpaperAccessOrder.removeAll { $0 == key }
        wallpaperAccessOrder.append(key)
    }

    /// Decodes only the primary frame of `url`, downscaled so the longest edge
    /// is at most `wallpaperMaxEdge`. `CGImageSourceCreateThumbnailAtIndex`
    /// performs the scaling inside ImageIO, so a 100 MB+ dynamic wallpaper is
    /// never fully decoded into memory.
    private static func downscaledWallpaper(url: URL) -> NSImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return NSImage(contentsOf: url)
        }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: wallpaperMaxEdge,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else {
            return NSImage(contentsOf: url)
        }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    // MARK: - Drawing primitives

    /// Draws a linear gradient across `outerRect` using the preset colors and angle.
    /// Wallpaper and transparent presets leave the area empty (caller draws
    /// wallpaper / checkerboard separately for preview; export clears alpha).
    static func drawBackground(in outerRect: CGRect, preset: BeautifyPreset) {
        if preset.isWallpaper || preset.isTransparent { return }
        guard let gradient = NSGradient(starting: preset.startColor, ending: preset.endColor) else {
            preset.startColor.setFill()
            outerRect.fill()
            return
        }
        gradient.draw(in: outerRect, angle: preset.angleDegrees)
    }

    /// Checkerboard used only in the editor preview so transparent padding
    /// and rounded corners stay visible. Never baked into exported images.
    static func drawCheckerboard(in rect: CGRect, square: CGFloat = 14) {
        guard square > 0, rect.width > 0, rect.height > 0 else { return }
        var y = rect.minY
        var row = 0
        while y < rect.maxY {
            var x = rect.minX
            var column = 0
            while x < rect.maxX {
                let isLight = (row + column).isMultiple(of: 2)
                (isLight
                    ? NSColor(calibratedWhite: 0.88, alpha: 1)
                    : NSColor(calibratedWhite: 0.72, alpha: 1)
                ).setFill()
                NSRect(
                    x: x,
                    y: y,
                    width: min(square, rect.maxX - x),
                    height: min(square, rect.maxY - y)
                ).fill()
                x += square
                column += 1
            }
            y += square
            row += 1
        }
    }

    /// Draws a wallpaper image as background, aspect-fill centered in `outerRect`.
    static func drawWallpaperBackground(in outerRect: CGRect, wallpaper: NSImage) {
        let wpSize = wallpaper.size
        guard wpSize.width > 0, wpSize.height > 0 else { return }
        let scaleX = outerRect.width / wpSize.width
        let scaleY = outerRect.height / wpSize.height
        let scale = max(scaleX, scaleY)
        let drawSize = CGSize(width: wpSize.width * scale, height: wpSize.height * scale)
        let drawRect = CGRect(
            x: outerRect.origin.x + (outerRect.width - drawSize.width) / 2,
            y: outerRect.origin.y + (outerRect.height - drawSize.height) / 2,
            width: drawSize.width,
            height: drawSize.height
        )
        wallpaper.draw(
            in: drawRect,
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0,
            respectFlipped: true,
            hints: [.interpolation: NSImageInterpolation.high.rawValue]
        )
    }

    /// Draws a two-layer shadow (ambient + key light) cast by a rounded-rect
    /// silhouette at `innerRect`, creating a natural floating-card effect.
    /// The fill used to cast the shadow is clipped out, so transparent pixels
    /// in the screenshot reveal the beautify background instead of a black
    /// backing rectangle.
    static func drawInnerShadow(innerRect: CGRect, cornerRadius: CGFloat, context: CGContext) {
        drawInnerShadow(
            innerRect: innerRect,
            cornerRadius: cornerRadius,
            inset: 0,
            context: context
        )
    }

    static func drawInnerShadow(innerRect: CGRect, cornerRadius: CGFloat, inset: CGFloat, context: CGContext) {
        let shadowRect = innerRect.insetBy(dx: inset, dy: inset)
        guard shadowRect.width > 0, shadowRect.height > 0 else { return }
        let radius = max(0, cornerRadius - inset)
        let path = CGPath(
            roundedRect: shadowRect,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil
        )

        // Pass 1: ambient shadow — uniform glow around all edges
        drawShadowOnly(
            path: path,
            innerRect: shadowRect,
            offset: ambientShadowOffset,
            blur: ambientShadowBlur,
            opacity: ambientShadowOpacity,
            context: context
        )

        // Pass 2: key shadow — slight downward offset for natural depth
        drawShadowOnly(
            path: path,
            innerRect: shadowRect,
            offset: keyShadowOffset,
            blur: keyShadowBlur,
            opacity: keyShadowOpacity,
            context: context
        )
    }

    private static func drawShadowOnly(
        path: CGPath,
        innerRect: CGRect,
        offset: CGSize,
        blur: CGFloat,
        opacity: CGFloat,
        context: CGContext
    ) {
        let shadowOutset = shadowOutset(blur: blur, offset: offset)
        let clipRect = innerRect.insetBy(dx: -shadowOutset, dy: -shadowOutset)

        context.saveGState()
        context.addRect(clipRect)
        context.addPath(path)
        context.clip(using: .evenOdd)
        context.setShadow(
            offset: offset,
            blur: blur,
            color: NSColor.black.withAlphaComponent(opacity).cgColor
        )
        context.addPath(path)
        context.setFillColor(NSColor.black.cgColor)
        context.fillPath()
        context.restoreGState()
    }

    private static func shadowOutset(blur: CGFloat, offset: CGSize) -> CGFloat {
        blur * 3 + max(abs(offset.width), abs(offset.height)) + 2
    }

    // MARK: - Full composite

    /// Measures the inner image's pixel density (pixels per point).
    private static func pixelScale(of innerImage: NSImage) -> CGFloat {
        let pointWidth = innerImage.size.width
        guard pointWidth > 0 else { return 1 }
        let maxPixelsWide = innerImage.representations
            .map(\.pixelsWide)
            .filter { $0 > 0 }
            .max() ?? 0
        guard maxPixelsWide > 0 else { return 1 }
        return max(CGFloat(maxPixelsWide) / pointWidth, 1)
    }

    /// Returns a new NSImage containing `innerImage` wrapped in the beautified frame.
    static func render(innerImage: NSImage, preset: BeautifyPreset) -> NSImage {
        return render(
            innerImage: innerImage,
            preset: preset,
            padding: padding(for: innerImage.size),
            wallpaperImage: nil
        )
    }

    /// Variant of `render` that uses an explicit padding value (in points)
    /// instead of running the auto-ratio `padding(for:)`. Used by the
    /// beautify editor when the user drives padding from the sub-toolbar slider.
    static func render(
        innerImage: NSImage,
        preset: BeautifyPreset,
        padding: CGFloat,
        wallpaperImage: NSImage? = nil,
        shadowEnabled: Bool = true,
        innerClipRadius: CGFloat? = BeautifyRenderer.innerCornerRadius,
        innerShadowCornerRadius: CGFloat = BeautifyRenderer.innerCornerRadius,
        innerShadowInset: CGFloat = 0
    ) -> NSImage {
        let innerSize = innerImage.size
        guard innerSize.width > 0, innerSize.height > 0 else { return innerImage }

        let outer = outputSize(innerSize: innerSize, padding: padding)
        let outerRect = CGRect(origin: .zero, size: outer)
        let inner = innerRect(innerSize: innerSize, padding: padding)

        // Preserve backing scale by mirroring the inner image's pixel density.
        let innerPixelScale = pixelScale(of: innerImage)
        let pixelsWide = Int((outer.width * innerPixelScale).rounded())
        let pixelsHigh = Int((outer.height * innerPixelScale).rounded())

        // P2: 位图色彩空间跟随源图（原固定 .deviceRGB，Display P3 截图
        // 的美化导出被压到 sRGB 褪色）；NSBitmapImageRep 的 init 仅接受
        // NSColorSpaceName（无 displayP3），改用 CGBitmapContext。用户
        // 空间按"点"构建（scaleBy 像素/点比），绘制代码坐标语义不变。
        let colorSpace: CGColorSpace = {
            if
                let cg = innerImage.cgImagePreservingBacking(),
                let cs = cg.colorSpace,
                cs.model == .rgb
            {
                return cs
            }
            return CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        }()
        guard let cg = CGContext(
            data: nil,
            width: pixelsWide,
            height: pixelsHigh,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return innerImage
        }
        cg.scaleBy(x: innerPixelScale, y: innerPixelScale)
        let ctx = NSGraphicsContext(cgContext: cg, flipped: false)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high

        // 1. Background — transparent presets keep pure alpha (no desktop,
        // no wallpaper, no gradient). Checkerboard is preview-only.
        if preset.isTransparent {
            cg.clear(outerRect)
        } else if preset.isWallpaper, let wp = wallpaperImage {
            drawWallpaperBackground(in: outerRect, wallpaper: wp)
        } else {
            drawBackground(in: outerRect, preset: preset)
        }

        // 2. Soft shadow under the inner rounded rect
        if shadowEnabled {
            drawInnerShadow(
                innerRect: inner,
                cornerRadius: innerShadowCornerRadius,
                inset: innerShadowInset,
                context: cg
            )
        }

        // 3. Draw the image. Normal selections use the beautify card's fixed
        // rounded clip; clicked-window captures pass nil here because their
        // base image is already cut to the window's own alpha/rounded shape.
        if let innerClipRadius {
            cg.saveGState()
            let clipPath = CGPath(
                roundedRect: inner,
                cornerWidth: innerClipRadius,
                cornerHeight: innerClipRadius,
                transform: nil
            )
            cg.addPath(clipPath)
            cg.clip()
            innerImage.draw(
                in: inner,
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: nil
            )
            cg.restoreGState()
        } else {
            innerImage.draw(
                in: inner,
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: nil
            )
        }

        NSGraphicsContext.restoreGraphicsState()

        guard let composed = cg.makeImage() else { return innerImage }
        return NSImage(cgImage: composed, size: outer)
    }
}
