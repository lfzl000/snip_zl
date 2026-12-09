import AppKit
import SnipZLCore

private final class ToolbarTooltipLabel: NSTextField {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class ToolbarDownloadBadge: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Compact native frosted floating toolbar for screenshot annotations and export actions.
@MainActor
final class CaptureToolbarView: NSView {
    struct Callbacks {
        let onSelectTool: (AnnotationToolKind) -> Void
        let onSelectColor: (RGBA) -> Void
        let onPickCustomColor: () -> Void
        let onSelectStrokeWidth: (CGFloat) -> Void
        let onSelectFontSize: (CGFloat) -> Void
        let onToggleFilled: () -> Void
        let onToggleCornerRadius: () -> Void
        let onSelectBackdrop: (TextBackdropStyle) -> Void
        let onUndo: () -> Void
        let onRedo: () -> Void
        let onScrollCapture: (() -> Void)?
        let onOCR: (() -> Void)?
        let onTranslate: (() -> Void)?
        let onPin: () -> Void
        let onCancel: () -> Void
        let onSave: () -> Void
        let onCopy: () -> Void
    }

    static let presetColors: [(RGBA, String)] = [
        (.red, "红色"),
        (.orange, "橙色"),
        (.yellow, "黄色"),
        (.green, "绿色"),
        (.blue, "蓝色"),
        (.white, "白色"),
        (.black, "黑色")
    ]

    static let strokePresets: [CGFloat] = [2.0, 4.0, 7.0]
    static let fontPresets: [CGFloat] = [16.0, 24.0, 34.0]

    private let callbacks: Callbacks

    private let primaryContainer = NSVisualEffectView()
    private let styleContainer = NSVisualEffectView()

    private var toolButtons: [AnnotationToolKind: NSButton] = [:]
    private var undoButton: NSButton!
    private var redoButton: NSButton!
    private var scrollButton: NSButton?
    private var ocrButton: NSButton?
    private var ocrDownloadBadge: NSImageView?
    private var translateButton: NSButton?
    private var translateDownloadBadge: NSImageView?

    private var colorButtons: [(RGBA, NSButton)] = []
    private var customColorButton: NSButton!
    private var sizeButtons: [NSButton] = []
    private var fillToggleButton: NSButton!
    private var cornerRadiusButton: NSButton!
    private var backdropSegmented: NSSegmentedControl!

    private var activeTool: AnnotationToolKind = .select
    private var activeColor: RGBA = .red
    private var activeStrokeWidth: CGFloat = 4.0
    private var activeFontSize: CGFloat = 24.0
    private var activeFilled: Bool = false
    private var activeCornerRadius: CGFloat = 0.0
    private var activeBackdrop: TextBackdropStyle = .shadow
    private var showsStyleStrip: Bool = false
    private var toolControls: [NSControl] = []
    private var hoverTrackingArea: NSTrackingArea?
    private weak var hoveredControl: NSControl?
    private var tooltipTask: Task<Void, Never>?
    private var tooltipLabel: ToolbarTooltipLabel?

    override var isFlipped: Bool { true }

