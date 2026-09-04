import AppKit
import CoreGraphics
import Testing
@testable import EasyMacTool

/// 移植自 LongScreenShot FrameStitcherTests：验证 FrameMatcher/FrameStitcher
/// 算法移植保真（重叠/对齐/接缝回溯/延迟拼接）。
@Suite("LongCapture frame matcher & stitcher")
struct LongCaptureFrameMatcherTests {
    @Test func duplicateDetection() throws {
        let image = try makePattern(width: 120, height: 220)
        #expect(FrameMatcher.averageDifference(image, image) < 0.01)
    }

    @Test func overlapAndStitchedDimensions() throws {
        let source = try makePattern(width: 120, height: 400)
        let first = try #require(source.cropping(to: CGRect(x: 0, y: 0, width: 120, height: 220)))
        let second = try #require(source.cropping(to: CGRect(x: 0, y: 100, width: 120, height: 220)))
        let overlap = FrameMatcher.overlap(previous: first, next: second)
        #expect(abs(overlap - 120) <= 12)
        let guided = FrameMatcher.alignment(previous: first, next: second, expectedNewContent: 100)
        let newContent = second.height - guided.nextContentStart - guided.overlap
        #expect(abs(newContent - 100) <= 5)
        let stitched = try #require(FrameStitcher.stitch([first, second]))
        #expect(stitched.width == 120)
        #expect(abs(stitched.height - 320) <= 12)
        let expected = try #require(source.cropping(to: CGRect(x: 0, y: 0, width: 120, height: stitched.height)))
        #expect(FrameMatcher.averageDifference(stitched, expected) < 4.0)
    }

    @Test func nccAlignmentSurvivesUniformBrightnessChange() throws {
        let source = try makePattern(width: 120, height: 400)
        let first = try #require(source.cropping(to: CGRect(x: 0, y: 0, width: 120, height: 220)))
        let rawSecond = try #require(source.cropping(to: CGRect(x: 0, y: 100, width: 120, height: 220)))
        let second = try brighten(rawSecond, alpha: 0.18)
        let alignment = FrameMatcher.alignment(previous: first, next: second, expectedNewContent: 100)
        let newContent = second.height - alignment.nextContentStart - alignment.overlap
        #expect(abs(newContent - 100) <= 6)
        #expect(alignment.score < 6)
    }

    @Test func bottomBounceProducesAlmostNoNewContent() throws {
        let source = try makePattern(width: 120, height: 260)
        let first = try #require(source.cropping(to: CGRect(x: 0, y: 0, width: 120, height: 220)))
        let bounced = try #require(source.cropping(to: CGRect(x: 0, y: 2, width: 120, height: 220)))
        let shifted = FrameMatcher.smallShiftDifference(previous: first, next: bounced)
        #expect(shifted.score < 2.5)
        #expect(abs(shifted.shift) <= 12)
    }

    @Test func alignmentRetainsSinglePixelVerticalPrecision() throws {
        let source = try makeFineRowPattern(width: 360, height: 900)
        let first = try #require(source.cropping(to: CGRect(x: 0, y: 0, width: 360, height: 520)))
        let second = try #require(source.cropping(to: CGRect(x: 0, y: 137, width: 360, height: 520)))
        let alignment = FrameMatcher.alignment(previous: first, next: second, expectedNewContent: 137)
        let movement = second.height - alignment.nextContentStart - alignment.overlap
        #expect(abs(movement - 137) <= 1)
    }

