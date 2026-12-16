import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

struct ScreenSnapshotTarget: Sendable {
    let displayID: CGDirectDisplayID
    let bounds: CGRect
    let scale: CGFloat
}

enum ScreenSnapshotEvent: @unchecked Sendable {
    case image(displayID: CGDirectDisplayID, image: CGImage)
    case failure(displayID: CGDirectDisplayID, error: Error)
    case finished
}

typealias ScreenSnapshotCancellation = () -> Void

protocol ScreenSnapshotProviding {
    func prewarm()

    @discardableResult
    func capture(
        targets: [ScreenSnapshotTarget],
        eventHandler: @escaping @Sendable (ScreenSnapshotEvent) -> Void
    ) -> ScreenSnapshotCancellation
}

final class ScreenSnapshotProvider: ScreenSnapshotProviding {
    static let shared = ScreenSnapshotProvider()

    private let contentCache = ScreenSnapshotContentCache()
    private let cacheEpoch = ScreenSnapshotCacheEpoch()

    private init() {}

    func prewarm() {
        let contentCache = contentCache
        let cacheEpoch = cacheEpoch.current
        Task.detached(priority: .utility) {
            do {
                _ = try await contentCache.captureContent(
                    requiredDisplayIDs: [],
                    cacheEpoch: cacheEpoch
                )
            } catch {}
        }
    }

    func invalidateAndPrewarm(displayIDs: Set<CGDirectDisplayID>) {
        let contentCache = contentCache
        let cacheEpoch = cacheEpoch.advance()
        Task.detached(priority: .utility) {
            do {
                _ = try await contentCache.captureContent(
                    requiredDisplayIDs: displayIDs,
                    cacheEpoch: cacheEpoch
                )
            } catch is CancellationError {
                return
            } catch {}
        }
    }

    @discardableResult
    func capture(
        targets: [ScreenSnapshotTarget],
        eventHandler: @escaping @Sendable (ScreenSnapshotEvent) -> Void
    ) -> ScreenSnapshotCancellation {
        let delivery = ScreenSnapshotEventDelivery(eventHandler: eventHandler)
        let contentCache = contentCache
        let requiredDisplayIDs = Set(targets.map(\.displayID))
        let epochTracker = cacheEpoch

        let task = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return }

            // P1-15: epoch 失效（屏幕重配触发 invalidateAndPrewarm advance）抛出的
            // CancellationError 是合法失效而非捕获失败。原实现直接向全部 target
            // 投递 .failure，屏幕重配瞬间误报"截图失败"。改为读取最新 epoch 有限
            // 重试一次（prewarm 的新内容加载在途，重试会搭上该次加载）；重试后仍
            // 取消则仅发 .finished 静默收尾，不发伪 failure。
            var content: SCShareableContent?
            var failure: Error?
            for _ in 0..<2 {
                do {
                    content = try await contentCache.captureContent(
                        requiredDisplayIDs: requiredDisplayIDs,
                        cacheEpoch: epochTracker.current
                    )
                    break
                } catch is CancellationError {
                    continue
                } catch {
                    failure = error
                    break
                }
            }

            guard !Task.isCancelled else { return }

            if let content {
                await withTaskGroup(of: ScreenSnapshotEvent.self) { group in
                    for target in targets {
                        group.addTask {
                            await Self.capture(
                                target: target,
                                content: content
                            )
                        }
                    }

                    for await event in group {
                        guard !Task.isCancelled else {
                            group.cancelAll()
                            return
                        }
                        delivery.send(event)
                    }
                }
            } else if let failure {
                for target in targets {
                    delivery.send(.failure(displayID: target.displayID, error: failure))
                }
            }

            guard !Task.isCancelled else { return }
            delivery.send(.finished)
        }

        return {
            delivery.cancel()
            task.cancel()
        }
    }

    private static func capture(
        target: ScreenSnapshotTarget,
        content: SCShareableContent
    ) async -> ScreenSnapshotEvent {
        guard target.bounds.width > 0,
              target.bounds.height > 0,
              target.scale > 0 else {
            return .failure(
                displayID: target.displayID,
                error: ScreenSnapshotProviderError.invalidTarget(displayID: target.displayID)
            )
        }

        guard let display = content.displays.first(where: { $0.displayID == target.displayID }) else {
            return .failure(
                displayID: target.displayID,
                error: ScreenSnapshotProviderError.displayNotFound(displayID: target.displayID)
            )
        }

        // Capture-only chrome opts out through NSWindow.sharingType = .none.
        // The selection overlay stays shareable so external recorders can see
        // it; its backdrop capture starts before the overlay is presented.
        // Do not exclude the whole EasyMacTool process here: Settings, pinned
        // images, menus and popovers are valid screenshot targets and must
        // remain in the frozen desktop image.
        let filter = SCContentFilter(display: display, excludingWindows: [])

        let configuration = SCStreamConfiguration()
        configuration.width = max(Int(ceil(target.bounds.width * target.scale)), 1)
        configuration.height = max(Int(ceil(target.bounds.height * target.scale)), 1)
        configuration.capturesAudio = false
        configuration.showsCursor = false
        configuration.captureResolution = .best

        do {
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )
            return .image(displayID: target.displayID, image: image)
        } catch {
            return .failure(displayID: target.displayID, error: error)
        }
    }
}

