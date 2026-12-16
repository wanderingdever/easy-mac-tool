import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated final class GIFEncoder {
    private let url: URL
    private let targetFPS: Int
    private let sourceEstimatedFPS: Int
    private let keepEvery: Int
    private let frameProperties: [CFString: Any]
    private let gifProperties: [CFString: Any]
    private var destination: CGImageDestination?
    private var inputFrameCount = 0
    private var frameCount = 0
    private let lock = NSLock()
    /// P1-21(2): 复用的 owned 位图上下文（原每帧新建全尺寸上下文并拷贝，
    /// 4K 帧每帧 ~33MB 分配）。pixelBuffer 尺寸变化时按新尺寸重建。
    private var ownedContext: CGContext?
    private var ownedContextInputSize = CGSize.zero
    /// P1-21(2): 输出尺寸上限（长边像素）。GIF 调色板压缩下高分辨率
    /// 无画质收益，徒增上下文内存与编码耗时。
    private static let maxPixelSize: CGFloat = 1000

    init(url: URL, fps: Int, sourceFPS: Int) {
        self.url = url
        self.targetFPS = min(max(fps, 1), 15)
        self.sourceEstimatedFPS = max(sourceFPS, self.targetFPS)
        self.keepEvery = max(1, self.sourceEstimatedFPS / self.targetFPS)

        // Each retained frame represents `keepEvery` source frames, so its delay
        // is the span those frames cover (`keepEvery / sourceEstimatedFPS`),
        // not a flat `1 / targetFPS`. The flat value only holds when the source
        // rate is a clean multiple of the target; otherwise the GIF plays in slow
        // motion because every retained frame is stretched to 1/targetFPS.
        let delayTime = Float(self.keepEvery) / Float(self.sourceEstimatedFPS)
        frameProperties = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: delayTime,
                kCGImagePropertyGIFLoopCount: 0,
            ] as [CFString: Any]
        ]
        gifProperties = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0,
            ] as [CFString: Any]
        ]

        destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.gif.identifier as CFString,
            Int.max,
            nil
        )
        if let destination {
            CGImageDestinationSetProperties(destination, gifProperties as CFDictionary)
        }
    }

    func addFrame(_ pixelBuffer: CVPixelBuffer) {
        lock.lock()
        defer { lock.unlock() }

        inputFrameCount += 1
        guard (inputFrameCount - 1) % keepEvery == 0 else { return }
        guard let destination else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
        else { return }

        let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue
            | CGBitmapInfo.byteOrder32Little.rawValue
        guard let sourceContext = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ), let sourceImage = sourceContext.makeImage() else {
            return
        }

        // P1-21(2): owned 上下文复用 + 首帧确定输出尺寸（长边 ≤
        // maxPixelSize）。原实现每帧新建全尺寸 ownedContext 并整体拷贝。
        if ownedContext == nil
            || ownedContextInputSize.width != CGFloat(width)
            || ownedContextInputSize.height != CGFloat(height)
        {
            ownedContextInputSize = CGSize(width: width, height: height)
            let longestSide = max(width, height)
            let scale = CGFloat(longestSide) > Self.maxPixelSize
                ? Self.maxPixelSize / CGFloat(longestSide)
                : 1
            let outputWidth = max(1, Int((CGFloat(width) * scale).rounded()))
            let outputHeight = max(1, Int((CGFloat(height) * scale).rounded()))
            ownedContext = CGContext(
                data: nil,
                width: outputWidth,
                height: outputHeight,
                bitsPerComponent: 8,
                bytesPerRow: outputWidth * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        }
        guard let context = ownedContext else { return }
        context.clear(CGRect(x: 0, y: 0, width: context.width, height: context.height))
        context.interpolationQuality = .medium
        context.draw(
            sourceImage,
            in: CGRect(x: 0, y: 0, width: context.width, height: context.height)
        )
        guard let ownedImage = context.makeImage() else { return }

        CGImageDestinationAddImage(destination, ownedImage, frameProperties as CFDictionary)
        frameCount += 1
    }

    func finish() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        guard let destination, frameCount > 0 else { return false }
        let ok = CGImageDestinationFinalize(destination)
        self.destination = nil
        return ok
    }
}
