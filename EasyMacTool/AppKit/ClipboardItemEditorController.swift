import AppKit
import CoreImage
import Vision

/// 条目编辑面板（对齐 Paste 的 Edit Item）。
/// 按条目类型提供不同编辑能力：
/// - 文本：富文本（粗体/斜体/下划线/删除线；系统 Writing Tools 由 NSTextView 自带）
/// - 链接：URL + 标题
/// - 颜色：色值（NSColorWell + hex 输入双向同步）
/// - 图片：左旋/右旋、移除背景（Vision 主体分割）
///
/// 形态参考同项目的 `TextQRCodeWindowController`：NSPanel + 单例 current。
/// 保存后通过 `ClipboardManager.update` / `updateImage` 写回并落盘。
final class ClipboardItemEditorController: NSWindowController, NSWindowDelegate {
    private static var current: ClipboardItemEditorController?

    private let item: ClipboardItem
    private weak var manager: ClipboardManager?
    private let onFinish: () -> Void

    // 文本
    private var textView: NSTextView?
    // 链接
    private var urlField: NSTextField?
    private var titleField: NSTextField?
    // 颜色
    private var colorWell: NSColorWell?
    private var hexField: NSTextField?
    // 图片
    private var imageView: NSImageView?
    private var busyLabel: NSTextField?
    /// 图片编辑的累积结果（旋转/去背景逐步叠加），保存时写入。
    private var workingTIFF: Data?

    // MARK: - Presentation

    static func present(item: ClipboardItem,
                        manager: ClipboardManager,
                        onFinish: @escaping () -> Void = {}) {
        current?.close()
        let controller = ClipboardItemEditorController(item: item, manager: manager, onFinish: onFinish)
        current = controller
        controller.show()
    }

    private init(item: ClipboardItem, manager: ClipboardManager, onFinish: @escaping () -> Void) {
        self.item = item
        self.manager = manager
        self.onFinish = onFinish
        let size = Self.contentSize(for: item)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.title = Self.windowTitle(for: item)
        panel.isMovableByWindowBackground = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 4)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false
        panel.backgroundColor = .windowBackgroundColor
        super.init(window: panel)
        panel.delegate = self
        buildContent(in: panel)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func show() {
        guard let window else { return }
        window.center()
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if let textView {
            window.makeFirstResponder(textView)
        } else if let urlField {
            window.makeFirstResponder(urlField)
        }
    }

    private static func contentSize(for item: ClipboardItem) -> NSSize {
        switch item.kind {
        case .text: return NSSize(width: 560, height: 520)
        case .url: return NSSize(width: 520, height: 300)
        case .color: return NSSize(width: 520, height: 280)
        case .image: return NSSize(width: 680, height: 560)
        case .file: return NSSize(width: 480, height: 220)
        }
    }

    private static func windowTitle(for item: ClipboardItem) -> String {
        switch item.kind {
        case .text: return "编辑文本"
        case .url: return "编辑链接"
        case .color: return "编辑颜色"
        case .image: return "编辑图片"
        case .file: return "编辑条目"
        }
    }

    // MARK: - Window delegate

    func windowWillClose(_ notification: Notification) {
        if Self.current === self { Self.current = nil }
        onFinish()
    }

    // MARK: - Content

    private func buildContent(in panel: NSPanel) {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false

        switch item.kind {
        case .text:
            buildTextEditor(into: stack)
        case .url:
            buildLinkEditor(into: stack)
        case .color:
            buildColorEditor(into: stack)
        case .image:
            buildImageEditor(into: stack)
        case .file:
            buildReadOnlyNote(into: stack, text: "文件条目暂不支持编辑。")
        }

        // 底部按钮行（宽度撑满 stack，按钮右对齐）
        let actions = makeActionsRow()
        stack.addArrangedSubview(actions)
        actions.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        panel.contentView = container
    }

