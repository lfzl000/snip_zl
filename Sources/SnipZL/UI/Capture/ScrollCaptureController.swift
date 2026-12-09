import AppKit
import Carbon
import CoreMedia
import ScreenCaptureKit
import SnipZLCore
import SwiftUI

/// Transparent click-through border indicator drawn around the scrolling capture area.
private final class ScrollBorderView: NSView {
    var borderColor: NSColor = .systemBlue {
        didSet { needsDisplay = true }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        ctx.setStrokeColor(borderColor.cgColor)
        ctx.setLineWidth(3.0)
        ctx.setLineDash(phase: 0, lengths: [8, 5])
        ctx.stroke(bounds.insetBy(dx: 1.5, dy: 1.5))
    }
}

/// Live SwiftUI state backing the compact floating scroll preview HUD.
@MainActor
private final class ScrollPreviewState: ObservableObject {
    @Published var previewImage: NSImage?
    @Published var statusText: String = "请缓慢向下滚动目标区域…"
    @Published var isWarning: Bool = false
    @Published var widthPixels: Int = 0
    @Published var heightPixels: Int = 0
    @Published var frameCount: Int = 0
}

private struct ScrollPreviewHUDView: View {
    @ObservedObject var state: ScrollPreviewState
    let onFinish: () -> Void
    let onRestart: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(state.isWarning ? Color.orange : Color.green)
                    .frame(width: 8, height: 8)
                Text(state.statusText)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer()
            }

            if state.widthPixels > 0 {
                HStack {
                    Text("\(state.widthPixels) × \(state.heightPixels) px")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text("\(state.frameCount) 帧")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            ScrollViewReader { proxy in
                ScrollView {
                    if let img = state.previewImage {
                        Image(nsImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity)
                            .id("bottom")
                    } else {
                        Text("等待首次滚动…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 160)
                    }
                }
                .frame(height: 260)
                .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 6))
                .onChange(of: state.heightPixels) { _, _ in
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }

            HStack(spacing: 6) {
                Button("完成") { onFinish() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                Button("重来") { onRestart() }
                    .controlSize(.small)
                Button("取消") { onCancel() }
                    .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 230)
    }
}

/// Manages manual scrolling capture: click-through border + SCStream region feed + ScrollStitcher + preview HUD.
/// Requires ZERO Accessibility permissions.
@MainActor
final class ScrollCaptureController: NSObject {
    private final class StreamReceiver: NSObject, SCStreamOutput, @unchecked Sendable {
        let onFrame: @Sendable (CGImage) -> Void
        private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

        init(onFrame: @escaping @Sendable (CGImage) -> Void) {
            self.onFrame = onFrame
        }

        func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
            guard type == .screen,
                  sampleBuffer.isValid,
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                return
            }
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else {
                return
            }
            onFrame(cgImage)
        }
    }

    private let displayID: CGDirectDisplayID
    private let screen: NSScreen
    private let regionLocalFlipped: CGRect
    private let settings: AppSettings
    private let onCompleteImage: (CGImage) -> Void
    private let onCancel: () -> Void

    private let stitcher: ScrollStitcher
    private let previewState = ScrollPreviewState()
    private let processingQueue = DispatchQueue(label: "com.snipzl.scroll.stitch", qos: .userInitiated)

    private var borderPanel: NSPanel?
    private var borderView: ScrollBorderView?
    private var hudPanel: NSPanel?
    private var stream: SCStream?
    private var streamReceiver: StreamReceiver?
    private var keyMonitor: Any?
    private var isProcessingFrame = false
    private var isStopping = false

    init(
        displayID: CGDirectDisplayID,
        screen: NSScreen,
        regionLocalFlipped: CGRect,
        settings: AppSettings,
        onCompleteImage: @escaping (CGImage) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.displayID = displayID
        self.screen = screen
        self.regionLocalFlipped = regionLocalFlipped.standardized
        self.settings = settings
        self.onCompleteImage = onCompleteImage
        self.onCancel = onCancel
        let maxPx = Int(CGFloat(settings.maxScrollHeightPoints) * screen.backingScaleFactor)
        self.stitcher = ScrollStitcher(maxHeightPixels: maxPx)
        super.init()
    }

    func start() {
        setupBorderPanel()
        setupPreviewHUD()
        installEscapeMonitor()

        Task { @MainActor [weak self] in
            await self?.startRegionStream()
        }
    }

    private func setupBorderPanel() {
        // Convert display-local flipped rect to AppKit global bottom-left rect, expanded outward by 4pt
        let screenFrame = screen.frame
        let appKitY = screenFrame.maxY - regionLocalFlipped.maxY
        let regionAppKit = CGRect(
            x: screenFrame.minX + regionLocalFlipped.minX,
            y: appKitY,
            width: regionLocalFlipped.width,
            height: regionLocalFlipped.height
        )
        let outerFrame = regionAppKit.insetBy(dx: -4, dy: -4)

        let panel = NSPanel(
            contentRect: outerFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true

        let view = ScrollBorderView(frame: CGRect(origin: .zero, size: outerFrame.size))
        panel.contentView = view
        panel.orderFrontRegardless()

        borderPanel = panel
        borderView = view
    }

    private func setupPreviewHUD() {
        let hudW: CGFloat = 230
        let hudH: CGFloat = 358
        let screenFrame = screen.frame
        let regionAppKitX = screenFrame.minX + regionLocalFlipped.minX
        let regionAppKitMaxX = regionAppKitX + regionLocalFlipped.width
        let regionAppKitTop = screenFrame.maxY - regionLocalFlipped.minY

        var x = regionAppKitMaxX + 14
        if x + hudW + 10 > screenFrame.maxX {
            x = regionAppKitX - hudW - 14
        }
        if x < screenFrame.minX + 10 {
            x = screenFrame.maxX - hudW - 16
        }

        var y = regionAppKitTop - hudH
        y = max(screenFrame.minY + 16, min(y, screenFrame.maxY - hudH - 16))

        let panel = NSPanel(
            contentRect: NSRect(x: x, y: y, width: hudW, height: hudH),
            styleMask: [.titled, .nonactivatingPanel, .hudWindow, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.title = "滚动截图"
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false

        let hudView = ScrollPreviewHUDView(
            state: previewState,
            onFinish: { [weak self] in self?.finishAndEmitLongImage() },
            onRestart: { [weak self] in self?.restartStitching() },
            onCancel: { [weak self] in self?.cancelCapture() }
        )
        panel.contentViewController = NSHostingController(rootView: hudView)
        panel.orderFrontRegardless()
        hudPanel = panel
    }

    private func installEscapeMonitor() {
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == UInt16(kVK_Escape) {
                Task { @MainActor in
                    self?.cancelCapture()
                }
            }
        }
    }

    private func startRegionStream() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                cancelCapture()
                return
            }

            let ownPID = ProcessInfo.processInfo.processIdentifier
            let ownApps = content.applications.filter { $0.processID == ownPID }
            let filter = SCContentFilter(display: scDisplay, excludingApplications: ownApps, exceptingWindows: [])

            let scale = screen.backingScaleFactor
            let config = SCStreamConfiguration()
            config.sourceRect = regionLocalFlipped
            config.width = max(2, Int((regionLocalFlipped.width * scale).rounded()) & ~1)
            config.height = max(2, Int((regionLocalFlipped.height * scale).rounded()) & ~1)
            config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
            config.queueDepth = 3
            config.showsCursor = false
            config.capturesAudio = false

            let receiver = StreamReceiver { [weak self] cgImage in
                self?.handleIncomingFrame(cgImage)
            }
            streamReceiver = receiver

            let scStream = SCStream(filter: filter, configuration: config, delegate: nil)
            try scStream.addStreamOutput(receiver, type: .screen, sampleHandlerQueue: processingQueue)
            try await scStream.startCapture()
            stream = scStream
        } catch {
            previewState.isWarning = true
            previewState.statusText = "采集启动失败：\(error.localizedDescription)"
        }
    }

    private nonisolated func handleIncomingFrame(_ cgImage: CGImage) {
        // Serialized on `processingQueue`
        Task { @MainActor [weak self] in
            guard let self, !self.isStopping, !self.isProcessingFrame else { return }
            self.isProcessingFrame = true
            let stitcherRef = self.stitcher
            self.processingQueue.async { [weak self, stitcherRef] in
                let outcome = stitcherRef.appendFrame(cgImage)
                let preview: CGImage?
                switch outcome {
                case .initialized, .appended, .reachedMaxHeight:
                    preview = stitcherRef.makePreviewImage()
                default:
                    preview = nil
                }
                let widthPx = stitcherRef.imageWidthPixels
                let heightPx = stitcherRef.totalEstimatedHeightPixels
                let frames = stitcherRef.appendedFrameCount

                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isProcessingFrame = false
                    self.applyOutcome(outcome, previewCG: preview, widthPx: widthPx, heightPx: heightPx, frames: frames)
                }
            }
        }
    }

    private func applyOutcome(
        _ outcome: ScrollStitchOutcome,
        previewCG: CGImage?,
        widthPx: Int,
        heightPx: Int,
        frames: Int
    ) {
        previewState.widthPixels = widthPx
        previewState.heightPixels = heightPx
        previewState.frameCount = frames

        if let previewCG {
            previewState.previewImage = NSImage(
                cgImage: previewCG,
                size: NSSize(width: previewCG.width, height: previewCG.height)
            )
        }

        switch outcome {
        case .initialized:
            previewState.isWarning = false
            previewState.statusText = "已就绪，请缓慢向下滚动…"
            borderView?.borderColor = .systemBlue
        case .unchanged:
            break
        case .appended:
            previewState.isWarning = false
            previewState.statusText = "正常拼接中…"
            borderView?.borderColor = .systemGreen
        case .mismatchOrTooFast:
            previewState.isWarning = true
            previewState.statusText = "滚动过快或回滚，请慢速下滚"
            borderView?.borderColor = .systemOrange
        case .reachedMaxHeight:
            previewState.isWarning = true
            previewState.statusText = "已达最大长度上限，请点完成"
            borderView?.borderColor = .systemOrange
        }
    }

    private func restartStitching() {
        processingQueue.async { [stitcher] in
            stitcher.reset()
        }
        previewState.previewImage = nil
        previewState.heightPixels = 0
        previewState.frameCount = 0
        previewState.isWarning = false
        previewState.statusText = "已重置，请重新向下滚动…"
        borderView?.borderColor = .systemBlue
    }

    private func finishAndEmitLongImage() {
        guard !isStopping else { return }
        isStopping = true
        let activeStream = stream
        stream = nil
        let stitcherRef = stitcher

        Task { @MainActor [weak self] in
            if let activeStream {
                try? await activeStream.stopCapture()
            }
            let weakSelf = self
            self?.processingQueue.async { [weak weakSelf, stitcherRef] in
                let finalImage = stitcherRef.finalizeImage()
                stitcherRef.cleanupTempFiles()
                Task { @MainActor [weak weakSelf] in
                    guard let strongSelf = weakSelf else { return }
                    strongSelf.teardownPanelsOnly()
                    if let finalImage {
                        strongSelf.onCompleteImage(finalImage)
                    } else {
                        strongSelf.onCancel()
                    }
                }
            }
        }
    }

    private func cancelCapture() {
        guard !isStopping else { return }
        isStopping = true
        teardown()
        onCancel()
    }

    private func teardownPanelsOnly() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        borderPanel?.contentView = nil
        borderPanel?.close()
        borderPanel = nil
        borderView = nil

        hudPanel?.contentViewController = nil
        hudPanel?.close()
        hudPanel = nil
    }

    func teardown() {
        isStopping = true
        teardownPanelsOnly()
        let activeStream = stream
        stream = nil
        streamReceiver = nil
        if let activeStream {
            Task { try? await activeStream.stopCapture() }
        }
        processingQueue.async { [stitcher] in
            stitcher.cleanupTempFiles()
        }
    }
}