private final class ScreenSnapshotCacheEpoch: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var current: Int {
        lock.withLock { value }
    }

    func advance() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

private actor ScreenSnapshotContentCache {
    private struct ContentLoad {
        let id: UUID
        let task: Task<SCShareableContent, Error>
    }

    private var cachedContent: SCShareableContent?
    private var loading: ContentLoad?
    private var activeEpoch = 0

    func captureContent(
        requiredDisplayIDs: Set<CGDirectDisplayID>,
        cacheEpoch: Int
    ) async throws -> SCShareableContent {
        synchronize(to: cacheEpoch)
        let content = try await displayContent(
            requiredDisplayIDs: requiredDisplayIDs,
            cacheEpoch: cacheEpoch
        )
        try validate(cacheEpoch)
        return content
    }

    private func displayContent(
        requiredDisplayIDs: Set<CGDirectDisplayID>,
        cacheEpoch: Int
    ) async throws -> SCShareableContent {
        try validate(cacheEpoch)
        if let cachedContent,
           isSuitable(
               cachedContent,
               requiredDisplayIDs: requiredDisplayIDs
           ) {
            return cachedContent
        }
        var content = try await loadFreshContent()
        try validate(cacheEpoch)
        if !isSuitable(
            content,
            requiredDisplayIDs: requiredDisplayIDs
        ) {
            cachedContent = nil
            content = try await loadFreshContent()
            try validate(cacheEpoch)
        }
        cachedContent = content
        return content
    }

    private func loadFreshContent() async throws -> SCShareableContent {
        if let loading {
            return try await loading.task.value
        }

        let id = UUID()
        let task = Task.detached(priority: .userInitiated) {
            try await SCShareableContent.excludingDesktopWindows(
                false,
                onScreenWindowsOnly: true
            )
        }
        loading = ContentLoad(id: id, task: task)

        do {
            let content = try await task.value
            if loading?.id == id {
                loading = nil
            }
            return content
        } catch {
            if loading?.id == id {
                loading = nil
            }
            throw error
        }
    }

    private func synchronize(to cacheEpoch: Int) {
        guard cacheEpoch > activeEpoch else { return }
        activeEpoch = cacheEpoch
        cachedContent = nil
        loading?.task.cancel()
        loading = nil
    }

    private func validate(_ cacheEpoch: Int) throws {
        guard cacheEpoch == activeEpoch else {
            throw CancellationError()
        }
    }

    private func isSuitable(
        _ content: SCShareableContent,
        requiredDisplayIDs: Set<CGDirectDisplayID>
    ) -> Bool {
        let displayIDs = Set(content.displays.map(\.displayID))
        return requiredDisplayIDs.isSubset(of: displayIDs)
    }
}

nonisolated private final class ScreenSnapshotEventDelivery: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var eventHandler: (@Sendable (ScreenSnapshotEvent) -> Void)?
    private var isCancelled = false

    init(eventHandler: @escaping @Sendable (ScreenSnapshotEvent) -> Void) {
        self.eventHandler = eventHandler
    }

    func send(_ event: ScreenSnapshotEvent) {
        lock.lock()
        defer { lock.unlock() }
        guard !isCancelled else { return }
        eventHandler?(event)
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        isCancelled = true
        eventHandler = nil
    }
}

private enum ScreenSnapshotProviderError: LocalizedError {
    case invalidTarget(displayID: CGDirectDisplayID)
    case displayNotFound(displayID: CGDirectDisplayID)

    var errorDescription: String? {
        switch self {
        case let .invalidTarget(displayID):
            return "Invalid screen snapshot target for display \(displayID)"
        case let .displayNotFound(displayID):
            return "ScreenCaptureKit display \(displayID) was not found"
        }
    }
}
