import AppKit
import ScreenCaptureKit

nonisolated struct ScreenCapturer {
    /// - Parameter excludingWindowNumbers: window numbers (`NSWindow.windowNumber`)
    ///   to omit from the capture — used so EasyMacTool's own scroll-capture chrome
    ///   (e.g. the on-screen hint toast) is never baked into a captured frame.
    static func capture(
        rect: CGRect,
        screen: NSScreen,
        excludingWindowNumbers: [CGWindowID] = [],
        timeout: TimeInterval? = nil,
        prefetchedContent: SCShareableContent? = nil
    ) -> NSImage? {
        guard rect.width > 0, rect.height > 0 else { return nil }
        let excludedWindowNumbers = effectiveExcludedWindowNumbers(excludingWindowNumbers)
        let requestedDisplayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        let screenScale = screen.backingScaleFactor
        // P1-24: 预取 content 通过 box 跨越隔离（SCShareableContent 本身
        // 未必是 Sendable），会话内复用见 prefetchShareableContent 注释。
        let contentBox = prefetchedContent.map { ShareableContentBox(content: $0) }

        let resultBox = CaptureResultBox()
        let semaphore = DispatchSemaphore(value: 0)

        // The headless agent entrypoint calls this bridge on the process main
        // thread. A regular Task inherits that executor and cannot start while
        // the main thread is blocked by the semaphore below.
        let task = Task.detached {
            do {
                let image = try await captureAsync(
                    rect: rect,
                    requestedDisplayID: requestedDisplayID,
                    screenScale: screenScale,
                    excludingWindowNumbers: excludedWindowNumbers,
                    prefetchedContent: contentBox?.content
                )
                resultBox.set(image)
            } catch {}
            semaphore.signal()
        }

        if let timeout {
            let waitResult = semaphore.wait(timeout: .now() + .milliseconds(max(1, Int(timeout * 1000))))
            if waitResult == .timedOut {
                task.cancel()
                return nil
            }
        } else {
            // Default 5s cap so a stuck SCScreenshotManager never freezes the
            // calling thread (often the main thread, e.g. EditWindowController's
            // composite fallback) indefinitely.
            let waitResult = semaphore.wait(timeout: .now() + .seconds(5))
            if waitResult == .timedOut {
                task.cancel()
                return nil
            }
        }
        return resultBox.get()
    }

    private static func effectiveExcludedWindowNumbers(_ windowNumbers: [CGWindowID]) -> [CGWindowID] {
        var seen = Set<CGWindowID>()
        return (windowNumbers + ToastWindow.captureExcludedWindowNumbers).filter { windowNumber in
            windowNumber > 0 && seen.insert(windowNumber).inserted
        }
    }

    /// Synchronous bridge retained for the headless agent command, which runs
    /// capture work outside the interactive overlay path.
    static func capture(
        windowID: CGWindowID,
        pointSize: NSSize? = nil,
        timeout: TimeInterval? = nil
    ) -> NSImage? {
        let resultBox = CaptureResultBox()
        let semaphore = DispatchSemaphore(value: 0)

        let task = Task.detached {
            do {
                let image = try await captureWindowAsync(windowID: windowID, pointSize: pointSize)
                resultBox.set(image)
            } catch {}
            semaphore.signal()
        }

        if let timeout {
            let waitResult = semaphore.wait(timeout: .now() + .milliseconds(max(1, Int(timeout * 1000))))
            if waitResult == .timedOut {
                task.cancel()
                return nil
            }
        } else {
            // Default 5s cap so a stuck SCScreenshotManager never freezes the
            // calling thread (often the main thread, e.g. EditWindowController's
            // composite fallback) indefinitely.
            let waitResult = semaphore.wait(timeout: .now() + .seconds(5))
            if waitResult == .timedOut {
                task.cancel()
                return nil
            }
        }
        return resultBox.get()
    }

    /// P1-24: 同步预取一份 SCShareableContent 供长截图滚动会话内复用。
    ///
    /// `SCShareableContent.current` 每次调用都对全部窗口做全量枚举
    /// （10ms 级 IPC），而长截图逐步捕获时每步都会经过
    /// `captureSettledFrame` 的轮询循环——会话内排除窗口 ID 不变、
    /// display 集合在滚动期间（通常 <1 分钟）也稳定，复用同一份
    /// content 可显著降低 CPU 占用。注意：窗口状态在会话内可能漂移
    /// （窗口关闭/移动），排除列表里是我们自己的提示窗口且会话内存活，
    /// 漂移仅影响排除列表本身，捕获内容以 SCScreenshotManager 每帧
    /// 请求为准（该请求必须逐帧发起，不可缓存）。失败返回 nil，
    /// 调用方回退到每帧自取的默认路径。
    static func prefetchShareableContent(timeout: TimeInterval = 3) -> SCShareableContent? {
        let box = ShareableContentBox()
        let semaphore = DispatchSemaphore(value: 0)
        Task.detached {
            box.content = try? await SCShareableContent.current
            semaphore.signal()
        }
        let waitResult = semaphore.wait(
            timeout: .now() + .milliseconds(max(1, Int(timeout * 1000)))
        )
        guard waitResult == .success else { return nil }
        return box.content
    }

    /// Async region capture used by the interactive overlay path.
    static func captureRegion(rect: CGRect, screen: NSScreen) async -> NSImage? {
        guard rect.width > 0, rect.height > 0,
              let displayID = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
              ] as? CGDirectDisplayID else {
            return nil
        }
        return try? await captureAsync(
            rect: rect,
            requestedDisplayID: displayID,
            screenScale: screen.backingScaleFactor,
            excludingWindowNumbers: []
        )
    }

    static func isEffectivelyTransparent(_ image: NSImage, alphaThreshold: UInt8 = 3) -> Bool {
        guard let cgImage = image.cgImagePreservingBacking() else { return false }

        switch cgImage.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            break
        }

        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0 else { return true }

        let sampleMaxDimension = 32
        let sampleScale = min(
            1,
            CGFloat(sampleMaxDimension) / CGFloat(max(width, height))
        )
        let sampleWidth = max(1, Int(ceil(CGFloat(width) * sampleScale)))
        let sampleHeight = max(1, Int(ceil(CGFloat(height) * sampleScale)))
        let bytesPerPixel = 4
        let bytesPerRow = sampleWidth * bytesPerPixel
        var rgba = [UInt8](repeating: 0, count: bytesPerRow * sampleHeight)

        let drewImage = rgba.withUnsafeMutableBytes { ptr -> Bool in
            guard let context = CGContext(
                data: ptr.baseAddress,
                width: sampleWidth,
                height: sampleHeight,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }

            context.interpolationQuality = .medium
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight))
            return true
        }

        guard drewImage else { return false }

        for index in stride(from: 3, to: rgba.count, by: bytesPerPixel) {
            if rgba[index] > alphaThreshold {
                return false
            }
        }
        return true
    }

    private static func captureAsync(
        rect: CGRect,
        requestedDisplayID: CGDirectDisplayID?,
        screenScale: CGFloat,
        excludingWindowNumbers: [CGWindowID],
        prefetchedContent: SCShareableContent? = nil
    ) async throws -> NSImage? {
        // P1-24: 调用方（长截图滚动会话）可传入预取的 content 避免每次
        // 全量枚举窗口；nil 时保持逐帧自取。SCScreenshotManager 请求
        // 仍然每帧发起（必须）。
        let content: SCShareableContent
        if let prefetchedContent {
            content = prefetchedContent
        } else {
            content = try await SCShareableContent.current
        }
        let excludedWindows = excludingWindowNumbers.isEmpty
            ? []
            : content.windows.filter { excludingWindowNumbers.contains($0.windowID) }

        // Find the matching SCDisplay for this screen
        guard let display = content.displays.first(where: { display in
            display.displayID == requestedDisplayID
        }) else {
            // P2: display 未找到（刚被移除/休眠）时返回 nil，调用方有 nil 兜底。
            // 原实现 fallback 到 content.displays.first + 本屏局部 rect 裁剪，
            // 会把请求坐标套在错误显示器上，跨屏截出错误区域。
            return nil
        }

        return try await captureDisplay(
            display,
            rect: rect,
            scale: screenScale,
            excludingWindows: excludedWindows
        )
    }

    static func captureWindowAsync(windowID: CGWindowID, pointSize: NSSize?) async throws -> NSImage? {
        let content = try await SCShareableContent.current
        guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
            return nil
        }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = max(CGFloat(filter.pointPixelScale), 1)
        let contentSize = filter.contentRect.size

        // Backing-store dimensions come from the ScreenCaptureKit content rect,
        // not from `pointSize`. `pointSize` is the overlay selection rect — a
        // separately measured quantity (CGWindowList frame vs ScreenCaptureKit
        // contentRect) that diverges from the real window content by sub-point
        // rounding and titlebar handling, most visibly on browsers. Tagging the
        // NSImage with it left the logical size larger than its backing pixels,
        // so rendering/export exposed a transparent strip on the right edge
        // (issue #135). `windowImage(from:scale:)` now derives the logical size
        // from the captured CGImage's own pixel dimensions, so the image is
        // always self-consistent at the display scale. `pointSize` is retained
        // on the signature only for call-site stability.
        let pixelWidth = max(Int(ceil(contentSize.width * scale)), 1)
        let pixelHeight = max(Int(ceil(contentSize.height * scale)), 1)

        let config = SCStreamConfiguration()
        config.width = pixelWidth
        config.height = pixelHeight
        config.capturesAudio = false
        config.showsCursor = false
        config.captureResolution = .best
        config.ignoreShadowsSingleWindow = true
        config.shouldBeOpaque = false

        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )

        return windowImage(from: image, scale: scale)
    }

    /// Wrap a captured window `CGImage` in an `NSImage` whose logical size is
    /// derived from the image's own backing pixel dimensions (not from any
    /// overlay selection rect), so it is always self-consistent at `scale`:
    /// rendered at its logical size, it reproduces exactly its pixel count,
    /// with no edge overhang into transparent space (issue #135, browser
    /// auto-snap right blank strip). Tagging from the actual `CGImage` width
    /// — rather than the requested `config.width` — also stays correct if
    /// ScreenCaptureKit ever returns a pixel count that differs from the
    /// request (e.g. under `captureResolution = .best`).
    static func windowImage(from cgImage: CGImage, scale: CGFloat) -> NSImage {
        let imageSize = NSSize(
            width: logicalSize(forPixelWidth: cgImage.width, scale: scale),
            height: logicalSize(forPixelWidth: cgImage.height, scale: scale)
        )
        return NSImage(cgImage: cgImage, size: imageSize)
    }

    /// Convert a backing-store pixel extent to the logical (point) extent that
    /// maps onto exactly that many pixels at `scale` — the inverse of the
    /// `ceil(points * scale)` rounding used to size a window capture. Tagging
    /// an `NSImage` with sizes produced by this helper keeps it self-consistent:
    /// rendered at its logical size at `scale`, it reproduces exactly its
    /// backing pixel count, so no edge overhangs into transparent space.
    static func logicalSize(forPixelWidth pixelWidth: Int, scale: CGFloat) -> CGFloat {
        CGFloat(max(pixelWidth, 0)) / max(scale, 1)
    }

    private static func captureDisplay(
        _ display: SCDisplay,
        rect: CGRect,
        scale: CGFloat,
        excludingWindows: [SCWindow]
    ) async throws -> NSImage? {
        let filter = SCContentFilter(display: display, excludingWindows: excludingWindows)
        let scale = max(scale, 1)

        // sourceRect must be in the display's local coordinate space (top-left
        // origin of *this* display), not the global CG coordinate space. For
        // extended displays whose CGDisplayBounds origin is non-zero, passing
        // the global rect captures the wrong region (or nothing).
        let displayBounds = CGDisplayBounds(display.displayID)
        let localRect = CGRect(
            x: rect.origin.x - displayBounds.origin.x,
            y: rect.origin.y - displayBounds.origin.y,
            width: rect.width,
            height: rect.height
        )

        let config = SCStreamConfiguration()
        config.sourceRect = localRect
        config.width = max(Int(ceil(rect.width * scale)), 1)
        config.height = max(Int(ceil(rect.height * scale)), 1)
        config.capturesAudio = false
        config.showsCursor = false

        let image = try await SCScreenshotManager.captureImage(
            contentFilter: filter,
            configuration: config
        )

        return NSImage(cgImage: image, size: NSSize(width: rect.width, height: rect.height))
    }

    /// Crop a region from a pre-captured full-screen CGImage (e.g. from CGDisplayCreateImage).
    static func crop(from snapshot: CGImage, captureRect: CGRect, screen: NSScreen) -> NSImage? {
        guard captureRect.width > 0, captureRect.height > 0 else { return nil }
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            return nil
        }
        let displayBounds = CGDisplayBounds(displayID)

        // Convert global CG rect to display-local coordinates
        let localRect = CGRect(
            x: captureRect.origin.x - displayBounds.origin.x,
            y: captureRect.origin.y - displayBounds.origin.y,
            width: captureRect.width,
            height: captureRect.height
        )

        // Scale to image pixel coordinates (Retina)
        let scaleX = CGFloat(snapshot.width) / displayBounds.width
        let scaleY = CGFloat(snapshot.height) / displayBounds.height
        let imageRect = CGRect(
            x: localRect.origin.x * scaleX,
            y: localRect.origin.y * scaleY,
            width: localRect.width * scaleX,
            height: localRect.height * scaleY
        )

        guard let cropped = snapshot.cropping(to: imageRect) else { return nil }
        return NSImage(cgImage: cropped, size: NSSize(width: captureRect.width, height: captureRect.height))
    }

    private nonisolated final class CaptureResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var image: NSImage?

        func set(_ image: NSImage?) {
            lock.lock()
            self.image = image
            lock.unlock()
        }

        func get() -> NSImage? {
            lock.lock()
            defer { lock.unlock() }
            return image
        }
    }

    /// P1-24: SCShareableContent 跨隔离传递的安全包装（SDK 未声明
    /// Sendable；实际使用仅在预取完成后的捕获调用链，无共享可变状态）。
    private nonisolated final class ShareableContentBox: @unchecked Sendable {
        var content: SCShareableContent?

        init(content: SCShareableContent? = nil) {
            self.content = content
        }
    }
}