/// Interactive vector-annotation canvas for scrolling long screenshots inside an `NSScrollView`.
@MainActor
private final class ScrollAnnotatedCanvasView: NSView, NSTextViewDelegate {
    private enum DragMode {
        case none
        case drawing(tool: AnnotationToolKind, start: CGPoint)
        case movingAnnotation(id: UUID, lastPoint: CGPoint)
        case resizingAnnotation(id: UUID, handle: AnnotationHandle)
    }

    var image: CGImage?
    let annotationStore = AnnotationStore()
    private let settings: AppSettings

    var activeTool: AnnotationToolKind = .select
    var activeColor: RGBA = .red
    var activeStrokeWidth: CGFloat = 4.0
    var activeFontSize: CGFloat = 24.0
    var activeFilled: Bool = false
    var activeCornerRadius: CGFloat = 0.0
    var activeBackdrop: TextBackdropStyle = .shadow

    var onStateChanged: (() -> Void)?
    var onCopyShortcut: (() -> Void)?
    var onSaveShortcut: ((Bool) -> Void)?
    var onCancelShortcut: (() -> Void)?

    private var dragMode: DragMode = .none
    private var draftAnnotation: AnnotationItem?
    private var activeTextEditor: IMETextAnnotationView?
    private var editingTextItemID: UUID?
    private var editingTextOrigin: CGPoint = .zero

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(image: CGImage, displaySize: CGSize, settings: AppSettings) {
        self.image = image
        self.settings = settings
        super.init(frame: CGRect(origin: .zero, size: displaySize))
        wantsLayer = true
        loadPersistedStyle(for: .rectangle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func teardown() {
        commitInlineTextEditorIfNeeded()
        closeCustomColorPanelIfOwned()
        activeTextEditor?.removeFromSuperview()
        activeTextEditor = nil
        annotationStore.clear()
        draftAnnotation = nil
        image = nil
    }

    func renderCompositeImage() -> CGImage? {
        commitInlineTextEditorIfNeeded()
        guard let image else { return nil }
        return AnnotationRenderer.renderCroppedExport(
            sourceImage: image,
            displaySizePoints: bounds.size,
            cropRectPoints: bounds,
            annotations: annotationStore.items
        ) ?? image
    }

    // MARK: - Style & Tool Control

    func selectTool(_ tool: AnnotationToolKind) {
        commitInlineTextEditorIfNeeded()
        activeTool = tool
        if tool != .select {
            annotationStore.selectedID = nil
            loadPersistedStyle(for: tool)
        }
        onStateChanged?()
        needsDisplay = true
    }

    func applyColor(_ color: RGBA) {
        activeColor = color
        persistCurrentStyle()
        if let editor = activeTextEditor {
            editor.textColor = NSColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: color.alpha)
            editor.insertionPointColor = editor.textColor ?? .white
        }
        if let id = annotationStore.selectedID {
            annotationStore.updateItem(id: id, recordUndo: true) { $0.color = color }
        }
        onStateChanged?()
        needsDisplay = true
    }

    func applyStrokeWidth(_ width: CGFloat) {
        activeStrokeWidth = width
        persistCurrentStyle()
        if let id = annotationStore.selectedID {
            annotationStore.updateItem(id: id, recordUndo: true) { $0.lineWidth = width }
        }
        onStateChanged?()
        needsDisplay = true
    }

    func applyFontSize(_ size: CGFloat) {
        activeFontSize = size
        persistCurrentStyle()
        if let editor = activeTextEditor {
            editor.font = NSFont(name: "PingFangSC-Medium", size: size) ?? .systemFont(ofSize: size, weight: .medium)
            resizeInlineTextEditor(editor)
        }
        if let id = annotationStore.selectedID {
            annotationStore.updateItem(id: id, recordUndo: true) { item in
                if case .text(let origin, let content, _, let backdrop) = item.geometry {
                    item.geometry = .text(origin: origin, content: content, fontSize: size, backdrop: backdrop)
                }
            }
        }
        onStateChanged?()
        needsDisplay = true
    }

    func toggleFilled() {
        activeFilled.toggle()
        persistCurrentStyle()
        if let id = annotationStore.selectedID {
            annotationStore.updateItem(id: id, recordUndo: true) { item in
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
        onStateChanged?()
        needsDisplay = true
    }

    func toggleCornerRadius() {
        activeCornerRadius = (activeCornerRadius > 0.5) ? 0.0 : 8.0
        persistCurrentStyle()
        if let id = annotationStore.selectedID {
            annotationStore.updateItem(id: id, recordUndo: true) { item in
                if case .rectangle(let r, _, let filled) = item.geometry {
                    item.geometry = .rectangle(rect: r, cornerRadius: activeCornerRadius, filled: filled)
                }
            }
        }
        onStateChanged?()
        needsDisplay = true
    }

    func applyBackdrop(_ backdrop: TextBackdropStyle) {
        activeBackdrop = backdrop
        persistCurrentStyle()
        if let editor = activeTextEditor {
            editor.backgroundColor = (backdrop == .pill)
                ? NSColor(white: 0.08, alpha: 0.80)
                : NSColor(white: 0.08, alpha: 0.28)
        }
        if let id = annotationStore.selectedID {
            annotationStore.updateItem(id: id, recordUndo: true) { item in
                if case .text(let origin, let content, let size, _) = item.geometry {
                    item.geometry = .text(origin: origin, content: content, fontSize: size, backdrop: backdrop)
                }
            }
        }
        onStateChanged?()
        needsDisplay = true
    }

    func openCustomColorPanel() {
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        panel.color = NSColor(srgbRed: activeColor.red, green: activeColor.green, blue: activeColor.blue, alpha: 1)
        panel.setTarget(self)
        panel.setAction(#selector(handleColorPanelChanged(_:)))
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

    @objc private func handleColorPanelChanged(_ sender: NSColorPanel) {
        guard let rgb = sender.color.usingColorSpace(.sRGB) else { return }
        applyColor(RGBA(red: Double(rgb.redComponent), green: Double(rgb.greenComponent), blue: Double(rgb.blueComponent)))
    }

    func performUndo() {
        commitInlineTextEditorIfNeeded()
        if annotationStore.undo() {
            onStateChanged?()
            needsDisplay = true
        }
    }

    func performRedo() {
        commitInlineTextEditorIfNeeded()
        if annotationStore.redo() {
            onStateChanged?()
            needsDisplay = true
        }
    }

    private func loadPersistedStyle(for tool: AnnotationToolKind) {
        let preset = settings.style(for: tool)
        activeColor = preset.color
        activeStrokeWidth = preset.lineWidth
        activeFontSize = preset.fontSize
        activeFilled = preset.filled
        activeCornerRadius = preset.cornerRadius
        activeBackdrop = preset.backdrop
    }

    private func persistCurrentStyle() {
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

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext, let image else { return }

        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: bounds)
        ctx.restoreGState()

        AnnotationRenderer.draw(
            annotations: annotationStore.items,
            in: ctx,
            selectedID: annotationStore.selectedID,
            drawSelectionHandles: activeTextEditor == nil
        )
        if let draft = draftAnnotation {
            AnnotationRenderer.draw(item: draft, in: ctx)
        }
    }

    // MARK: - Mouse & Keyboard

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = clampToBounds(convert(event.locationInWindow, from: nil))

        if let editor = activeTextEditor {
            if !editor.frame.contains(pt) {
                commitInlineTextEditorIfNeeded()
            } else {
                return
            }
        }

        if event.clickCount == 2,
           let hit = annotationStore.hitTestItem(at: pt),
           case .text(let origin, let content, let fontSize, let backdrop) = hit.geometry {
            activeColor = hit.color
            activeFontSize = fontSize
            activeBackdrop = backdrop
            beginInlineTextEditing(at: origin, existingID: hit.id, initialText: content)
            return
        }

        if let selectedID = annotationStore.selectedID,
           let handle = annotationStore.hitTestSelectedHandle(at: pt) {
            annotationStore.pushUndoSnapshot()
            dragMode = .resizingAnnotation(id: selectedID, handle: handle)
            return
        }

        if activeTool == .text {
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

        if activeTool != .select {
            annotationStore.selectedID = nil
            dragMode = .drawing(tool: activeTool, start: pt)
            onStateChanged?()
            needsDisplay = true
            return
        }

        if let hit = annotationStore.hitTestItem(at: pt) {
            annotationStore.selectedID = hit.id
            activeColor = hit.color
            activeStrokeWidth = hit.lineWidth
            switch hit.geometry {
            case .rectangle(_, let cr, let filled):
                activeCornerRadius = cr
                activeFilled = filled
            case .ellipse(_, let filled):
                activeFilled = filled
            case .text(_, _, let size, let backdrop):
                activeFontSize = size
                activeBackdrop = backdrop
            default:
                break
            }
            annotationStore.pushUndoSnapshot()
            dragMode = .movingAnnotation(id: hit.id, lastPoint: pt)
            onStateChanged?()
            needsDisplay = true
            return
        }

        annotationStore.selectedID = nil
        onStateChanged?()
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = clampToBounds(convert(event.locationInWindow, from: nil))
        let shiftHeld = event.modifierFlags.contains(.shift)

        switch dragMode {
        case .none:
            break
        case .drawing(let tool, let start):
            draftAnnotation = buildDraft(tool: tool, start: start, current: pt, shiftHeld: shiftHeld)
            needsDisplay = true
        case .movingAnnotation(let id, let lastPt):
            annotationStore.translateItem(id: id, dx: pt.x - lastPt.x, dy: pt.y - lastPt.y)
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
            onStateChanged?()
            needsDisplay = true
        }
        if case .drawing = dragMode, let draft = draftAnnotation {
            let meaningful: Bool
            switch draft.geometry {
            case .rectangle(let r, _, _), .ellipse(let r, _): meaningful = r.width >= 3 || r.height >= 3
            case .line(let a, let b), .arrow(let a, let b): meaningful = hypot(b.x - a.x, b.y - a.y) >= 4
            case .text(_, let s, _, _): meaningful = !s.isEmpty
            }
            if meaningful {
                annotationStore.add(draft, select: false)
            }
            draftAnnotation = nil
        }
    }

    override func keyDown(with event: NSEvent) {
        if activeTextEditor != nil { return }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])

        if event.keyCode == UInt16(kVK_Escape) {
            onCancelShortcut?()
            return
        }
        if mods == .command && event.charactersIgnoringModifiers?.lowercased() == "z" {
            performUndo()
            return
        }
        if mods == [.command, .shift] && event.charactersIgnoringModifiers?.lowercased() == "z" {
            performRedo()
            return
        }
        if (mods == .command && event.charactersIgnoringModifiers?.lowercased() == "c")
            || (mods.isEmpty && (event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter))) {
            onCopyShortcut?()
            return
        }
        if mods == .command && event.charactersIgnoringModifiers?.lowercased() == "s" {
            onSaveShortcut?(false)
            return
        }
        if mods == [.command, .shift] && event.charactersIgnoringModifiers?.lowercased() == "s" {
            onSaveShortcut?(true)
            return
        }
        if event.keyCode == UInt16(kVK_Delete) || event.keyCode == UInt16(kVK_ForwardDelete) {
            if annotationStore.deleteSelected() {
                onStateChanged?()
                needsDisplay = true
            }
            return
        }
        if mods.isEmpty, let ch = event.charactersIgnoringModifiers?.lowercased() {
            switch ch {
            case "1", "r": selectTool(.rectangle)
            case "2", "o": selectTool(.ellipse)
            case "3", "l": selectTool(.line)
            case "4", "a": selectTool(.arrow)
            case "5", "t": selectTool(.text)
            default: break
            }
        }
    }

    // MARK: - Inline Text Editor

    private func beginInlineTextEditing(at origin: CGPoint, existingID: UUID?, initialText: String) {
        commitInlineTextEditorIfNeeded()
        editingTextItemID = existingID
        editingTextOrigin = origin

        let editor = IMETextAnnotationView(frame: CGRect(x: origin.x, y: origin.y, width: 180, height: activeFontSize + 14))
        editor.string = initialText
        editor.font = NSFont(name: "PingFangSC-Medium", size: activeFontSize) ?? .systemFont(ofSize: activeFontSize, weight: .medium)
        editor.textColor = NSColor(srgbRed: activeColor.red, green: activeColor.green, blue: activeColor.blue, alpha: 1)
        editor.insertionPointColor = editor.textColor ?? .white
        editor.drawsBackground = true
        editor.backgroundColor = (activeBackdrop == .pill) ? NSColor(white: 0.08, alpha: 0.80) : NSColor(white: 0.08, alpha: 0.28)
        editor.wantsLayer = true
        editor.layer?.cornerRadius = 5
        editor.layer?.borderColor = NSColor.controlAccentColor.cgColor
        editor.layer?.borderWidth = 1.2
        editor.textContainerInset = NSSize(width: 4, height: 4)
        editor.isRichText = false
        editor.delegate = self
        editor.onCommit = { [weak self] in self?.commitInlineTextEditorIfNeeded() }
        editor.onCancelEdit = { [weak self] in self?.commitInlineTextEditorIfNeeded() }

        if let existingID {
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
        let measured = AnnotationRenderer.measureText(editor.string.isEmpty ? "输入文字" : editor.string, fontSize: activeFontSize)
        let maxW = max(120, bounds.width - editingTextOrigin.x - 16)
        editor.frame = CGRect(
            x: editingTextOrigin.x,
            y: editingTextOrigin.y,
            width: min(maxW, max(120, measured.width + 28)),
            height: max(activeFontSize + 14, measured.height + 14)
        )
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
                    item.geometry = .text(origin: editingTextOrigin, content: trimmed, fontSize: activeFontSize, backdrop: activeBackdrop)
                }
            }
        } else if !trimmed.isEmpty {
            annotationStore.add(
                AnnotationItem(
                    geometry: .text(origin: editingTextOrigin, content: trimmed, fontSize: activeFontSize, backdrop: activeBackdrop),
                    color: activeColor,
                    lineWidth: activeStrokeWidth
                )
            )
        }
        editingTextItemID = nil
        window?.makeFirstResponder(self)
        onStateChanged?()
        needsDisplay = true
    }

    private func clampToBounds(_ pt: CGPoint) -> CGPoint {
        CGPoint(x: max(0, min(bounds.width, pt.x)), y: max(0, min(bounds.height, pt.y)))
    }

    private func buildDraft(tool: AnnotationToolKind, start: CGPoint, current: CGPoint, shiftHeld: Bool) -> AnnotationItem {
        func makeRect() -> CGRect {
            var dx = current.x - start.x
            var dy = current.y - start.y
            if shiftHeld {
                let s = max(abs(dx), abs(dy))
                dx = dx >= 0 ? s : -s
                dy = dy >= 0 ? s : -s
            }
            return CGRect(x: start.x, y: start.y, width: dx, height: dy).standardized.intersection(bounds)
        }

        switch tool {
        case .rectangle:
            return AnnotationItem(geometry: .rectangle(rect: makeRect(), cornerRadius: activeCornerRadius, filled: activeFilled), color: activeColor, lineWidth: activeStrokeWidth)
        case .ellipse:
            return AnnotationItem(geometry: .ellipse(rect: makeRect(), filled: activeFilled), color: activeColor, lineWidth: activeStrokeWidth)
        case .line:
            let end = shiftHeld ? AnnotationRenderer.snappedEndpoint(from: start, to: current) : current
            return AnnotationItem(geometry: .line(start: start, end: end), color: activeColor, lineWidth: activeStrokeWidth)
        case .arrow:
            let end = shiftHeld ? AnnotationRenderer.snappedEndpoint(from: start, to: current) : current
            return AnnotationItem(geometry: .arrow(start: start, end: end), color: activeColor, lineWidth: activeStrokeWidth)
        case .select, .text:
            return AnnotationItem(geometry: .line(start: start, end: current), color: activeColor, lineWidth: activeStrokeWidth)
        }
    }
}

