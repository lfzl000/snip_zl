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

/// Lightweight ephemeral long-image preview & export window opened after manual scrolling completes.
@MainActor
final class ScrollResultWindowController: NSWindowController, NSWindowDelegate {
    private var image: CGImage?
    private let onCopy: (CGImage) -> Void
    private let onSave: (CGImage, Bool) -> Void
    private let onOCR: ((CGImage) -> Void)?
    private let onTranslate: ((CGImage) -> Void)?
    private let onClose: () -> Void

    init(
        image: CGImage,
        onCopy: @escaping (CGImage) -> Void,
        onSave: @escaping (CGImage, Bool) -> Void,
        onOCR: ((CGImage) -> Void)? = nil,
        onTranslate: ((CGImage) -> Void)? = nil,
        onClose: @escaping () -> Void
    ) {
        self.image = image
        self.onCopy = onCopy
        self.onSave = onSave
        self.onOCR = onOCR
        self.onTranslate = onTranslate
        self.onClose = onClose

        let nsImage = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 680),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: true
        )
        window.title = "滚动长图预览（\(image.width) × \(image.height) px）"
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self

        let rootView = ScrollResultView(
            image: nsImage,
            pixelWidth: image.width,
            pixelHeight: image.height,
            onCopy: { [weak self] in
                guard let img = self?.image else { return }
                self?.close()
                onCopy(img)
            },
            onSave: { [weak self] saveAs in
                guard let img = self?.image else { return }
                self?.close()
                onSave(img, saveAs)
            },
            onOCR: onOCR == nil ? nil : { [weak self] in
                guard let img = self?.image else { return }
                onOCR?(img)
            },
            onTranslate: onTranslate == nil ? nil : { [weak self] in
                guard let img = self?.image else { return }
                onTranslate?(img)
            }
        )
        window.contentViewController = NSHostingController(rootView: rootView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowWillClose(_ notification: Notification) {
        image = nil
        window?.contentViewController = nil
        onClose()
    }
}

private struct ScrollResultView: View {
    let image: NSImage
    let pixelWidth: Int
    let pixelHeight: Int
    let onCopy: () -> Void
    let onSave: (Bool) -> Void
    let onOCR: (() -> Void)?
    let onTranslate: (() -> Void)?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView([.vertical, .horizontal]) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 600)
                    .padding(16)
            }
            .background(Color(nsColor: .underPageBackgroundColor))

            Divider()

            HStack(spacing: 10) {
                Text("\(pixelWidth) × \(pixelHeight) px")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if let onOCR {
                    Button("文字提取") { onOCR() }
                }
                if let onTranslate {
                    Button("翻译") { onTranslate() }
                }
                Button("另存为…") { onSave(true) }
                Button("保存") { onSave(false) }
                    .keyboardShortcut("s", modifiers: .command)
                Button("复制长图") { onCopy() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: [])
            }
            .padding(12)
        }
        .frame(minWidth: 520, minHeight: 460)
    }
}