    override var isHidden: Bool {
        didSet { if isHidden { dismissTooltip() } }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(
            rect: bounds, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func viewWillMove(toSuperview newSuperview: NSView?) {
        dismissTooltip()
        super.viewWillMove(toSuperview: newSuperview)
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { dismissTooltip() }
        super.viewWillMove(toWindow: newWindow)
    }

    override func mouseEntered(with event: NSEvent) { trackTooltip(at: event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { trackTooltip(at: event.locationInWindow) }
    override func mouseExited(with event: NSEvent) { dismissTooltip() }

    private func trackTooltip(at windowPoint: CGPoint) {
        let target = toolControls.first { control in
            !control.isHiddenOrHasHiddenAncestor && control.bounds.contains(control.convert(windowPoint, from: nil))
        }
        guard target != hoveredControl else { return }
        dismissTooltip()
        guard let target else { return }
        hoveredControl = target
        tooltipTask = Task { @MainActor [weak self, weak target] in
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard let self, let target, self.hoveredControl === target,
                  !target.isHiddenOrHasHiddenAncestor,
                  let host = self.superview, let name = target.accessibilityHelp(), !name.isEmpty else { return }

            let label = ToolbarTooltipLabel(labelWithString: name)
            label.font = .systemFont(ofSize: 12, weight: .medium)
            label.textColor = .white
            label.alignment = .center
            label.drawsBackground = true
            label.backgroundColor = NSColor(white: 0.10, alpha: 0.96)
            label.wantsLayer = true
            label.layer?.cornerRadius = 6
            label.layer?.masksToBounds = true
            let size = CGSize(width: label.fittingSize.width + 16, height: label.fittingSize.height + 8)
            let button = target.convert(target.bounds, to: host)
            let x = min(max(host.bounds.minX + 4, button.midX - size.width / 2),
                        max(host.bounds.minX + 4, host.bounds.maxX - size.width - 4))
            let above = host.isFlipped ? button.minY - size.height - 6 : button.maxY + 6
            let below = host.isFlipped ? button.maxY + 6 : button.minY - size.height - 6
            let y = above >= host.bounds.minY && above + size.height <= host.bounds.maxY ? above : below
            label.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
            host.addSubview(label, positioned: .above, relativeTo: self)
            self.tooltipLabel = label
        }
    }

    private func dismissTooltip() {
        tooltipTask?.cancel()
        tooltipTask = nil
        tooltipLabel?.removeFromSuperview()
        tooltipLabel = nil
        hoveredControl = nil
    }

    init(callbacks: Callbacks) {
        self.callbacks = callbacks
        super.init(frame: .zero)
        wantsLayer = true
        buildPrimaryBar()
        buildStyleBar()
        relayout()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var preferredSize: CGSize {
        let primarySize = primaryContainer.frame.size
        if showsStyleStrip {
            let styleSize = styleContainer.frame.size
            return CGSize(
                width: max(primarySize.width, styleSize.width),
                height: primarySize.height + 6 + styleSize.height
            )
        }
        return primarySize
    }

    func updateExtensionBadges(
        ocrInstalled: Bool,
        ocrEnabled: Bool,
        translateInstalled: Bool,
        translateEnabled: Bool
    ) {
        ocrButton?.isHidden = !ocrEnabled
        ocrDownloadBadge?.isHidden = ocrInstalled || !ocrEnabled
        ocrButton?.setAccessibilityHelp(ocrInstalled
            ? "文字提取 OCR"
            : "文字提取 OCR（未安装，点击按需下载）")

        translateButton?.isHidden = !translateEnabled
        translateDownloadBadge?.isHidden = translateInstalled || !translateEnabled
        translateButton?.setAccessibilityHelp(translateInstalled
            ? "截图翻译"
            : "截图翻译（未安装，点击按需下载）")

        relayout()
    }

    func updateState(
        tool: AnnotationToolKind,
        selectedAnnotationKind: AnnotationToolKind? = nil,
        hasSelectedAnnotation: Bool,
        color: RGBA,
        strokeWidth: CGFloat,
        fontSize: CGFloat,
        filled: Bool,
        cornerRadius: CGFloat,
        backdrop: TextBackdropStyle,
        canUndo: Bool,
        canRedo: Bool
    ) {
        activeTool = tool
        activeColor = color
        activeStrokeWidth = strokeWidth
        activeFontSize = fontSize
        activeFilled = filled
        activeCornerRadius = cornerRadius
        activeBackdrop = backdrop
        showsStyleStrip = (tool != .select) || hasSelectedAnnotation

        for (kind, button) in toolButtons {
            let isSelected = (kind == tool)
            button.contentTintColor = isSelected ? .white : NSColor(white: 0.92, alpha: 1)
            button.layer?.backgroundColor = isSelected
                ? NSColor.controlAccentColor.cgColor
                : NSColor.clear.cgColor
        }

        undoButton.isEnabled = canUndo
        redoButton.isEnabled = canRedo

        var matchedPreset = false
        for (preset, btn) in colorButtons {
            let selected = (preset == color)
            if selected { matchedPreset = true }
            btn.layer?.borderColor = selected
                ? NSColor.white.cgColor
                : NSColor(white: 1, alpha: 0.25).cgColor
            btn.layer?.borderWidth = selected ? 2.5 : 1.0
        }

        // Highlight custom color picker swatch when using a non-preset color
        if !matchedPreset {
            customColorButton.layer?.backgroundColor = NSColor(
                srgbRed: color.red,
                green: color.green,
                blue: color.blue,
                alpha: color.alpha
            ).cgColor
            customColorButton.layer?.borderColor = NSColor.white.cgColor
            customColorButton.layer?.borderWidth = 2.2
        } else {
            customColorButton.layer?.backgroundColor = NSColor(white: 1, alpha: 0.12).cgColor
            customColorButton.layer?.borderColor = NSColor(white: 1, alpha: 0.28).cgColor
            customColorButton.layer?.borderWidth = 1.0
        }

        let effectiveStyleTool = (tool != .select) ? tool : (selectedAnnotationKind ?? .rectangle)
        let isTextMode = (effectiveStyleTool == .text)
        let isRectMode = (effectiveStyleTool == .rectangle)
        let isShapeMode = (effectiveStyleTool == .rectangle || effectiveStyleTool == .ellipse)

        fillToggleButton.isHidden = !isShapeMode
        fillToggleButton.contentTintColor = filled ? .controlAccentColor : NSColor(white: 0.85, alpha: 1)
        fillToggleButton.setAccessibilityHelp(filled ? "半透明填充（点击切为空心）" : "空心描边（点击切为半透明填充）")

        cornerRadiusButton.isHidden = !isRectMode
        let isRounded = cornerRadius > 0.5
        cornerRadiusButton.image = NSImage(
            systemSymbolName: isRounded ? "squircle" : "square",
            accessibilityDescription: "圆角切换"
        )
        cornerRadiusButton.contentTintColor = isRounded ? .controlAccentColor : NSColor(white: 0.85, alpha: 1)
        cornerRadiusButton.setAccessibilityHelp(isRounded ? "圆角矩形（点击切为直角）" : "直角矩形（点击切为圆角）")

        backdropSegmented.isHidden = !isTextMode
        switch backdrop {
        case .none: backdropSegmented.selectedSegment = 0
        case .shadow: backdropSegmented.selectedSegment = 1
        case .pill: backdropSegmented.selectedSegment = 2
        }

        let currentSizes = isTextMode ? Self.fontPresets : Self.strokePresets
        let activeVal = isTextMode ? fontSize : strokeWidth
        let labels = isTextMode ? ["小", "中", "大"] : ["细", "中", "粗"]
        for (idx, btn) in sizeButtons.enumerated() where idx < currentSizes.count {
            btn.title = labels[idx]
            btn.setAccessibilityHelp(isTextMode ? "字号 \(Int(currentSizes[idx])) pt" : "线宽 \(Int(currentSizes[idx])) pt")
            let isSelected = abs(currentSizes[idx] - activeVal) < 1.1
            btn.layer?.backgroundColor = isSelected
                ? NSColor.controlAccentColor.cgColor
                : NSColor(white: 1, alpha: 0.08).cgColor
        }

        styleContainer.isHidden = !showsStyleStrip
        relayout()
    }

    // MARK: - Construction

    private func configureGlassBox(_ box: NSVisualEffectView) {
        box.material = .hudWindow
        box.blendingMode = .withinWindow
        box.state = .active
        box.appearance = NSAppearance(named: .darkAqua)
        box.wantsLayer = true
        box.layer?.cornerRadius = 9
        box.layer?.masksToBounds = true
        box.layer?.borderColor = NSColor(white: 1, alpha: 0.16).cgColor
        box.layer?.borderWidth = 0.8
    }

    private func buildPrimaryBar() {
        configureGlassBox(primaryContainer)
        addSubview(primaryContainer)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)

        let tools: [(AnnotationToolKind, String, String)] = [
            (.rectangle, "rectangle", "矩形 (1 / R)"),
            (.ellipse, "circle", "圆形 (2 / O)"),
            (.line, "line.diagonal", "直线 (3 / L)"),
            (.arrow, "arrow.up.right", "箭头 (4 / A)"),
            (.text, "textformat", "文字 (5 / T)"),
            (.mosaic, "square.grid.3x3.fill", "马赛克 (6)"),
            (.blur, "drop", "高斯模糊 (7)"),
            (.pen, "pencil", "自由画笔 (8)"),
            (.highlighter, "highlighter", "荧光笔 (9)"),
            (.step, "1.circle", "步骤编号 (0)")
        ]

        for (kind, symbol, tip) in tools {
            let btn = makeIconButton(
                symbol: symbol,
                tooltip: tip,
                action: #selector(handleToolClick(_:))
            )
            btn.identifier = NSUserInterfaceItemIdentifier(kind.rawValue)
            toolButtons[kind] = btn
            stack.addArrangedSubview(btn)
        }

        stack.addArrangedSubview(makeDivider())

        undoButton = makeIconButton(symbol: "arrow.uturn.backward", tooltip: "撤销 (⌘Z)", action: #selector(handleUndo))
        redoButton = makeIconButton(symbol: "arrow.uturn.forward", tooltip: "重做 (⌘⇧Z)", action: #selector(handleRedo))
        stack.addArrangedSubview(undoButton)
        stack.addArrangedSubview(redoButton)

        if callbacks.onScrollCapture != nil || callbacks.onOCR != nil || callbacks.onTranslate != nil {
            stack.addArrangedSubview(makeDivider())

            if callbacks.onScrollCapture != nil {
                let sBtn = makeIconButton(symbol: "arrow.down.to.line", tooltip: "滚动长截图（手动穿透滚动）", action: #selector(handleScrollCapture))
                scrollButton = sBtn
                stack.addArrangedSubview(sBtn)
            }

            if callbacks.onOCR != nil {
                let (btn, badge) = makeBadgedIconButton(
                    symbol: "doc.text.viewfinder",
                    tooltip: "文字提取 OCR（按需扩展）",
                    action: #selector(handleOCR)
                )
                ocrButton = btn
                ocrDownloadBadge = badge
                stack.addArrangedSubview(btn)
            }

            if callbacks.onTranslate != nil {
                let (btn, badge) = makeBadgedIconButton(
                    symbol: "translate",
                    tooltip: "截图翻译（按需扩展）",
                    action: #selector(handleTranslate)
                )
                translateButton = btn
                translateDownloadBadge = badge
                stack.addArrangedSubview(btn)
            }
        }

        stack.addArrangedSubview(makeDivider())

        let cancelBtn = makeIconButton(symbol: "xmark", tooltip: "取消退出 (Esc)", action: #selector(handleCancel))
        let saveBtn = makeIconButton(symbol: "square.and.arrow.down", tooltip: "保存图片 (⌘S / ⌘⇧S 另存为)", action: #selector(handleSave))

        let copyBtn = makeIconButton(symbol: "checkmark", tooltip: "复制到剪贴板并完成 (Enter / ⌘C)", action: #selector(handleCopy))
        copyBtn.contentTintColor = .white
        copyBtn.layer?.backgroundColor = NSColor.systemGreen.cgColor

        stack.addArrangedSubview(makeIconButton(symbol: "pin", tooltip: "贴图置顶", action: #selector(handlePin)))
        stack.addArrangedSubview(cancelBtn)
        stack.addArrangedSubview(saveBtn)
        stack.addArrangedSubview(copyBtn)

        primaryContainer.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: primaryContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: primaryContainer.trailingAnchor),
            stack.topAnchor.constraint(equalTo: primaryContainer.topAnchor),
            stack.bottomAnchor.constraint(equalTo: primaryContainer.bottomAnchor)
        ])
        primaryContainer.layoutSubtreeIfNeeded()
        primaryContainer.frame = NSRect(origin: .zero, size: stack.fittingSize)
    }

    private func buildStyleBar() {
        configureGlassBox(styleContainer)
        styleContainer.isHidden = true
        addSubview(styleContainer)

        let stack = NSStackView()
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)

        // Preset color dots
        for (idx, entry) in Self.presetColors.enumerated() {
            let btn = NSButton(frame: NSRect(x: 0, y: 0, width: 18, height: 18))
            btn.title = ""
            btn.isBordered = false
            btn.wantsLayer = true
            btn.layer?.cornerRadius = 9
            btn.layer?.backgroundColor = NSColor(
                srgbRed: entry.0.red,
                green: entry.0.green,
                blue: entry.0.blue,
                alpha: entry.0.alpha
            ).cgColor
            btn.layer?.borderColor = NSColor(white: 1, alpha: 0.25).cgColor
            btn.layer?.borderWidth = 1.0
            btn.setAccessibilityHelp(entry.1)
            toolControls.append(btn)
            btn.tag = idx
            btn.target = self
            btn.action = #selector(handleColorClick(_:))
            btn.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                btn.widthAnchor.constraint(equalToConstant: 18),
                btn.heightAnchor.constraint(equalToConstant: 18)
            ])
            colorButtons.append((entry.0, btn))
            stack.addArrangedSubview(btn)
        }

        // Custom color wheel picker button
        customColorButton = NSButton(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        customColorButton.image = NSImage(systemSymbolName: "paintpalette.fill", accessibilityDescription: "自定义色盘")
        customColorButton.imagePosition = .imageOnly
        customColorButton.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        customColorButton.isBordered = false
        customColorButton.wantsLayer = true
        customColorButton.layer?.cornerRadius = 10
        customColorButton.layer?.backgroundColor = NSColor(white: 1, alpha: 0.12).cgColor
        customColorButton.layer?.borderColor = NSColor(white: 1, alpha: 0.28).cgColor
        customColorButton.layer?.borderWidth = 1.0
        customColorButton.contentTintColor = .white
        customColorButton.setAccessibilityHelp("自定义颜色")
        toolControls.append(customColorButton)
        customColorButton.target = self
        customColorButton.action = #selector(handleCustomColorClick)
        customColorButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            customColorButton.widthAnchor.constraint(equalToConstant: 20),
            customColorButton.heightAnchor.constraint(equalToConstant: 20)
        ])
        stack.addArrangedSubview(customColorButton)

        stack.addArrangedSubview(makeDivider())

        // 3 thickness / font-size pills
        let labels = ["细", "中", "粗"]
        for (idx, label) in labels.enumerated() {
            let btn = NSButton(title: label, target: self, action: #selector(handleSizeClick(_:)))
            btn.isBordered = false
            btn.font = .systemFont(ofSize: 11, weight: .medium)
            btn.contentTintColor = .white
            btn.wantsLayer = true
            btn.layer?.cornerRadius = 5
            btn.tag = idx
            btn.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                btn.widthAnchor.constraint(equalToConstant: 24),
                btn.heightAnchor.constraint(equalToConstant: 22)
            ])
            sizeButtons.append(btn)
            toolControls.append(btn)
            stack.addArrangedSubview(btn)
        }

        // Hollow / tinted fill toggle for Rectangle & Ellipse
        fillToggleButton = makeIconButton(
            symbol: "square.fill",
            tooltip: "切换空心 / 半透明填充",
            action: #selector(handleToggleFill)
        )
        stack.addArrangedSubview(fillToggleButton)

        // Sharp / rounded corner toggle for Rectangle
        cornerRadiusButton = makeIconButton(
            symbol: "square",
            tooltip: "切换直角 / 圆角矩形",
            action: #selector(handleToggleCornerRadius)
        )
        stack.addArrangedSubview(cornerRadiusButton)

        // Text backdrop selector
        backdropSegmented = NSSegmentedControl(
            labels: ["无底", "阴影", "胶囊"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(handleBackdropChange(_:))
        )
        backdropSegmented.controlSize = .small
        backdropSegmented.setAccessibilityHelp("文字背景")
        toolControls.append(backdropSegmented)
        backdropSegmented.selectedSegment = 1
        stack.addArrangedSubview(backdropSegmented)

        styleContainer.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: styleContainer.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: styleContainer.trailingAnchor),
            stack.topAnchor.constraint(equalTo: styleContainer.topAnchor),
            stack.bottomAnchor.constraint(equalTo: styleContainer.bottomAnchor)
        ])
    }

    private func makeBadgedIconButton(
        symbol: String,
        tooltip: String,
        action: Selector
    ) -> (NSButton, NSImageView) {
        let btn = makeIconButton(symbol: symbol, tooltip: tooltip, action: action)
        let badge = ToolbarDownloadBadge()
        badge.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: "需下载")
        badge.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 8.5, weight: .bold)
        badge.contentTintColor = .systemCyan
        badge.isHidden = true
        badge.translatesAutoresizingMaskIntoConstraints = false
        btn.addSubview(badge)
        NSLayoutConstraint.activate([
            badge.trailingAnchor.constraint(equalTo: btn.trailingAnchor, constant: -1),
            badge.topAnchor.constraint(equalTo: btn.topAnchor, constant: 1),
            badge.widthAnchor.constraint(equalToConstant: 10),
            badge.heightAnchor.constraint(equalToConstant: 10)
        ])
        return (btn, badge)
    }

