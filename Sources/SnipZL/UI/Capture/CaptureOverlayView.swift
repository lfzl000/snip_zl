import AppKit
import Carbon
import SnipZLCore

/// IME-safe inline text editor for text annotations:
/// While composing CJK candidates (`hasMarkedText() == true`), Return and Escape belong strictly to the IME.
@MainActor
final class IMETextAnnotationView: NSTextView {
    var onCommit: (() -> Void)?
    var onCancelEdit: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        if hasMarkedText() {
            super.keyDown(with: event)
            return
        }

        // Cmd+Return commits the annotation cleanly
        if event.keyCode == UInt16(kVK_Return) && event.modifierFlags.contains(.command) {
            onCommit?()
            return
        }

        // Escape exits text editing without cancelling the entire screenshot
        if event.keyCode == UInt16(kVK_Escape) {
            onCancelEdit?()
            return
        }

        super.keyDown(with: event)
    }
}

/// Interactive full-screen capture canvas covering a single display.
/// Flipped (`isFlipped == true`) so coordinates match top-left CoreGraphics display space 1:1.
@MainActor
final class CaptureOverlayView: NSView, NSTextViewDelegate {
    /// Optional request to re-capture the selected window with native macOS rounded corners & drop shadow.
    struct WindowShadowExportContext {
        let windowID: CGWindowID
        let selectionRectPoints: CGRect
        let scaleFactor: CGFloat
        let annotations: [AnnotationItem]
    }

    struct Delegate {
        let onPointerOverDisplay: (CGDirectDisplayID) -> Void
        let onDidStartSelectionOnThisDisplay: (CGDirectDisplayID) -> Void
        let onSelectScrollMode: (Bool) -> Void
        let onStartScrollCapture: (DisplayCaptureSnapshot, CGRect) -> Void
        let onPinImage: (CGImage) -> Void
        let onOCRImage: (CGImage) -> Void
        let onTranslateImage: (CGImage) -> Void
        let onCopyImage: (CGImage, WindowShadowExportContext?) -> Void
        let onSaveImage: (CGImage, WindowShadowExportContext?, Bool) -> Void
        let onCopyColorString: (String) -> Void
        let onCancelSession: () -> Void
    }

    /// Optional instant-action mode when triggered directly from Scroll/OCR/Translate shortcuts.
    enum InstantAction {
        case none
        case manualScroll
        case quickOCR
        case quickTranslate
    }