    @Test func incrementalSegmentsComposeWithoutKeepingFullFrames() throws {
        let source = try makePattern(width: 120, height: 400)
        let first = try #require(source.cropping(to: CGRect(x: 0, y: 0, width: 120, height: 220)))
        let second = try #require(source.cropping(to: CGRect(x: 0, y: 100, width: 120, height: 220)))
        let alignment = FrameMatcher.alignment(previous: first, next: second, expectedNewContent: 100)
        let segment = try #require(FrameStitcher.copySegment(
            from: second,
            sourceStart: alignment.nextContentStart + alignment.overlap
        ))
        #expect(segment.height == 100)
        let composed = try #require(FrameStitcher.composeSegments([first, segment]))
        #expect(composed.height == 320)
        let expected = try #require(source.cropping(to: CGRect(x: 0, y: 0, width: 120, height: 320)))
        #expect(FrameMatcher.averageDifference(composed, expected) < 4)
    }

    @Test func seamBacktrackAndTailReplacementPreserveExactContent() throws {
        let source = try makeTextLikePattern(width: 160, height: 420)
        let first = try #require(source.cropping(to: CGRect(x: 0, y: 0, width: 160, height: 240)))
        let second = try #require(source.cropping(to: CGRect(x: 0, y: 100, width: 160, height: 240)))
        let nominalStart = 140
        let backtrack = FrameMatcher.safeSeamBacktrack(
            in: second,
            sourceStart: nominalStart,
            maximumBacktrack: 50
        )
        #expect(backtrack > 0)
        var segments: [CGImage] = [first]
        #expect(FrameStitcher.trimTail(&segments, pixels: backtrack))
        segments.append(try #require(FrameStitcher.copySegment(
            from: second,
            sourceStart: nominalStart - backtrack
        )))
        let composed = try #require(FrameStitcher.composeSegments(segments))
        #expect(composed.height == 340)
        let expected = try #require(source.cropping(to: CGRect(x: 0, y: 0, width: 160, height: 340)))
        #expect(FrameMatcher.averageDifference(composed, expected) < 1)
    }

    // MARK: - 图案工具

    private func makePattern(width: Int, height: Int) throws -> CGImage {
        let context = try makeContext(width: width, height: height)
        for y in stride(from: 0, to: height, by: 4) {
            let value = CGFloat((y * 37 + y * y * 3) % 255) / 255
            context.setFillColor(red: value, green: 1 - value, blue: CGFloat(y % 83) / 83, alpha: 1)
            context.fill(CGRect(x: 0, y: CGFloat(y), width: CGFloat(width), height: 4))
            context.setFillColor(gray: CGFloat((y * 11) % 255) / 255, alpha: 1)
            context.fill(CGRect(x: CGFloat((y * 7) % width), y: CGFloat(y), width: 9, height: 4))
        }
        return try #require(context.makeImage())
    }

    private func makeTextLikePattern(width: Int, height: Int) throws -> CGImage {
        let context = try makeContext(width: width, height: height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for y in stride(from: 8, to: height - 8, by: 24) {
            context.setFillColor(gray: 0.12, alpha: 1)
            for x in stride(from: 10, to: width - 12, by: 17) {
                context.fill(CGRect(x: x, y: y, width: 11, height: 9))
            }
        }
        return try #require(context.makeImage())
    }

    private func makeFineRowPattern(width: Int, height: Int) throws -> CGImage {
        let context = try makeContext(width: width, height: height)
        for y in 0..<height {
            let red = CGFloat((y * 47 + y * y * 3) % 251) / 250
            let green = CGFloat((y * 19 + 37) % 241) / 240
            context.setFillColor(red: red, green: green, blue: 1 - red * 0.7, alpha: 1)
            context.fill(CGRect(x: 0, y: y, width: width, height: 1))
            context.setFillColor(gray: CGFloat((y * 31) % 255) / 255, alpha: 1)
            context.fill(CGRect(x: (y * 13) % max(1, width - 15), y: y, width: 15, height: 1))
        }
        return try #require(context.makeImage())
    }

    private func brighten(_ image: CGImage, alpha: CGFloat) throws -> CGImage {
        let context = try makeContext(width: image.width, height: image.height)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        context.setFillColor(gray: 1, alpha: alpha)
        context.fill(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return try #require(context.makeImage())
    }

    private func makeContext(width: Int, height: Int) throws -> CGContext {
        try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
    }

    // MARK: - EAS 修复单测：几何裁剪 & seam 行级去重

    /// ScreenSnapshot.crop 必须与"屏上 AppKit y-up 选区 → 顶源像素区"的手工换算一致
    /// （防坐标翻转回归）。用真实主屏几何 + 行号渐变色图，任何 1px 位移都会暴露。
    @Test @MainActor func snapshotCropAlignsToViewRect() throws {
        guard let screen = NSScreen.main else { return }
        let pointSize = screen.frame.size
        let scale = 2.0
        guard pointSize.width > 200, pointSize.height > 200 else { return }
        let width = Int((pointSize.width * scale).rounded())
        let height = Int((pointSize.height * scale).rounded())
        let image = try makeRowGradientImage(width: width, height: height)
        let snapshot = ScreenSnapshot(screen: screen, displayID: CGMainDisplayID(), image: image)

        let viewRect = CGRect(x: 140, y: 60, width: 260, height: 160)
        let expectedX = Int((viewRect.minX * scale).rounded())
        let expectedWidth = Int((viewRect.width * scale).rounded())
        let expectedYTop = Int(((pointSize.height - viewRect.maxY) * scale).rounded())
        let expectedHeight = Int((viewRect.height * scale).rounded())
        let expectedRect = CGRect(x: expectedX, y: expectedYTop, width: expectedWidth, height: expectedHeight)

        let manual = try #require(image.cropping(to: expectedRect))
        let got = try #require(snapshot.crop(viewRect: viewRect))
        #expect(got.width == manual.width)
        #expect(got.height == manual.height)
        #expect(FrameMatcher.averageDifference(got, manual) < 0.1)
    }

    /// duplicatedTailLength 应识别"切片头部与画布底部整段重复"并返回重复长度。
    @Test func seamDuplicateDetectionFindsRepeatedTail() throws {
        let width = 96
        let bandLength = 80
        // 画布：底部 80 行是重复带（值序列 band(i)）。
        var canvasRows = [UInt8](repeating: 0, count: 200)
        for row in 0..<120 { canvasRows[row] = UInt8(row % 200) }
        for i in 0..<bandLength { canvasRows[120 + i] = UInt8((i * 7 + 3) % 200) }
        let canvas = try makeGrayImage(width: width, rows: canvasRows)

        // 新帧：切片（sourceStart=0）头部 = 同一重复带 → 应报重复长度 80。
        var frameRows = [UInt8](repeating: 0, count: 300)
        for i in 0..<bandLength { frameRows[i] = canvasRows[120 + i] }
        for row in bandLength..<300 { frameRows[row] = UInt8((row * 13 + 5) % 200) }
        let frame = try makeGrayImage(width: width, rows: frameRows)

        let duplicated = FrameStitcher.duplicatedTailLength(
            canvasTail: canvas,
            frame: frame,
            frameSourceStart: 0,
            maxScan: 100
        )
        #expect(duplicated == bandLength)
    }

    /// 真新内容（与画布底部完全不同）不应触发 seam 去重。
    @Test func seamDuplicateDetectionIgnoresFreshContent() throws {
        let width = 96
        var canvasRows = [UInt8](repeating: 0, count: 200)
        for row in 0..<200 { canvasRows[row] = UInt8((row * 3 + 1) % 200) }
        let canvas = try makeGrayImage(width: width, rows: canvasRows)

        var frameRows = [UInt8](repeating: 0, count: 300)
        for row in 0..<300 { frameRows[row] = UInt8((row * 17 + 9) % 200) }
        let frame = try makeGrayImage(width: width, rows: frameRows)

        let duplicated = FrameStitcher.duplicatedTailLength(
            canvasTail: canvas,
            frame: frame,
            frameSourceStart: 0,
            maxScan: 100
        )
        #expect(duplicated == 0)
    }

    private func makeRowGradientImage(width: Int, height: Int) throws -> CGImage {
        let context = try makeContext(width: width, height: height)
        for y in 0..<height {
            let red = CGFloat((y * 13) % 256) / 255
            let green = CGFloat((y * 29 + 7) % 256) / 255
            let blue = CGFloat((y * 47 + 3) % 256) / 255
            context.setFillColor(red: red, green: green, blue: blue, alpha: 1)
            context.fill(CGRect(x: 0, y: CGFloat(y), width: CGFloat(width), height: 1))
        }
        return try #require(context.makeImage())
    }

    /// 由逐行灰度值构造 CGImage（行主序、顶部为第 0 行），便于测试精确对齐重复行。
    private func makeGrayImage(width: Int, rows: [UInt8]) throws -> CGImage {
        let height = rows.count
        var buffer = [UInt8](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                buffer[y * width + x] = rows[y]
            }
        }
        let data = Data(buffer)
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            throw CancellationError()
        }
        return image
    }
}