    private func makeActionsRow() -> NSView {
        let save = NSButton(title: "保存修改", target: self, action: #selector(saveTapped))
        save.bezelStyle = .rounded
        // 刻意不设 "\r" 默认键：否则它在 NSTextView 中会抢走回车，
        // 导致富文本无法换行（也无法在 URL/色值字段里用回车提交）。
        let discard = NSButton(title: "放弃", target: self, action: #selector(discardTapped))
        discard.bezelStyle = .rounded
        discard.keyEquivalent = "\u{1b}"   // Esc 放弃并关闭

        // 弹性占位：低 hugging 让它在横向 stack 中吸收剩余空间，把按钮推到右侧。
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [spacer, discard, save])
        row.orientation = .horizontal
        row.spacing = 8
        row.distribution = .fill
        return row
    }

    // MARK: - 文本编辑

    private func buildTextEditor(into stack: NSStackView) {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.translatesAutoresizingMaskIntoConstraints = false

        let tv = NSTextView()
        tv.isRichText = true
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.font = .systemFont(ofSize: 13)
        tv.textContainerInset = NSSize(width: 6, height: 8)
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true

        if let rtf = item.rtfData,
           let attr = try? NSAttributedString(
               data: rtf,
               options: [.documentType: NSAttributedString.DocumentType.rtf],
               documentAttributes: nil) {
            tv.textStorage?.setAttributedString(attr)
        } else if case .text(let s) = item.kind {
            tv.string = s
        }
        scroll.documentView = tv
        textView = tv

        stack.addArrangedSubview(makeTextToolbar())
        stack.addArrangedSubview(scroll)
        scroll.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true
    }

    private func makeTextToolbar() -> NSView {
        let bold = toolButton("B", action: #selector(toggleBold), bold: true)
        bold.toolTip = "粗体"
        let italic = toolButton("I", action: #selector(toggleItalic), italic: true)
        italic.toolTip = "斜体"
        let underline = toolButton("U", action: #selector(toggleUnderline), underline: true)
        underline.toolTip = "下划线"
        let strike = toolButton("S", action: #selector(toggleStrikethrough), strike: true)
        strike.toolTip = "删除线"

        let hint = NSTextField(labelWithString: "选中文字后点击应用样式；系统「写作工具」可在右键菜单中使用。")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor

        let row = NSStackView(views: [bold, italic, underline, strike, hint])
        row.orientation = .horizontal
        row.spacing = 6
        return row
    }

    private func toolButton(_ title: String,
                            action: Selector,
                            bold: Bool = false,
                            italic: Bool = false,
                            underline: Bool = false,
                            strike: Bool = false) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.setContentHuggingPriority(.required, for: .horizontal)
        let base = NSFont.systemFont(ofSize: 13)
        var font = base
        var traits: NSFontDescriptor.SymbolicTraits = []
        if bold { traits.insert(.bold) }
        if italic { traits.insert(.italic) }
        if !traits.isEmpty {
            let desc = base.fontDescriptor.withSymbolicTraits(traits)
            font = NSFont(descriptor: desc, size: 13) ?? base
        }
        button.font = font
        if underline || strike {
            let attributed = NSAttributedString(string: title, attributes: [
                .font: font,
                underline ? .underlineStyle : .strikethroughStyle: NSUnderlineStyle.single.rawValue
            ])
            button.attributedTitle = attributed
        }
        return button
    }

    /// 样式作用范围：有选区用选区，否则用整篇。
    private func styleTargetRange() -> NSRange {
        guard let tv = textView, let storage = tv.textStorage else { return NSRange(location: 0, length: 0) }
        let selection = tv.selectedRange()
        return selection.length > 0 ? selection : NSRange(location: 0, length: storage.length)
    }

    @objc private func toggleBold() { toggleFontTrait(.boldFontMask) }
    @objc private func toggleItalic() { toggleFontTrait(.italicFontMask) }

    private func toggleFontTrait(_ trait: NSFontTraitMask) {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let range = styleTargetRange()
        guard range.length > 0 else { return }
        let manager = NSFontManager.shared
        storage.beginEditing()
        storage.enumerateAttribute(.font, in: range, options: []) { value, subRange, _ in
            let font = (value as? NSFont) ?? NSFont.systemFont(ofSize: 13)
            let hasTrait = manager.traits(of: font).contains(trait)
            let newFont = hasTrait
                ? manager.convert(font, toNotHaveTrait: trait)
                : manager.convert(font, toHaveTrait: trait)
            storage.addAttribute(.font, value: newFont, range: subRange)
        }
        storage.endEditing()
        tv.didChangeText()
    }

    @objc private func toggleUnderline() { toggleStyleAttribute(.underlineStyle) }
    @objc private func toggleStrikethrough() { toggleStyleAttribute(.strikethroughStyle) }

    private func toggleStyleAttribute(_ key: NSAttributedString.Key) {
        guard let tv = textView, let storage = tv.textStorage else { return }
        let range = styleTargetRange()
        guard range.length > 0 else { return }
        storage.beginEditing()
        storage.enumerateAttribute(key, in: range, options: []) { value, subRange, _ in
            let active = (value as? Int) == NSUnderlineStyle.single.rawValue
            if active {
                storage.removeAttribute(key, range: subRange)
            } else {
                storage.addAttribute(key, value: NSUnderlineStyle.single.rawValue, range: subRange)
            }
        }
        storage.endEditing()
        tv.didChangeText()
    }

    // MARK: - 链接编辑

    private func buildLinkEditor(into stack: NSStackView) {
        var urlString = ""
        var titleString = ""
        if case .url(let url, let title) = item.kind {
            urlString = url.absoluteString
            titleString = title ?? ""
        }

        let urlLabel = NSTextField(labelWithString: "URL")
        let url = NSTextField(string: urlString)
        url.placeholderString = "https://example.com"
        urlField = url

        let titleLabel = NSTextField(labelWithString: "标题（可留空）")
        let title = NSTextField(string: titleString)
        title.placeholderString = "链接标题"
        titleField = title

        for view in [urlLabel, url, titleLabel, title] {
            view.translatesAutoresizingMaskIntoConstraints = false
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
    }

    // MARK: - 颜色编辑

    private func buildColorEditor(into stack: NSStackView) {
        var initial = NSColor(calibratedRed: 0, green: 0, blue: 0, alpha: 1)
        if case .color(let color, _) = item.kind { initial = color }

        let well = NSColorWell()
        well.color = initial
        well.target = self
        well.action = #selector(colorWellChanged)
        colorWell = well

        let hex = NSTextField(string: Self.hexString(initial))
        hex.placeholderString = "#RRGGBB"
        hex.target = self
        hex.action = #selector(hexFieldChanged)
        hexField = hex

        let row = NSStackView(views: [NSTextField(labelWithString: "颜色"), well, hex])
        row.orientation = .horizontal
        row.spacing = 10
        stack.addArrangedSubview(row)

        let hint = NSTextField(labelWithString: "拖动色盘取色，或直接输入 #RRGGBB。")
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .secondaryLabelColor
        stack.addArrangedSubview(hint)
    }

    @objc private func colorWellChanged() {
        guard let color = colorWell?.color else { return }
        hexField?.stringValue = Self.hexString(color)
    }

    @objc private func hexFieldChanged() {
        guard let hex = hexField?.stringValue,
              let (color, _) = ColorStringParser.parse(hex) else {
            ToastWindow.show(message: "色值格式不正确，应为 #RRGGBB")
            if let color = colorWell?.color { hexField?.stringValue = Self.hexString(color) }
            return
        }
        colorWell?.color = color
    }

    private static func hexString(_ color: NSColor) -> String {
        let c = color.usingColorSpace(.sRGB) ?? NSColor(calibratedRed: 0, green: 0, blue: 0, alpha: 1)
        return String(format: "#%02X%02X%02X",
                      Int(round(c.redComponent * 255)),
                      Int(round(c.greenComponent * 255)),
                      Int(round(c.blueComponent * 255)))
    }

    // MARK: - 图片编辑

    private func buildImageEditor(into stack: NSStackView) {
        let image = NSImageView()
        image.imageScaling = .scaleProportionallyUpOrDown
        image.wantsLayer = true
        image.layer?.borderColor = NSColor.separatorColor.cgColor
        image.layer?.borderWidth = 1
        image.translatesAutoresizingMaskIntoConstraints = false
        imageView = image

        let rotateLeft = NSButton(title: "向左旋转", target: self, action: #selector(rotateLeftTapped))
        rotateLeft.bezelStyle = .rounded
        let rotateRight = NSButton(title: "向右旋转", target: self, action: #selector(rotateRightTapped))
        rotateRight.bezelStyle = .rounded
        let removeBG = NSButton(title: "移除背景", target: self, action: #selector(removeBackgroundTapped))
        removeBG.bezelStyle = .rounded

        let controls = NSStackView(views: [rotateLeft, rotateRight, removeBG])
        controls.orientation = .horizontal
        controls.spacing = 8

        let busy = NSTextField(labelWithString: "")
        busy.font = .systemFont(ofSize: 11)
        busy.textColor = .secondaryLabelColor
        busyLabel = busy

        stack.addArrangedSubview(controls)
        stack.addArrangedSubview(image)
        stack.addArrangedSubview(busy)
        image.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        image.heightAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true

        // 冷数据（>3 天）需先从磁盘 warmUp 才能编辑。
        if case .image(let data, _) = item.kind, let data {
            workingTIFF = data
            refreshImagePreview()
        } else {
            busyLabel?.stringValue = "正在从磁盘加载图片…"
            Task { [weak self] in
                await self?.item.warmUpAsync()
                guard let self else { return }
                if case .image(let data, _) = self.item.kind, let data {
                    self.workingTIFF = data
                    self.refreshImagePreview()
                } else {
                    self.busyLabel?.stringValue = "图片加载失败，无法编辑。"
                }
            }
        }
    }

    private func refreshImagePreview() {
        busyLabel?.stringValue = ""
        guard let data = workingTIFF, let image = NSImage(data: data) else {
            imageView?.image = nil
            return
        }
        imageView?.image = image
    }

    @objc private func rotateLeftTapped() { rotate(clockwise: false) }
    @objc private func rotateRightTapped() { rotate(clockwise: true) }

    private func rotate(clockwise: Bool) {
        guard let data = workingTIFF,
              let image = NSImage(data: data),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            ToastWindow.show(message: "图片不可用，无法旋转")
            return
        }
        guard let rotated = Self.rotatedTIFF(from: cg, clockwise: clockwise) else {
            ToastWindow.show(message: "旋转失败")
            return
        }
        workingTIFF = rotated
        refreshImagePreview()
    }

    @objc private func removeBackgroundTapped() {
        guard let data = workingTIFF,
              let image = NSImage(data: data),
              let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            ToastWindow.show(message: "图片不可用，无法移除背景")
            return
        }
        busyLabel?.stringValue = "正在移除背景…"
        Task { [weak self] in
            let result: Data? = await Task.detached { Self.subjectLiftedTIFF(from: cg) }.value
            guard let self else { return }
            if let result {
                self.workingTIFF = result
                self.refreshImagePreview()
            } else {
                self.busyLabel?.stringValue = ""
                ToastWindow.show(message: "此图片不支持移除背景")
            }
        }
    }

    /// 90° 旋转（CGContext 重绘，保留原始像素）。
    nonisolated private static func rotatedTIFF(from image: CGImage, clockwise: Bool) -> Data? {
        let width = image.width
        let height = image.height
        let newWidth = height
        let newHeight = width
        guard let context = CGContext(
            data: nil,
            width: newWidth,
            height: newHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.translateBy(x: CGFloat(newWidth) / 2, y: CGFloat(newHeight) / 2)
        context.rotate(by: clockwise ? (-CGFloat.pi / 2) : (CGFloat.pi / 2))
        context.translateBy(x: -CGFloat(width) / 2, y: -CGFloat(height) / 2)
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let output = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: output).representation(using: .tiff, properties: [:])
    }

    /// Vision 主体分割（移除背景）。失败返回 nil（调用方提示不适用）。
    nonisolated private static func subjectLiftedTIFF(from image: CGImage) -> Data? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
            guard let observation = request.results?.first, !observation.allInstances.isEmpty else {
                return nil
            }
            let maskedBuffer = try observation.generateMaskedImage(
                ofInstances: observation.allInstances,
                from: handler,
                croppedToInstancesExtent: false
            )
            let ciImage = CIImage(cvPixelBuffer: maskedBuffer)
            let context = CIContext()
            guard let output = context.createCGImage(ciImage, from: ciImage.extent) else { return nil }
            return NSBitmapImageRep(cgImage: output).representation(using: .tiff, properties: [:])
        } catch {
            return nil
        }
    }

    // MARK: - 只读提示（文件类）

    private func buildReadOnlyNote(into stack: NSStackView, text: String) {
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = .secondaryLabelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(label)
        label.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    // MARK: - Actions

    @objc private func discardTapped() {
        close()
    }

    @objc private func saveTapped() {
        guard let manager, manager.items.contains(where: { $0.id == item.id }) else {
            ToastWindow.show(message: "条目已不存在，无法保存")
            close()
            return
        }
        switch item.kind {
        case .text:
            guard let tv = textView else { close(); return }
            let length = tv.textStorage?.length ?? 0
            let range = NSRange(location: 0, length: length)
            let rtf = tv.rtf(from: range)
            let plain = tv.string
            manager.update(item) { $0.applyEditedText(plain: plain, rtf: rtf) }
        case .url:
            let raw = urlField?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let url = URL(string: raw), url.scheme?.isEmpty == false else {
                ToastWindow.show(message: "URL 无效，请输入完整地址（含 http/https）")
                return
            }
            let title = titleField?.stringValue
            manager.update(item) { $0.applyEditedLink(url: url, title: title) }
        case .color:
            guard let color = colorWell?.color else { close(); return }
            manager.update(item) { $0.applyEditedColor(color) }
        case .image:
            guard let tiff = workingTIFF else {
                ToastWindow.show(message: "图片尚未加载完成")
                return
            }
            let thumbnail = ClipboardItem.makeThumbnail(from: tiff, max: 256)
            manager.updateImage(item, tiff: tiff, thumbnail: thumbnail)
        case .file:
            break
        }
        close()
    }
}