    private enum SelectionResizeHandle: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }

    private enum DragMode {
        case none
        case pendingBoxOrWindowClick(start: CGPoint, hoveredWindow: WindowCandidate?)
        case drawingNewSelection(start: CGPoint)
        case movingSelection(startPoint: CGPoint, initialRect: CGRect)
        case resizingSelection(handle: SelectionResizeHandle, initialRect: CGRect)
        case drawingAnnotation(tool: AnnotationToolKind, start: CGPoint)
        case movingAnnotation(id: UUID, lastPoint: CGPoint)
        case resizingAnnotation(id: UUID, handle: AnnotationHandle)
    }

    let snapshot: DisplayCaptureSnapshot
    private let settings: AppSettings
    private let extensionManager: ExtensionManager
    private var instantAction: InstantAction
    private let isScrollResult: Bool
    private let delegate: Delegate

    private let annotationStore = AnnotationStore()
    private var toolbarView: CaptureToolbarView!
    private var captureModeControl: CaptureModeControl?
    private var isCaptureModeControlActive = false
    private weak var toolbarHost: NSView?
    private var activeTextEditor: IMETextAnnotationView?
    private var editingTextItemID: UUID?
    private var editingTextOrigin: CGPoint = .zero

    private var activeTool: AnnotationToolKind = .select
    private var activeColor: RGBA = .red
    private var activeStrokeWidth: CGFloat = 4.0
    private var activeFontSize: CGFloat = 24.0
    private var activeFilled: Bool = false
    private var activeCornerRadius: CGFloat = 0.0
    private var activeBackdrop: TextBackdropStyle = .shadow

    /// Current locked selection rectangle in display-local flipped coordinates (`nil` while hovering).
    private(set) var selectionRect: CGRect?
    private var selectedWindowCandidate: WindowCandidate?
    private var hoveredWindow: WindowCandidate?
    private var isOptionKeyPressed: Bool = false
    private var mouseLocation: CGPoint?
    private var isMouseInside: Bool = false
    private var dragMode: DragMode = .none
    private var draftAnnotation: AnnotationItem?
    private var currentSampledRGB: (r: UInt8, g: UInt8, b: UInt8) = (0, 0, 0)
    private var currentColorReadout: String = "#000000"
    private var trackingArea: NSTrackingArea?

    private var effectiveIncludeWindowShadow: Bool {
        settings.includeWindowShadow != isOptionKeyPressed
    }

    var isWaitingForSelection: Bool {
        guard selectionRect == nil, case .none = dragMode else { return false }
        return true
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(
        snapshot: DisplayCaptureSnapshot,
        settings: AppSettings,
        extensionManager: ExtensionManager,
        instantAction: InstantAction = .none,
        isScrollResult: Bool = false,
        delegate: Delegate
    ) {
        self.snapshot = snapshot
        self.settings = settings
        self.extensionManager = extensionManager
        self.instantAction = instantAction
        self.isScrollResult = isScrollResult
        self.delegate = delegate
        super.init(frame: CGRect(origin: .zero, size: snapshot.displayBoundsCG.size))
        wantsLayer = !isScrollResult
        loadPersistedStyle(for: .rectangle)
        setupToolbar()
        if isScrollResult {
            selectionRect = bounds
        } else if instantAction == .none || instantAction == .manualScroll {
            let control = CaptureModeControl(isScrolling: instantAction == .manualScroll) { [weak self] isScrolling in
                self?.delegate.onSelectScrollMode(isScrolling)
            }
            control.isHidden = true
            captureModeControl = control
            addSubview(control)
        }
    }

    override func layout() {
        super.layout()
        if let control = captureModeControl {
            control.frame.origin = CGPoint(
                x: bounds.midX - control.frame.width / 2,
                y: max(40, snapshot.screen.safeAreaInsets.top + 12)
            )
        }
    }

    func setScrollMode(_ enabled: Bool) {
        guard let captureModeControl else { return }
        instantAction = enabled ? .manualScroll : .none
        captureModeControl.setScrollMode(enabled)
    }

    func setCaptureModeControlActive(_ active: Bool) {
        isCaptureModeControlActive = active
        updateCaptureModeControlVisibility()
    }

    private func updateCaptureModeControlVisibility() {
        captureModeControl?.isHidden = !isCaptureModeControlActive || !isWaitingForSelection
    }

    func attachToolbar(to host: NSView) {
        toolbarView.removeFromSuperview()
        toolbarHost = host
        host.addSubview(toolbarView)
        refreshToolbar()
    }

    func layoutResultToolbar() {
        guard let host = toolbarHost else { return }
        let size = toolbarView.preferredSize
        toolbarView.frame = CGRect(x: max(8, host.bounds.midX - size.width / 2),
                                   y: host.bounds.maxY - size.height - 14,
                                   width: size.width, height: size.height)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    /// Syncs initial hover window and pixel loupe immediately when the overlay appears on the active screen.
    func initializeCursorStateIfInside() {
        guard let window else { return }
        let screenPoint = NSEvent.mouseLocation
        guard window.frame.contains(screenPoint) else { return }
        let winPt = window.convertPoint(fromScreen: screenPoint)
        let localPt = convert(winPt, from: nil)
        isMouseInside = true
        updateHover(at: localPt)
    }

    /// Clears selection on this display when the user starts selecting on another monitor.
    func clearSelectionForInactiveDisplay() {
        commitInlineTextEditorIfNeeded()
        selectionRect = nil
        selectedWindowCandidate = nil
        draftAnnotation = nil
        annotationStore.clear()
        activeTool = .select
        refreshToolbar()
        needsDisplay = true
    }

    func teardown() {
        commitInlineTextEditorIfNeeded()
        closeCustomColorPanelIfOwned()
        activeTextEditor?.removeFromSuperview()
        activeTextEditor = nil
        annotationStore.clear()
        draftAnnotation = nil
        if let existing = trackingArea {
            removeTrackingArea(existing)
            trackingArea = nil
        }
        snapshot.releaseImage()
    }

    // MARK: - Toolbar Setup

    private func setupToolbar() {
        toolbarView = CaptureToolbarView(
            callbacks: CaptureToolbarView.Callbacks(
                onSelectTool: { [weak self] tool in
                    self?.selectTool(tool)
                },
                onSelectColor: { [weak self] color in
                    self?.applyColor(color)
                },
                onPickCustomColor: { [weak self] in
                    self?.openCustomColorPanel()
                },
                onSelectStrokeWidth: { [weak self] width in
                    self?.applyStrokeWidth(width)
                },
                onSelectFontSize: { [weak self] size in
                    self?.applyFontSize(size)
                },
                onToggleFilled: { [weak self] in
                    self?.toggleFilled()
                },
                onToggleCornerRadius: { [weak self] in
                    self?.toggleCornerRadius()
                },
                onSelectBackdrop: { [weak self] backdrop in
                    self?.applyBackdrop(backdrop)
                },
                onUndo: { [weak self] in
                    self?.performUndo()
                },
                onRedo: { [weak self] in
                    self?.performRedo()
                },
                onScrollCapture: isScrollResult ? nil : { [weak self] in
                    self?.triggerScrollCapture()
                },
                onOCR: { [weak self] in
                    self?.exportForOCR()
                },
                onTranslate: { [weak self] in
                    self?.exportForTranslate()
                },
                onPin: { [weak self] in
                    guard let self else { return }
                    self.commitInlineTextEditorIfNeeded()
                    if let image = self.renderFinalImage() { self.delegate.onPinImage(image) }
                },
                onCancel: { [weak self] in
                    self?.delegate.onCancelSession()
                },
                onSave: { [weak self] in
                    self?.exportAndSave(showSavePanel: false)
                },
                onCopy: { [weak self] in
                    self?.exportAndCopy()
                }
            )
        )
        toolbarView.updateExtensionBadges(
            ocrInstalled: extensionManager.isInstalled(.ocr),
            ocrEnabled: settings.isExtensionEnabled(.ocr),
            translateInstalled: extensionManager.isInstalled(.translate),
            translateEnabled: settings.isExtensionEnabled(.translate)
        )
        toolbarView.isHidden = true
        addSubview(toolbarView)
    }

    private func refreshToolbar() {
        updateCaptureModeControlVisibility()
        guard let sel = selectionRect else {
            toolbarView.isHidden = true
            return
        }

        let selectedKind = annotationStore.selectedItem?.tool

        toolbarView.updateExtensionBadges(
            ocrInstalled: extensionManager.isInstalled(.ocr),
            ocrEnabled: settings.isExtensionEnabled(.ocr),
            translateInstalled: extensionManager.isInstalled(.translate),
            translateEnabled: settings.isExtensionEnabled(.translate)
        )
        toolbarView.updateState(
            tool: activeTool,
            selectedAnnotationKind: selectedKind,
            hasSelectedAnnotation: annotationStore.selectedID != nil,
            color: activeColor,
            strokeWidth: activeStrokeWidth,
            fontSize: activeFontSize,
            filled: activeFilled,
            cornerRadius: activeCornerRadius,
            backdrop: activeBackdrop,
            canUndo: annotationStore.canUndo,
            canRedo: annotationStore.canRedo
        )

        if toolbarHost != nil {
            layoutResultToolbar()
            toolbarView.isHidden = false
            return
        }

        let size = toolbarView.preferredSize
        let margin: CGFloat = 10
        var originX = sel.maxX - size.width
        originX = max(margin, min(originX, bounds.width - size.width - margin))

        var originY = sel.maxY + 8
        if originY + size.height + margin > bounds.height {
            // Try placing above selection
            let aboveY = sel.minY - size.height - 8
            if aboveY >= margin {
                originY = aboveY
            } else {
                // Full-screen selection: place cleanly inside bottom margin
                originY = bounds.height - size.height - 16
            }
        }

        toolbarView.frame = CGRect(x: originX, y: originY, width: size.width, height: size.height)
        toolbarView.isHidden = false
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext,
              let image = snapshot.image else {
            return
        }

        // 1. Frozen full-screen Retina snapshot (flipped right-side up in our flipped NSView)
        drawCGImageRightSideUp(image, in: bounds, context: ctx)

        // 2. Determine highlighted region (locked selection > hovered window > full screen)
        let activeHighlightRect: CGRect? = selectionRect
            ?? (isMouseInside ? (hoveredWindow?.frame ?? bounds) : nil)

        // 3. Dim surrounding area with even-odd cutout
        ctx.saveGState()
        ctx.setFillColor(NSColor(white: 0, alpha: 0.38).cgColor)
        let maskPath = CGMutablePath()
        maskPath.addRect(bounds)
        if let cutout = activeHighlightRect {
            maskPath.addRect(cutout)
        }
        ctx.addPath(maskPath)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        // 4. Draw border, handles, badges, and annotations
        if let sel = selectionRect {
            // Clip annotations neatly to selection box during live preview
            ctx.saveGState()
            ctx.clip(to: sel)
            AnnotationRenderer.draw(
                annotations: annotationStore.items,
                in: ctx,
                selectedID: annotationStore.selectedID,
                drawSelectionHandles: activeTextEditor == nil,
                sourceImage: image, sourceSize: bounds.size
            )
            if let draft = draftAnnotation {
                AnnotationRenderer.draw(item: draft, in: ctx, sourceImage: image, sourceSize: bounds.size)
            }
            ctx.restoreGState()

            if !isScrollResult { drawSelectionChrome(sel, in: ctx) }
        } else if isMouseInside, let hoverRect = activeHighlightRect {
            drawHoverWindowChrome(hoverRect, window: hoveredWindow, in: ctx)
        }

        // 5. Pixel magnifier loupe during hovering or region box sizing
        if settings.showLoupe, let pt = mouseLocation, shouldShowLoupe {
            drawLoupe(around: pt, sourceImage: image, in: ctx)
        }
    }

    private var shouldShowLoupe: Bool {
        if selectionRect == nil {
            return isMouseInside
        }
        switch dragMode {
        case .drawingNewSelection, .resizingSelection:
            return true
        default:
            return false
        }
    }

    private func drawCGImageRightSideUp(_ image: CGImage, in rect: CGRect, context: CGContext) {
        context.saveGState()
        context.translateBy(x: 0, y: rect.minY + rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: rect)
        context.restoreGState()
    }

    private func drawHoverWindowChrome(_ rect: CGRect, window: WindowCandidate?, in ctx: CGContext) {
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.systemBlue.withAlphaComponent(0.95).cgColor)
        ctx.setLineWidth(2.5)
        ctx.stroke(rect.insetBy(dx: 1.25, dy: 1.25))
        ctx.restoreGState()

        let dimText = formattedDimensions(for: rect)
        let label: String
        if let window {
            let name = window.ownerName.isEmpty ? "窗口" : window.ownerName
            let shadowHint = effectiveIncludeWindowShadow ? "含阴影" : "无阴影"
            label = "\(name) · \(dimText) · \(shadowHint)(⌥切换)  (单击选中窗口 / 拖拽自由框选)"
        } else {
            label = "全屏 · \(dimText)  (单击选中全屏 / 拖拽自由框选)"
        }
        drawPillBadge(text: label, anchorRect: rect, in: ctx)
    }

    private func drawSelectionChrome(_ rect: CGRect, in ctx: CGContext) {
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.systemBlue.cgColor)
        ctx.setLineWidth(1.5)
        ctx.stroke(rect)

        // 8 circular resize handles
        let r: CGFloat = 4.0
        for handle in SelectionResizeHandle.allCases {
            let pt = point(for: handle, in: rect)
            let circle = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: circle)
            ctx.setStrokeColor(NSColor.systemBlue.cgColor)
            ctx.setLineWidth(1.5)
            ctx.strokeEllipse(in: circle)
        }
        ctx.restoreGState()

        var badgeText = formattedDimensions(for: rect)
        if selectedWindowCandidate != nil {
            let shadowHint = effectiveIncludeWindowShadow ? "含阴影" : "无阴影"
            badgeText += " · \(shadowHint)(⌥切换)"
        }
        drawPillBadge(text: badgeText, anchorRect: rect, in: ctx)
    }

    private func drawPillBadge(text: String, anchorRect: CGRect, in ctx: CGContext) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let textSize = attrStr.size()
        let pillW = textSize.width + 14
        let pillH = textSize.height + 6

        var x = anchorRect.minX
        var y = anchorRect.minY - pillH - 6
        if y < 6 { y = anchorRect.minY + 8 }
        x = max(6, min(x, bounds.width - pillW - 6))

        let pillRect = CGRect(x: x, y: y, width: pillW, height: pillH)
        ctx.saveGState()
        ctx.setFillColor(NSColor(white: 0.08, alpha: 0.82).cgColor)
        let path = CGPath(roundedRect: pillRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()

        attrStr.draw(at: CGPoint(x: pillRect.minX + 7, y: pillRect.minY + 3))
    }

    private func drawLoupe(around point: CGPoint, sourceImage: CGImage, in ctx: CGContext) {
        let loupeW: CGFloat = 148
        let previewH: CGFloat = 100
        let footerH: CGFloat = 46
        let totalH = previewH + footerH

        var lx = point.x + 20
        var ly = point.y + 20
        if lx + loupeW + 8 > bounds.width { lx = point.x - loupeW - 20 }
        if ly + totalH + 8 > bounds.height { ly = point.y - totalH - 20 }
        lx = max(8, lx)
        ly = max(8, ly)

        let cardRect = CGRect(x: lx, y: ly, width: loupeW, height: totalH)
        let previewRect = CGRect(x: lx, y: ly, width: loupeW, height: previewH)
        let footerRect = CGRect(x: lx, y: ly + previewH, width: loupeW, height: footerH)

        let scaleX = CGFloat(sourceImage.width) / bounds.width
        let scaleY = CGFloat(sourceImage.height) / bounds.height
        let px = max(0, min(sourceImage.width - 1, Int((point.x * scaleX).rounded())))
        let py = max(0, min(sourceImage.height - 1, Int((point.y * scaleY).rounded())))

        let halfSpan = 12
        let cropX = max(0, min(sourceImage.width - 25, px - halfSpan))
        let cropY = max(0, min(sourceImage.height - 25, py - halfSpan))
        let patchRect = CGRect(x: cropX, y: cropY, width: min(25, sourceImage.width), height: min(25, sourceImage.height))

        let sampledRGB = samplePixelRGB(from: sourceImage, x: px, y: py)
        currentSampledRGB = sampledRGB
        currentColorReadout = formattedColorReadout(sampledRGB)

        ctx.saveGState()
        let clipPath = CGPath(roundedRect: cardRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.addPath(clipPath)
        ctx.clip()

        ctx.setFillColor(NSColor(white: 0.1, alpha: 0.92).cgColor)
        ctx.fill(cardRect)

        if let patchImage = sourceImage.cropping(to: patchRect) {
            ctx.interpolationQuality = .none
            drawCGImageRightSideUp(patchImage, in: previewRect, context: ctx)
            ctx.interpolationQuality = .default
        }

        // Crosshair at loupe center
        let midX = previewRect.midX
        let midY = previewRect.midY
        ctx.setStrokeColor(NSColor.systemBlue.withAlphaComponent(0.7).cgColor)
        ctx.setLineWidth(1)
        ctx.move(to: CGPoint(x: previewRect.minX, y: midY))
        ctx.addLine(to: CGPoint(x: previewRect.maxX, y: midY))
        ctx.move(to: CGPoint(x: midX, y: previewRect.minY))
        ctx.addLine(to: CGPoint(x: midX, y: previewRect.maxY))
        ctx.strokePath()

        ctx.setStrokeColor(NSColor.white.cgColor)
        ctx.stroke(CGRect(x: midX - 3, y: midY - 3, width: 6, height: 6))

        // Footer info
        ctx.setFillColor(NSColor(white: 0.08, alpha: 0.94).cgColor)
        ctx.fill(footerRect)

        let swatchRect = CGRect(x: footerRect.minX + 8, y: footerRect.minY + 17, width: 12, height: 12)
        ctx.setFillColor(NSColor(
            srgbRed: CGFloat(sampledRGB.r) / 255.0,
            green: CGFloat(sampledRGB.g) / 255.0,
            blue: CGFloat(sampledRGB.b) / 255.0,
            alpha: 1
        ).cgColor)
        ctx.fill(swatchRect)
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.5).cgColor)
        ctx.stroke(swatchRect)

        let line1: String
        if let sel = selectionRect {
            line1 = "(\(Int(point.x)),\(Int(point.y))) \(formattedDimensions(for: sel))"
        } else {
            line1 = "(\(Int(point.x)), \(Int(point.y)))  Tab切格式"
        }
        let coordText = "\(line1)\n\(currentColorReadout)\n按 C 复制色值"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 9.0, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        NSAttributedString(string: coordText, attributes: attrs)
            .draw(at: CGPoint(x: swatchRect.maxX + 6, y: footerRect.minY + 3))

        ctx.restoreGState()

        ctx.saveGState()
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.25).cgColor)
        ctx.setLineWidth(1)
        ctx.addPath(clipPath)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func formattedColorReadout(_ rgb: (r: UInt8, g: UInt8, b: UInt8)) -> String {
        switch settings.loupeColorFormat {
        case .hex:
            return String(format: "#%02X%02X%02X", rgb.r, rgb.g, rgb.b)
        case .rgb:
            return "RGB(\(rgb.r),\(rgb.g),\(rgb.b))"
        }
    }

    private func samplePixelRGB(from image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        guard let onePx = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
            return (0, 0, 0)
        }
        var pixel: [UInt8] = [0, 0, 0, 0]
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        guard let ctx = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return (0, 0, 0)
        }
        ctx.draw(onePx, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (pixel[0], pixel[1], pixel[2])
    }

    private func formattedDimensions(for rect: CGRect) -> String {
        let std = rect.standardized
        switch settings.dimensionUnit {
        case .points:
            return "\(Int(std.width.rounded())) × \(Int(std.height.rounded())) pt"
        case .pixels:
            let w = Int((std.width * snapshot.scaleFactor).rounded())
            let h = Int((std.height * snapshot.scaleFactor).rounded())
            return "\(w) × \(h) px"
        }
    }

    // MARK: - Mouse Events

    override func mouseEntered(with event: NSEvent) {
        isMouseInside = true
        window?.makeKey()
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        updateHover(at: pt)
    }

    override func mouseExited(with event: NSEvent) {
        isMouseInside = false
        if selectionRect == nil {
            hoveredWindow = nil
            mouseLocation = nil
            needsDisplay = true
        }
    }

    override func mouseMoved(with event: NSEvent) {
        isMouseInside = true
        let pt = convert(event.locationInWindow, from: nil)
        updateHover(at: pt)
    }

    private func updateHover(at pt: CGPoint) {
        mouseLocation = pt
        if captureModeControl != nil, isWaitingForSelection {
            delegate.onPointerOverDisplay(snapshot.displayID)
        }
        if let control = captureModeControl, !control.isHidden, control.frame.contains(pt) {
            NSCursor.arrow.set()
            return
        }
        if selectionRect == nil {
            hoveredWindow = snapshot.localWindows.first(where: { $0.frame.contains(pt) })
            NSCursor.crosshair.set()
            needsDisplay = true
        } else {
            updateCursorForSelection(at: pt)
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        mouseLocation = pt

        // Let toolbar subview handle its own clicks
        if toolbarHost == nil, !toolbarView.isHidden, toolbarView.frame.contains(pt) { return }

        // If inline text editor is active and click is outside it, commit text first
        if let editor = activeTextEditor {
            if !editor.frame.contains(pt) {
                commitInlineTextEditorIfNeeded()
                window?.makeFirstResponder(self)
            } else {
                return
            }
        }

        // Case 1: No selection yet -> click selects hovered window/display, drag creates freehand box
        guard let sel = selectionRect else {
            delegate.onDidStartSelectionOnThisDisplay(snapshot.displayID)
            dragMode = .pendingBoxOrWindowClick(start: pt, hoveredWindow: hoveredWindow)
            updateCaptureModeControlVisibility()
            return
        }

        // Case 2: Double-click inside selection -> edit text annotation OR quick-copy & exit
        if event.clickCount == 2 {
            if let hit = annotationStore.hitTestItem(at: pt),
               case .text(let origin, let content, let fontSize, let backdrop) = hit.geometry {
                activeColor = hit.color
                activeFontSize = fontSize
                activeBackdrop = backdrop
                beginInlineTextEditing(at: origin, existingID: hit.id, initialText: content)
                return
            }
            if activeTool == .select && sel.contains(pt) {
                exportAndCopy()
                return
            }
        }

        // Case 3: Hit-test handles of currently selected annotation
        if let selectedID = annotationStore.selectedID,
           let handle = annotationStore.hitTestSelectedHandle(at: pt) {
            annotationStore.pushUndoSnapshot()
            dragMode = .resizingAnnotation(id: selectedID, handle: handle)
            return
        }

        // Case 4: Active text tool -> open inline IME text box
        if activeTool == .text && sel.contains(pt) {
            if let hit = annotationStore.hitTestItem(at: pt),
               case .text(let origin, let content, let fontSize, let backdrop) = hit.geometry {
                activeColor = hit.color
                activeFontSize = fontSize
                activeBackdrop = backdrop
                beginInlineTextEditing(at: origin, existingID: hit.id, initialText: content)
            } else {
                beginInlineTextEditing(at: pt, existingID: nil, initialText: "")
            }
            return
        }

        if activeTool == .step && sel.contains(pt) {
            annotationStore.selectedID = nil
            annotationStore.add(AnnotationItem(
                geometry: .step(center: pt, number: annotationStore.nextStepNumber),
                color: activeColor, lineWidth: activeStrokeWidth
            ))
            refreshToolbar()
            needsDisplay = true
            return
        }

        // Case 5: Active shape/line/arrow drawing tool
        if activeTool != .select && sel.contains(pt) {
            annotationStore.selectedID = nil
            dragMode = .drawingAnnotation(tool: activeTool, start: pt)
            refreshToolbar()
            needsDisplay = true
            return
        }

        // Case 6: Check selection box resize handles
        if !isScrollResult, let resizeHandle = hitTestSelectionHandle(at: pt, in: sel) {
            selectedWindowCandidate = nil
            toolbarView.isHidden = true
            dragMode = .resizingSelection(handle: resizeHandle, initialRect: sel)
            return
        }

        // Case 7: Hit-test existing vector annotations for secondary editing/dragging
        if let hit = annotationStore.hitTestItem(at: pt) {
            annotationStore.selectedID = hit.id
            syncStyleFromSelectedAnnotation(hit)
            annotationStore.pushUndoSnapshot()
            dragMode = .movingAnnotation(id: hit.id, lastPoint: pt)
            refreshToolbar()
            needsDisplay = true
            return
        }

        // Case 8: Drag inside selection moves the entire selection rectangle
        if !isScrollResult, sel.contains(pt) {
            selectedWindowCandidate = nil
            annotationStore.selectedID = nil
            toolbarView.isHidden = true
            dragMode = .movingSelection(startPoint: pt, initialRect: sel)
            needsDisplay = true
            return
        }

        // Case 9: Clicking outside selection clears selected annotation
        annotationStore.selectedID = nil
        refreshToolbar()
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = clampToBounds(convert(event.locationInWindow, from: nil))
        mouseLocation = pt
        let shiftHeld = event.modifierFlags.contains(.shift)

        switch dragMode {
        case .none:
            break

        case .pendingBoxOrWindowClick(let start, _):
            if hypot(pt.x - start.x, pt.y - start.y) > 4 {
                selectedWindowCandidate = nil
                dragMode = .drawingNewSelection(start: start)
                selectionRect = makeSelectionRect(from: start, to: pt, lockSquare: shiftHeld)
                toolbarView.isHidden = true
                needsDisplay = true
            }

        case .drawingNewSelection(let start):
            selectionRect = makeSelectionRect(from: start, to: pt, lockSquare: shiftHeld)
            needsDisplay = true

        case .movingSelection(let startPoint, let initialRect):
            let dx = pt.x - startPoint.x
            let dy = pt.y - startPoint.y
            var moved = initialRect.offsetBy(dx: dx, dy: dy)
            moved.origin.x = max(0, min(moved.origin.x, bounds.width - moved.width))
            moved.origin.y = max(0, min(moved.origin.y, bounds.height - moved.height))
            selectionRect = moved
            needsDisplay = true

        case .resizingSelection(let handle, let initialRect):
            selectionRect = resizedSelection(initialRect, handle: handle, to: pt, lockSquare: shiftHeld)
            needsDisplay = true

        case .drawingAnnotation(let tool, let start):
            draftAnnotation = buildDraftAnnotation(tool: tool, start: start, current: pt, shiftHeld: shiftHeld)
            needsDisplay = true

        case .movingAnnotation(let id, let lastPoint):
            annotationStore.translateItem(id: id, dx: pt.x - lastPoint.x, dy: pt.y - lastPoint.y)
            dragMode = .movingAnnotation(id: id, lastPoint: pt)
            needsDisplay = true

        case .resizingAnnotation(let id, let handle):
            annotationStore.moveHandle(handle, of: id, to: pt)
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            dragMode = .none
            refreshToolbar()
            needsDisplay = true
        }

        switch dragMode {
        case .pendingBoxOrWindowClick(_, let windowCandidate):
            selectedWindowCandidate = windowCandidate
            selectionRect = windowCandidate?.frame ?? bounds
            performInstantActionIfNeeded()

        case .drawingNewSelection:
            selectedWindowCandidate = nil
            if let sel = selectionRect, sel.width < 6 || sel.height < 6 {
                selectionRect = nil
            } else {
                performInstantActionIfNeeded()
            }

        case .drawingAnnotation:
            if let draft = draftAnnotation {
                if isAnnotationMeaningful(draft) {
                    annotationStore.add(draft, select: false)
                }
                draftAnnotation = nil
            }

        default:
            break
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        guard settings.rightClickCancelsCapture else { return }
        if activeTextEditor != nil {
            commitInlineTextEditorIfNeeded()
            return
        }
        if selectionRect != nil, !isScrollResult {
            clearSelectionForInactiveDisplay()
            delegate.onPointerOverDisplay(snapshot.displayID)
        } else {
            delegate.onCancelSession()
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if isScrollResult {
            enclosingScrollView?.scrollWheel(with: event)
            return
        }
        guard selectionRect != nil, activeTool != .select, activeTextEditor == nil else {
            return
        }
        let delta: CGFloat = event.scrollingDeltaY > 0 ? 1 : (event.scrollingDeltaY < 0 ? -1 : 0)
        guard delta != 0 else { return }

        if activeTool == .text {
            applyFontSize(max(12, min(72, activeFontSize + delta * 2)))
        } else {
            applyStrokeWidth(max(1, min(16, activeStrokeWidth + delta)))
        }
    }

    // MARK: - Keyboard Handling

    override func flagsChanged(with event: NSEvent) {
        let optionNow = event.modifierFlags.contains(.option)
        if optionNow != isOptionKeyPressed {
            isOptionKeyPressed = optionNow
            needsDisplay = true
        }
    }

    override func keyDown(with event: NSEvent) {
        if activeTextEditor != nil {
            return
        }

        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])

        // Escape cancels active capture session cleanly
        if event.keyCode == UInt16(kVK_Escape) {
            delegate.onCancelSession()
            return
        }

        // Toggle HEX / RGB loupe color format with Tab
        if event.keyCode == UInt16(kVK_Tab), mods.isEmpty, shouldShowLoupe {
            settings.loupeColorFormat = (settings.loupeColorFormat == .hex) ? .rgb : .hex
            currentColorReadout = formattedColorReadout(currentSampledRGB)
            needsDisplay = true
            return
        }

        // Copy color string (HEX or RGB) with 'C' while hovering before selection
        if selectionRect == nil, mods.isEmpty, event.charactersIgnoringModifiers?.lowercased() == "c" {
            delegate.onCopyColorString(currentColorReadout)
            return
        }

        guard selectionRect != nil else { return }

        // Cmd+Z / Cmd+Shift+Z -> Undo / Redo
        if mods == .command && event.charactersIgnoringModifiers?.lowercased() == "z" {
            performUndo()
            return
        }
        if mods == [.command, .shift] && event.charactersIgnoringModifiers?.lowercased() == "z" {
            performRedo()
            return
        }

        // Cmd+C or Enter -> Copy & exit
        if (mods == .command && event.charactersIgnoringModifiers?.lowercased() == "c")
            || (mods.isEmpty && (event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter))) {
            exportAndCopy()
            return
        }

        // Cmd+S / Cmd+Shift+S -> Save / Save As
        if mods == .command && event.charactersIgnoringModifiers?.lowercased() == "s" {
            exportAndSave(showSavePanel: false)
            return
        }
        if mods == [.command, .shift] && event.charactersIgnoringModifiers?.lowercased() == "s" {
            exportAndSave(showSavePanel: true)
            return
        }

        // Delete / Backspace -> Delete selected annotation
        if event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete) {
            if annotationStore.deleteSelected() {
                refreshToolbar()
                needsDisplay = true
            }
            return
        }

        // Arrow keys -> Nudge (1pt / Shift 10pt) or Resize (Option 1pt) selection
        if !isScrollResult, handleArrowKeyNudge(event: event, mods: mods) {
            return
        }

        // Single-key tool shortcuts (1–5 / R, O, L, A, T)
        if mods.isEmpty, let ch = event.charactersIgnoringModifiers?.lowercased() {
            switch ch {
            case "1", "r": selectTool(.rectangle)
            case "2", "o": selectTool(.ellipse)
            case "3", "l": selectTool(.line)
            case "4", "a": selectTool(.arrow)
            case "5", "t": selectTool(.text)
            case "6": selectTool(.mosaic)
            case "7": selectTool(.blur)
            case "8": selectTool(.pen)
            case "9": selectTool(.highlighter)
            case "0": selectTool(.step)
            default: break
            }
        }
    }

    private func handleArrowKeyNudge(event: NSEvent, mods: NSEvent.ModifierFlags) -> Bool {
        guard var sel = selectionRect else { return false }
        let step: CGFloat = mods.contains(.shift) ? 10 : 1
        let resizeMode = mods.contains(.option)

        switch Int(event.keyCode) {
        case kVK_LeftArrow:
            if resizeMode { sel.size.width = max(10, sel.width - step) }
            else { sel.origin.x = max(0, sel.origin.x - step) }
        case kVK_RightArrow:
            if resizeMode { sel.size.width = min(bounds.width - sel.origin.x, sel.width + step) }
            else { sel.origin.x = min(bounds.width - sel.width, sel.origin.x + step) }
        case kVK_UpArrow:
            if resizeMode { sel.size.height = max(10, sel.height - step) }
            else { sel.origin.y = max(0, sel.origin.y - step) }
        case kVK_DownArrow:
            if resizeMode { sel.size.height = min(bounds.height - sel.origin.y, sel.height + step) }
            else { sel.origin.y = min(bounds.height - sel.height, sel.origin.y + step) }
        default:
            return false
        }

        selectedWindowCandidate = nil
        selectionRect = sel
        refreshToolbar()
        needsDisplay = true
        return true
    }

    // MARK: - Inline IME Text Annotation Editor

    private func beginInlineTextEditing(at origin: CGPoint, existingID: UUID?, initialText: String) {
        commitInlineTextEditorIfNeeded()

        editingTextItemID = existingID
        editingTextOrigin = origin

        let editor = IMETextAnnotationView(
            frame: CGRect(x: origin.x, y: origin.y, width: 180, height: activeFontSize + 14)
        )
        editor.string = initialText
        editor.font = NSFont(name: "PingFangSC-Medium", size: activeFontSize)
            ?? NSFont.systemFont(ofSize: activeFontSize, weight: .medium)
        editor.textColor = NSColor(
            srgbRed: activeColor.red,
            green: activeColor.green,
            blue: activeColor.blue,
            alpha: activeColor.alpha
        )
        editor.insertionPointColor = editor.textColor ?? .white
        editor.drawsBackground = true
        editor.backgroundColor = (activeBackdrop == .pill)
            ? NSColor(white: 0.08, alpha: 0.80)
            : NSColor(white: 0.08, alpha: 0.28)
        editor.wantsLayer = true
        editor.layer?.cornerRadius = 5
        editor.layer?.borderColor = NSColor.controlAccentColor.cgColor
        editor.layer?.borderWidth = 1.2
        editor.textContainerInset = NSSize(width: 4, height: 4)
        editor.isRichText = false
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.delegate = self

        editor.onCommit = { [weak self] in
            self?.commitInlineTextEditorIfNeeded()
        }
        editor.onCancelEdit = { [weak self] in
            self?.commitInlineTextEditorIfNeeded()
        }

        if let existingID {
            // Hide the original item visually while editing by temporarily selecting it
            annotationStore.updateItem(id: existingID) { item in
                item.geometry = .text(origin: origin, content: "", fontSize: activeFontSize, backdrop: activeBackdrop)
            }
        }

        addSubview(editor)
        activeTextEditor = editor
        resizeInlineTextEditor(editor)
        window?.makeFirstResponder(editor)
        needsDisplay = true
    }

    func textDidChange(_ notification: Notification) {
        if let editor = activeTextEditor {
            resizeInlineTextEditor(editor)
        }
    }

    private func resizeInlineTextEditor(_ editor: NSTextView) {
        let measured = AnnotationRenderer.measureText(
            editor.string.isEmpty ? "输入文字" : editor.string,
            fontSize: activeFontSize
        )
        let maxW = max(120, bounds.width - editingTextOrigin.x - 16)
        let w = min(maxW, max(120, measured.width + 28))
        let h = max(activeFontSize + 14, measured.height + 14)
        editor.frame = CGRect(x: editingTextOrigin.x, y: editingTextOrigin.y, width: w, height: h)
    }

    private func commitInlineTextEditorIfNeeded() {
        guard let editor = activeTextEditor else { return }
        let trimmed = editor.string.trimmingCharacters(in: .whitespacesAndNewlines)

        editor.removeFromSuperview()
        activeTextEditor = nil

        if let existingID = editingTextItemID {
            if trimmed.isEmpty {
                annotationStore.selectedID = existingID
                _ = annotationStore.deleteSelected()
            } else {
                annotationStore.updateItem(id: existingID, recordUndo: true) { item in
                    item.color = activeColor
                    item.geometry = .text(
                        origin: editingTextOrigin,
                        content: trimmed,
                        fontSize: activeFontSize,
                        backdrop: activeBackdrop
                    )
                }
            }
        } else if !trimmed.isEmpty {
            let item = AnnotationItem(
                geometry: .text(
                    origin: editingTextOrigin,
                    content: trimmed,
                    fontSize: activeFontSize,
                    backdrop: activeBackdrop
                ),
                color: activeColor,
                lineWidth: activeStrokeWidth
            )
            annotationStore.add(item)
        }

        editingTextItemID = nil
        window?.makeFirstResponder(self)
        refreshToolbar()
        needsDisplay = true
    }

    // MARK: - Tool & Style Updates

    private func loadPersistedStyle(for tool: AnnotationToolKind) {
        let preset = settings.style(for: tool)
        activeColor = preset.color
        activeStrokeWidth = preset.lineWidth
        activeFontSize = preset.fontSize
        activeFilled = preset.filled
        activeCornerRadius = preset.cornerRadius
        activeBackdrop = preset.backdrop
    }

    private func persistCurrentStyleForActiveTool() {
        guard activeTool != .select else { return }
        settings.updateStyle(for: activeTool) { preset in
            preset.color = activeColor
            preset.lineWidth = activeStrokeWidth
            preset.fontSize = activeFontSize
            preset.filled = activeFilled
            preset.cornerRadius = activeCornerRadius
            preset.backdrop = activeBackdrop
        }
    }

    private func selectTool(_ tool: AnnotationToolKind) {
        commitInlineTextEditorIfNeeded()
        activeTool = tool
        if tool != .select {
            annotationStore.selectedID = nil
            loadPersistedStyle(for: tool)
        }
        refreshToolbar()
        needsDisplay = true
    }

    private func openCustomColorPanel() {
        let panel = NSColorPanel.shared
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 2)
        panel.showsAlpha = false
        panel.color = NSColor(
            srgbRed: activeColor.red,
            green: activeColor.green,
            blue: activeColor.blue,
            alpha: activeColor.alpha
        )
        panel.setTarget(self)
        panel.setAction(#selector(handleCustomColorPanelChange(_:)))
        panel.orderFront(nil)
    }

    private func closeCustomColorPanelIfOwned() {
        let panel = NSColorPanel.shared
        if panel.isVisible {
            panel.setTarget(nil)
            panel.setAction(nil)
            panel.orderOut(nil)
        }
    }

    @objc private func handleCustomColorPanelChange(_ sender: NSColorPanel) {
        guard let rgb = sender.color.usingColorSpace(.sRGB) else { return }
        let rgba = RGBA(
            red: Double(rgb.redComponent),
            green: Double(rgb.greenComponent),
            blue: Double(rgb.blueComponent),
            alpha: 1.0
        )
        applyColor(rgba)
    }

    private func applyColor(_ color: RGBA) {
        activeColor = color
        persistCurrentStyleForActiveTool()
        if let editor = activeTextEditor {
            editor.textColor = NSColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: color.alpha)
            editor.insertionPointColor = editor.textColor ?? .white
        }
        if let selectedID = annotationStore.selectedID {
            annotationStore.updateItem(id: selectedID, recordUndo: true) { $0.color = color }
        }
        refreshToolbar()
        needsDisplay = true
    }

    private func applyStrokeWidth(_ width: CGFloat) {
        activeStrokeWidth = width
        persistCurrentStyleForActiveTool()
        if let selectedID = annotationStore.selectedID {
            annotationStore.updateItem(id: selectedID, recordUndo: true) { $0.lineWidth = width }
        }
        refreshToolbar()
        needsDisplay = true
    }

    private func applyFontSize(_ size: CGFloat) {
        activeFontSize = size
        persistCurrentStyleForActiveTool()
        if let editor = activeTextEditor {
            editor.font = NSFont(name: "PingFangSC-Medium", size: size) ?? NSFont.systemFont(ofSize: size, weight: .medium)
            resizeInlineTextEditor(editor)
        }
        if let selectedID = annotationStore.selectedID {
            annotationStore.updateItem(id: selectedID, recordUndo: true) { item in
                if case .text(let origin, let content, _, let backdrop) = item.geometry {
                    item.geometry = .text(origin: origin, content: content, fontSize: size, backdrop: backdrop)
                }
            }
        }
        refreshToolbar()
        needsDisplay = true
    }

    private func toggleFilled() {
        activeFilled.toggle()
        persistCurrentStyleForActiveTool()
        if let selectedID = annotationStore.selectedID {
            annotationStore.updateItem(id: selectedID, recordUndo: true) { item in
                switch item.geometry {
                case .rectangle(let r, let cr, _):
                    item.geometry = .rectangle(rect: r, cornerRadius: cr, filled: activeFilled)
                case .ellipse(let r, _):
                    item.geometry = .ellipse(rect: r, filled: activeFilled)
                default:
                    break
                }
            }
        }
        refreshToolbar()
        needsDisplay = true
    }

    private func toggleCornerRadius() {
        activeCornerRadius = (activeCornerRadius > 0.5) ? 0.0 : 8.0
        persistCurrentStyleForActiveTool()
        if let selectedID = annotationStore.selectedID {
            annotationStore.updateItem(id: selectedID, recordUndo: true) { item in
                if case .rectangle(let r, _, let filled) = item.geometry {
                    item.geometry = .rectangle(rect: r, cornerRadius: activeCornerRadius, filled: filled)
                }
            }
        }
        refreshToolbar()
        needsDisplay = true
    }

    private func applyBackdrop(_ backdrop: TextBackdropStyle) {
        activeBackdrop = backdrop
        persistCurrentStyleForActiveTool()
        if let editor = activeTextEditor {
            editor.backgroundColor = (backdrop == .pill)
                ? NSColor(white: 0.08, alpha: 0.80)
                : NSColor(white: 0.08, alpha: 0.28)
        }
        if let selectedID = annotationStore.selectedID {
            annotationStore.updateItem(id: selectedID, recordUndo: true) { item in
                if case .text(let origin, let content, let fontSize, _) = item.geometry {
                    item.geometry = .text(origin: origin, content: content, fontSize: fontSize, backdrop: backdrop)
                }
            }
        }
        refreshToolbar()
        needsDisplay = true
    }

    private func syncStyleFromSelectedAnnotation(_ item: AnnotationItem) {
        activeColor = item.color
        activeStrokeWidth = item.lineWidth
        switch item.geometry {
        case .rectangle(_, let cornerRadius, let filled):
            activeCornerRadius = cornerRadius
            activeFilled = filled
        case .ellipse(_, let filled):
            activeFilled = filled
        case .text(_, _, let fontSize, let backdrop):
            activeFontSize = fontSize
            activeBackdrop = backdrop
        default:
            break
        }
    }

    private func performUndo() {
        commitInlineTextEditorIfNeeded()
        if annotationStore.undo() {
            refreshToolbar()
            needsDisplay = true
        }
    }

    private func performRedo() {
        commitInlineTextEditorIfNeeded()
        if annotationStore.redo() {
            refreshToolbar()
            needsDisplay = true
        }
    }

    // MARK: - Export

    private func renderFinalImage() -> CGImage? {
        commitInlineTextEditorIfNeeded()
        guard let sourceImage = snapshot.image, let sel = selectionRect else {
            return nil
        }
        return AnnotationRenderer.renderCroppedExport(
            sourceImage: sourceImage,
            displaySizePoints: bounds.size,
            cropRectPoints: sel,
            annotations: annotationStore.items
        )
    }

    private func buildWindowShadowContextIfNeeded() -> WindowShadowExportContext? {
        guard effectiveIncludeWindowShadow,
              let win = selectedWindowCandidate,
              let sel = selectionRect else {
            return nil
        }
        return WindowShadowExportContext(
            windowID: win.id,
            selectionRectPoints: sel,
            scaleFactor: snapshot.scaleFactor,
            annotations: annotationStore.items
        )
    }

    private func exportAndCopy() {
        guard let rendered = renderFinalImage() else {
            delegate.onCancelSession()
            return
        }
        delegate.onCopyImage(rendered, buildWindowShadowContextIfNeeded())
    }

    private func exportAndSave(showSavePanel: Bool) {
        guard let rendered = renderFinalImage() else {
            delegate.onCancelSession()
            return
        }
        delegate.onSaveImage(rendered, buildWindowShadowContextIfNeeded(), showSavePanel)
    }

    private func triggerScrollCapture() {
        commitInlineTextEditorIfNeeded()
        guard let sel = selectionRect else { return }
        delegate.onStartScrollCapture(snapshot, sel)
    }

    private func exportForOCR() {
        commitInlineTextEditorIfNeeded()
        guard let rendered = renderFinalImage() else {
            delegate.onCancelSession()
            return
        }
        delegate.onOCRImage(rendered)
    }

    private func exportForTranslate() {
        commitInlineTextEditorIfNeeded()
        guard let rendered = renderFinalImage() else {
            delegate.onCancelSession()
            return
        }
        delegate.onTranslateImage(rendered)
    }

    private func performInstantActionIfNeeded() {
        guard selectionRect != nil else { return }
        switch instantAction {
        case .none:
            break
        case .manualScroll:
            triggerScrollCapture()
        case .quickOCR:
            exportForOCR()
        case .quickTranslate:
            exportForTranslate()
        }
    }

    // MARK: - Geometry Helpers

    private func clampToBounds(_ pt: CGPoint) -> CGPoint {
        CGPoint(
            x: max(0, min(bounds.width, pt.x)),
            y: max(0, min(bounds.height, pt.y))
        )
    }

    private func makeSelectionRect(from start: CGPoint, to end: CGPoint, lockSquare: Bool) -> CGRect {
        var dx = end.x - start.x
        var dy = end.y - start.y
        if lockSquare {
            let side = max(abs(dx), abs(dy))
            dx = dx >= 0 ? side : -side
            dy = dy >= 0 ? side : -side
        }
        let raw = CGRect(x: start.x, y: start.y, width: dx, height: dy).standardized
        return raw.intersection(bounds)
    }

    private func buildDraftAnnotation(
        tool: AnnotationToolKind,
        start: CGPoint,
        current: CGPoint,
        shiftHeld: Bool
    ) -> AnnotationItem {
        switch tool {
        case .rectangle:
            let rect = makeSelectionRect(from: start, to: current, lockSquare: shiftHeld)
            return AnnotationItem(
                geometry: .rectangle(rect: rect, cornerRadius: activeCornerRadius, filled: activeFilled),
                color: activeColor,
                lineWidth: activeStrokeWidth
            )
        case .ellipse:
            let rect = makeSelectionRect(from: start, to: current, lockSquare: shiftHeld)
            return AnnotationItem(
                geometry: .ellipse(rect: rect, filled: activeFilled),
                color: activeColor,
                lineWidth: activeStrokeWidth
            )
        case .line:
            let end = shiftHeld ? AnnotationRenderer.snappedEndpoint(from: start, to: current) : current
            return AnnotationItem(
                geometry: .line(start: start, end: end),
                color: activeColor,
                lineWidth: activeStrokeWidth
            )
        case .arrow:
            let end = shiftHeld ? AnnotationRenderer.snappedEndpoint(from: start, to: current) : current
            return AnnotationItem(
                geometry: .arrow(start: start, end: end),
                color: activeColor,
                lineWidth: activeStrokeWidth
            )
        case .mosaic, .blur:
            return AnnotationItem(geometry: .redaction(rect: makeSelectionRect(from: start, to: current, lockSquare: shiftHeld), mosaic: tool == .mosaic),
                                  color: activeColor, lineWidth: activeStrokeWidth)
        case .pen, .highlighter:
            var points = [start]
            if let draftAnnotation, case .stroke(let existing, _) = draftAnnotation.geometry {
                points = existing
            }
            if points.last != current { points.append(current) }
            return AnnotationItem(geometry: .stroke(points: points, highlighted: tool == .highlighter),
                                  color: activeColor, lineWidth: activeStrokeWidth)
        case .select, .text, .step:
            return AnnotationItem(geometry: .line(start: start, end: current), color: activeColor, lineWidth: activeStrokeWidth)
        }
    }

    private func isAnnotationMeaningful(_ item: AnnotationItem) -> Bool {
        switch item.geometry {
        case .rectangle(let r, _, _), .ellipse(let r, _):
            return r.width >= 3 || r.height >= 3
        case .line(let a, let b), .arrow(let a, let b):
            return hypot(b.x - a.x, b.y - a.y) >= 4
        case .redaction(let rect, _):
            return rect.width >= 3 && rect.height >= 3
        case .stroke(let points, _):
            return points.count > 1
        case .step:
            return true
        case .text(_, let content, _, _):
            return !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func point(for handle: SelectionResizeHandle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .top: return CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    private func hitTestSelectionHandle(at pt: CGPoint, in rect: CGRect) -> SelectionResizeHandle? {
        for handle in SelectionResizeHandle.allCases {
            let hp = point(for: handle, in: rect)
            if hypot(pt.x - hp.x, pt.y - hp.y) <= 9 {
                return handle
            }
        }
        return nil
    }

    private func resizedSelection(
        _ rect: CGRect,
        handle: SelectionResizeHandle,
        to pt: CGPoint,
        lockSquare: Bool
    ) -> CGRect {
        var minX = rect.minX
        var maxX = rect.maxX
        var minY = rect.minY
        var maxY = rect.maxY

        switch handle {
        case .topLeft: minX = pt.x; minY = pt.y
        case .top: minY = pt.y
        case .topRight: maxX = pt.x; minY = pt.y
        case .right: maxX = pt.x
        case .bottomRight: maxX = pt.x; maxY = pt.y
        case .bottom: maxY = pt.y
        case .bottomLeft: minX = pt.x; maxY = pt.y
        case .left: minX = pt.x
        }

        var result = CGRect(
            x: min(minX, maxX),
            y: min(minY, maxY),
            width: max(8, abs(maxX - minX)),
            height: max(8, abs(maxY - minY))
        )

        if lockSquare {
            let side = max(result.width, result.height)
            result.size = CGSize(width: side, height: side)
        }

        return result.intersection(bounds)
    }

    private func updateCursorForSelection(at pt: CGPoint) {
        if toolbarHost == nil, !toolbarView.isHidden, toolbarView.frame.contains(pt) {
            NSCursor.arrow.set()
            return
        }
        if let sel = selectionRect {
            if activeTool == .text && sel.contains(pt) {
                NSCursor.iBeam.set()
                return
            }
            if activeTool != .select && sel.contains(pt) {
                NSCursor.crosshair.set()
                return
            }
            if !isScrollResult, let handle = hitTestSelectionHandle(at: pt, in: sel) {
                switch handle {
                case .left, .right: NSCursor.resizeLeftRight.set()
                case .top, .bottom: NSCursor.resizeUpDown.set()
                default: NSCursor.crosshair.set()
                }
                return
            }
            if !isScrollResult, sel.contains(pt) {
                NSCursor.openHand.set()
                return
            }
        }
        NSCursor.arrow.set()
    }
}