    private func relayout() {
        primaryContainer.layoutSubtreeIfNeeded()
        let primarySize = primaryContainer.subviews.first?.fittingSize ?? CGSize(width: 340, height: 38)
        primaryContainer.frame = NSRect(origin: .zero, size: primarySize)

        if showsStyleStrip {
            styleContainer.layoutSubtreeIfNeeded()
            let styleSize = styleContainer.subviews.first?.fittingSize ?? CGSize(width: 280, height: 32)
            styleContainer.frame = NSRect(
                x: 0,
                y: primarySize.height + 6,
                width: styleSize.width,
                height: styleSize.height
            )
        }

        frame.size = preferredSize
    }

    private func makeIconButton(
        symbol: String,
        tooltip: String,
        tag: Int = 0,
        action: Selector
    ) -> NSButton {
        let btn = NSButton()
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)
        btn.imagePosition = .imageOnly
        btn.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 6
        btn.contentTintColor = NSColor(white: 0.92, alpha: 1)
        btn.setAccessibilityHelp(tooltip)
        toolControls.append(btn)
        btn.tag = tag
        btn.target = self
        btn.action = action
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 28),
            btn.heightAnchor.constraint(equalToConstant: 28)
        ])
        return btn
    }

    private func makeDivider() -> NSView {
        let div = NSView()
        div.wantsLayer = true
        div.layer?.backgroundColor = NSColor(white: 1, alpha: 0.18).cgColor
        div.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            div.widthAnchor.constraint(equalToConstant: 1),
            div.heightAnchor.constraint(equalToConstant: 18)
        ])
        return div
    }

    // MARK: - Actions

    @objc private func handleToolClick(_ sender: NSButton) {
        guard let clicked = sender.identifier.flatMap({ AnnotationToolKind(rawValue: $0.rawValue) }) else { return }
        callbacks.onSelectTool(clicked == activeTool ? .select : clicked)
    }

    @objc private func handleColorClick(_ sender: NSButton) {
        guard sender.tag >= 0, sender.tag < Self.presetColors.count else { return }
        callbacks.onSelectColor(Self.presetColors[sender.tag].0)
    }

    @objc private func handleCustomColorClick() {
        callbacks.onPickCustomColor()
    }

    @objc private func handleSizeClick(_ sender: NSButton) {
        if activeTool == .text {
            guard sender.tag >= 0, sender.tag < Self.fontPresets.count else { return }
            callbacks.onSelectFontSize(Self.fontPresets[sender.tag])
        } else {
            guard sender.tag >= 0, sender.tag < Self.strokePresets.count else { return }
            callbacks.onSelectStrokeWidth(Self.strokePresets[sender.tag])
        }
    }

    @objc private func handleToggleFill() { callbacks.onToggleFilled() }
    @objc private func handleToggleCornerRadius() { callbacks.onToggleCornerRadius() }

    @objc private func handleBackdropChange(_ sender: NSSegmentedControl) {
        switch sender.selectedSegment {
        case 0: callbacks.onSelectBackdrop(.none)
        case 1: callbacks.onSelectBackdrop(.shadow)
        case 2: callbacks.onSelectBackdrop(.pill)
        default: break
        }
    }

    @objc private func handleUndo() { callbacks.onUndo() }
    @objc private func handleRedo() { callbacks.onRedo() }
    @objc private func handleScrollCapture() { callbacks.onScrollCapture?() }
    @objc private func handlePin() { callbacks.onPin() }
    @objc private func handleOCR() { callbacks.onOCR?() }
    @objc private func handleTranslate() { callbacks.onTranslate?() }
    @objc private func handleCancel() { callbacks.onCancel() }
    @objc private func handleSave() { callbacks.onSave() }
    @objc private func handleCopy() { callbacks.onCopy() }
}