/// Flipped NSScrollView clip document container centering the long image canvas horizontally.
private final class CenteredCanvasContainerView: NSView {
    override var isFlipped: Bool { true }
}

/// Ephemeral long-image vector annotation & export window opened after manual scrolling completes (PRD §4.8.2).
@MainActor
final class ScrollResultWindowController: NSWindowController, NSWindowDelegate {
    private let settings: AppSettings
    private let extensionManager: ExtensionManager
    private let onCopy: (CGImage) -> Void
    private let onSave: (CGImage, Bool) -> Void
    private let onOCR: ((CGImage) -> Void)?
    private let onTranslate: ((CGImage) -> Void)?
    private let onClose: () -> Void

    private var canvasView: ScrollAnnotatedCanvasView?
    private var toolbarView: CaptureToolbarView?
    private var toolbarHeightConstraint: NSLayoutConstraint?
    private var isClosing = false

    init(
        image: CGImage,
        settings: AppSettings,
        extensionManager: ExtensionManager,
        onCopy: @escaping (CGImage) -> Void,
        onSave: @escaping (CGImage, Bool) -> Void,
        onOCR: ((CGImage) -> Void)? = nil,
        onTranslate: ((CGImage) -> Void)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.settings = settings
        self.extensionManager = extensionManager
        self.onCopy = onCopy
        self.onSave = onSave
        self.onOCR = onOCR
        self.onTranslate = onTranslate
        self.onClose = onClose

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 740),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: true
        )
        window.title = "滚动长图标注与导出（\(image.width) × \(image.height) px）"
        window.minSize = NSSize(width: 600, height: 480)
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self

        buildContent(image: image)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildContent(image: CGImage) {
        guard let contentView = window?.contentView else { return }

        let targetWidth = min(680.0, max(280.0, CGFloat(image.width) / 2.0))
        let ratio = CGFloat(image.height) / max(1.0, CGFloat(image.width))
        let displaySize = CGSize(width: targetWidth, height: max(80.0, targetWidth * ratio))

        let canvas = ScrollAnnotatedCanvasView(image: image, displaySize: displaySize, settings: settings)
        self.canvasView = canvas

        let toolbar = CaptureToolbarView(
            callbacks: CaptureToolbarView.Callbacks(
                onSelectTool: { [weak self] tool in self?.canvasView?.selectTool(tool) },
                onSelectColor: { [weak self] color in self?.canvasView?.applyColor(color) },
                onPickCustomColor: { [weak self] in self?.canvasView?.openCustomColorPanel() },
                onSelectStrokeWidth: { [weak self] w in self?.canvasView?.applyStrokeWidth(w) },
                onSelectFontSize: { [weak self] s in self?.canvasView?.applyFontSize(s) },
                onToggleFilled: { [weak self] in self?.canvasView?.toggleFilled() },
                onToggleCornerRadius: { [weak self] in self?.canvasView?.toggleCornerRadius() },
                onSelectBackdrop: { [weak self] b in self?.canvasView?.applyBackdrop(b) },
                onUndo: { [weak self] in self?.canvasView?.performUndo() },
                onRedo: { [weak self] in self?.canvasView?.performRedo() },
                onScrollCapture: nil,
                onOCR: onOCR == nil ? nil : { [weak self] in self?.emitOCR() },
                onTranslate: onTranslate == nil ? nil : { [weak self] in self?.emitTranslate() },
                onCancel: { [weak self] in self?.close() },
                onSave: { [weak self] in self?.emitSave(saveAs: false) },
                onCopy: { [weak self] in self?.emitCopy() }
            )
        )
        self.toolbarView = toolbar

        canvas.onStateChanged = { [weak self] in self?.syncToolbarState() }
        canvas.onCopyShortcut = { [weak self] in self?.emitCopy() }
        canvas.onSaveShortcut = { [weak self] saveAs in self?.emitSave(saveAs: saveAs) }
        canvas.onCancelShortcut = { [weak self] in self?.close() }

        let headerBar = NSView()
        headerBar.wantsLayer = true
        headerBar.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(toolbar)

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.backgroundColor = .underPageBackgroundColor
        scrollView.drawsBackground = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let padding: CGFloat = 24
        let docContainer = CenteredCanvasContainerView(
            frame: NSRect(x: 0, y: 0, width: displaySize.width + padding * 2, height: displaySize.height + padding * 2)
        )
        canvas.frame = NSRect(origin: CGPoint(x: padding, y: padding), size: displaySize)
        docContainer.addSubview(canvas)
        scrollView.documentView = docContainer

        let footerBar = NSView()
        footerBar.translatesAutoresizingMaskIntoConstraints = false

        let infoLabel = NSTextField(labelWithString: "\(image.width) × \(image.height) px · 支持矩形/圆/线/箭头/文字标注 · ⌘Z 撤销 · ⌘⇧S 另存为")
        infoLabel.font = .systemFont(ofSize: 11.5)
        infoLabel.textColor = .secondaryLabelColor
        infoLabel.translatesAutoresizingMaskIntoConstraints = false

        let saveAsBtn = NSButton(title: "另存为…", target: self, action: #selector(handleSaveAs))
        saveAsBtn.bezelStyle = .rounded
        saveAsBtn.controlSize = .small
        saveAsBtn.translatesAutoresizingMaskIntoConstraints = false

        footerBar.addSubview(infoLabel)
        footerBar.addSubview(saveAsBtn)

        contentView.addSubview(headerBar)
        contentView.addSubview(scrollView)
        contentView.addSubview(footerBar)

        let heightConstraint = headerBar.heightAnchor.constraint(equalToConstant: 52)
        toolbarHeightConstraint = heightConstraint

        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: contentView.topAnchor),
            headerBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            heightConstraint,

            toolbar.centerXAnchor.constraint(equalTo: headerBar.centerXAnchor),
            toolbar.topAnchor.constraint(equalTo: headerBar.topAnchor, constant: 8),

            scrollView.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerBar.topAnchor),

            footerBar.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            footerBar.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            footerBar.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            footerBar.heightAnchor.constraint(equalToConstant: 36),

            infoLabel.leadingAnchor.constraint(equalTo: footerBar.leadingAnchor, constant: 14),
            infoLabel.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor),

            saveAsBtn.trailingAnchor.constraint(equalTo: footerBar.trailingAnchor, constant: -14),
            saveAsBtn.centerYAnchor.constraint(equalTo: footerBar.centerYAnchor)
        ])

        syncToolbarState()
        window?.makeFirstResponder(canvas)
    }

    private func syncToolbarState() {
        guard let canvas = canvasView, let toolbar = toolbarView else { return }
        let selectedKind: AnnotationToolKind? = canvas.annotationStore.selectedItem.map { item in
            switch item.geometry {
            case .rectangle: return .rectangle
            case .ellipse: return .ellipse
            case .line: return .line
            case .arrow: return .arrow
            case .text: return .text
            }
        }
        toolbar.updateExtensionBadges(
            ocrInstalled: extensionManager.isInstalled(.ocr),
            ocrEnabled: settings.isExtensionEnabled(.ocr),
            translateInstalled: extensionManager.isInstalled(.translate),
            translateEnabled: settings.isExtensionEnabled(.translate)
        )
        toolbar.updateState(
            tool: canvas.activeTool,
            selectedAnnotationKind: selectedKind,
            hasSelectedAnnotation: canvas.annotationStore.selectedID != nil,
            color: canvas.activeColor,
            strokeWidth: canvas.activeStrokeWidth,
            fontSize: canvas.activeFontSize,
            filled: canvas.activeFilled,
            cornerRadius: canvas.activeCornerRadius,
            backdrop: canvas.activeBackdrop,
            canUndo: canvas.annotationStore.canUndo,
            canRedo: canvas.annotationStore.canRedo
        )
        let pref = toolbar.preferredSize
        toolbar.frame.size = pref
        toolbarHeightConstraint?.constant = pref.height + 16
    }

    private func emitCopy() {
        guard let rendered = canvasView?.renderCompositeImage() else { return }
        close()
        onCopy(rendered)
    }

    private func emitSave(saveAs: Bool) {
        guard let rendered = canvasView?.renderCompositeImage() else { return }
        close()
        onSave(rendered, saveAs)
    }

    private func emitOCR() {
        guard let rendered = canvasView?.renderCompositeImage() else { return }
        onOCR?(rendered)
    }

    private func emitTranslate() {
        guard let rendered = canvasView?.renderCompositeImage() else { return }
        onTranslate?(rendered)
    }

    @objc private func handleSaveAs() {
        emitSave(saveAs: true)
    }

    func windowWillClose(_ notification: Notification) {
        guard !isClosing else { return }
        isClosing = true
        canvasView?.teardown()
        canvasView = nil
        toolbarView = nil
        window?.contentView = nil
        onClose()
    }
}
