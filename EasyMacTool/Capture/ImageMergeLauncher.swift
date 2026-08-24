import AppKit

final class ImageMergeLauncher {
    static let shared = ImageMergeLauncher()

    var onContinueEditing: ((NSImage) -> Void)?

    private var windowController: ImageMergeWindowController?

    var isWorkbenchActive: Bool {
        windowController?.window?.isVisible == true
    }

    private init() {}

    func openEmpty() {
        if let windowController, windowController.window?.isVisible == true {
            windowController.show()
            return
        }
        present(document: ImageMergeDocument())
    }

    func openFromFinderSelection() {
        if let windowController, windowController.window?.isVisible == true {
            windowController.show()
            return
        }
        // P1-26/P1-28: Finder 查询（AppleScript IPC，Finder 忙时阻塞数秒）
        // 后台执行，完成后回主线程按原顺序走打开分支。
        Task.detached(priority: .userInitiated) { [weak self] in
            let urls = FinderSelection.currentImageFileURLs()
            await MainActor.run {
                guard let self else { return }
                guard urls.count >= 2 else {
                    ToastWindow.show(message: L10n.imageMergeNeedTwoImages)
                    return
                }
                self.open(urls: urls)
            }
        }
    }

    func openFromShortcutSources() {
        if let windowController, windowController.window?.isVisible == true {
            windowController.show()
            return
        }
        // P1-26/P1-28: Finder 查询后台执行；剪贴板读取留在 MainActor.run 内
        //（pasteboard IPC 非本项范围）。
        Task.detached(priority: .userInitiated) { [weak self] in
            let finderURLs = FinderSelection.currentImageFileURLs()
            await MainActor.run {
                guard let self else { return }
                if !finderURLs.isEmpty {
                    self.open(urls: finderURLs)
                    return
                }
                let clipboardURLs = ClipboardImageSource.currentImageFileURLs()
                if !clipboardURLs.isEmpty {
                    self.open(urls: clipboardURLs)
                    return
                }
                if let image = ClipboardImageSource.currentImage(),
                   let item = ImageMergeDocument.item(fromClipboardImage: image) {
                    self.present(document: ImageMergeDocument(items: [item]))
                    return
                }
                self.openEmpty()
            }
        }
    }

    func open(urls: [URL]) {
        if let windowController, windowController.window?.isVisible == true {
            windowController.appendImages(from: urls)
            windowController.show()
            return
        }
        // P1-26: 新建窗口分支的图片读盘解码后台执行（原主线程逐个同步解码卡 UI）。
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = ImageMergeDocument.loadItems(from: urls)
            await MainActor.run {
                guard let self else { return }
                let document = ImageMergeDocument(items: result.items)
                self.present(document: document)
                if result.failedCount > 0 {
                    ToastWindow.show(message: L10n.imageMergeSomeImagesSkipped)
                }
            }
        }
    }

    private func present(document: ImageMergeDocument) {
        let controller = ImageMergeWindowController(
            document: document,
            onContinueEditing: { [weak self] image in
                self?.onContinueEditing?(image)
            },
            onClose: { [weak self] in
                self?.windowController = nil
            }
        )
        windowController = controller
        controller.show()
    }
}
