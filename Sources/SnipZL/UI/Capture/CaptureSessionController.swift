import AppKit
import SnipZLCore
import UniformTypeIdentifiers
import UserNotifications

/// Orchestrates multi-display frozen screenshot capture, interactive region/window selection,
/// vector annotations, manual scrolling capture transition, Retina export, and strict zero-leak teardown.
@MainActor
final class CaptureSessionController {
    enum Mode {
        case areaOrWindow
        case manualScroll
        case quickOCR
        case quickTranslate

        var displayName: String {
            switch self {
            case .areaOrWindow: return "区域 / 窗口截图"
            case .manualScroll: return "手动滚动截图"
            case .quickOCR: return "快捷文字提取"
            case .quickTranslate: return "快捷截图翻译"
            }
        }

        var instantAction: CaptureOverlayView.InstantAction {
            switch self {
            case .areaOrWindow: return .none
            case .manualScroll: return .manualScroll
            case .quickOCR: return .quickOCR
            case .quickTranslate: return .quickTranslate
            }
        }
    }

    private let mode: Mode
    private let settings: AppSettings
    private let extensionManager: ExtensionManager
    private let sessionManager: SessionManager
    private let onOCRImage: (CGImage) -> Void
    private let onTranslateImage: (CGImage) -> Void
    private let onFinish: () -> Void

    private var entries: [(panel: CaptureOverlayPanel, view: CaptureOverlayView)] = []
    private var scrollController: ScrollCaptureController?
    private var scrollResultWindow: ScrollResultWindowController?
    private var captureTask: Task<Void, Never>?
    private var isFinished = false

    init(
        mode: Mode,
        settings: AppSettings,
        extensionManager: ExtensionManager,
        sessionManager: SessionManager,
        onOCRImage: @escaping (CGImage) -> Void,
        onTranslateImage: @escaping (CGImage) -> Void,
        onFinish: @escaping () -> Void
    ) {
        self.mode = mode
        self.settings = settings
        self.extensionManager = extensionManager
        self.sessionManager = sessionManager
        self.onOCRImage = onOCRImage
        self.onTranslateImage = onTranslateImage
        self.onFinish = onFinish
    }

    func start() {
        captureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let snapshots = try await ScreenSnapshotService.captureAllDisplays()
                guard !Task.isCancelled, !self.isFinished else {
                    snapshots.forEach { $0.releaseImage() }
                    return
                }
                guard !snapshots.isEmpty else {
                    self.finishSession()
                    return
                }
                self.presentOverlays(for: snapshots)
            } catch {
                guard !self.isFinished else { return }
                self.showCaptureError(error)
                self.finishSession()
            }
        }
    }

    private func presentOverlays(for snapshots: [DisplayCaptureSnapshot]) {
        let mouseGlobal = NSEvent.mouseLocation
        var activeEntry: (panel: CaptureOverlayPanel, view: CaptureOverlayView)?

        for snapshot in snapshots {
            let panel = CaptureOverlayPanel(screen: snapshot.screen)
            let view = CaptureOverlayView(
                snapshot: snapshot,
                settings: settings,
                extensionManager: extensionManager,
                instantAction: mode.instantAction,
                delegate: CaptureOverlayView.Delegate(
                    onDidStartSelectionOnThisDisplay: { [weak self] activeDisplayID in
                        self?.clearSelectionsOnOtherDisplays(except: activeDisplayID)
                    },
                    onStartScrollCapture: { [weak self] snap, rect in
                        self?.transitionToManualScrollCapture(snapshot: snap, regionLocalFlipped: rect)
                    },
                    onOCRImage: { [weak self] cgImage in
                        self?.finishSession()
                        self?.onOCRImage(cgImage)
                    },
                    onTranslateImage: { [weak self] cgImage in
                        self?.finishSession()
                        self?.onTranslateImage(cgImage)
                    },
                    onCopyImage: { [weak self] cgImage, shadowCtx in
                        self?.handleCopyImage(cgImage, shadowContext: shadowCtx)
                    },
                    onSaveImage: { [weak self] cgImage, shadowCtx, showSavePanel in
                        self?.handleSaveImage(cgImage, shadowContext: shadowCtx, showSavePanel: showSavePanel)
                    },
                    onCopyColorString: { [weak self] colorText in
                        self?.handleCopyHexColor(colorText)
                    },
                    onCancelSession: { [weak self] in
                        self?.finishSession()
                    }
                )
            )
            panel.contentView = view
            entries.append((panel, view))

            if snapshot.screen.frame.contains(mouseGlobal) {
                activeEntry = (panel, view)
            }
        }

        NSApp.activate(ignoringOtherApps: true)
        for entry in entries {
            entry.panel.orderFrontRegardless()
        }

        if let target = activeEntry ?? entries.first {
            target.panel.makeKeyAndOrderFront(nil)
            target.panel.makeFirstResponder(target.view)
            target.view.initializeCursorStateIfInside()
        }
    }

    private func clearSelectionsOnOtherDisplays(except activeDisplayID: CGDirectDisplayID) {
        for entry in entries where entry.view.snapshot.displayID != activeDisplayID {
            entry.view.clearSelectionForInactiveDisplay()
        }
    }

    // MARK: - Manual Scroll Capture Transition

    private func transitionToManualScrollCapture(snapshot: DisplayCaptureSnapshot, regionLocalFlipped: CGRect) {
        let displayID = snapshot.displayID
        let screen = snapshot.screen

        // Immediately release frozen full-screen overlays so the underlying app receives real scrolling!
        teardownOverlaysOnly()
        sessionManager.transition(to: .scrollingCapture)

        let controller = ScrollCaptureController(
            displayID: displayID,
            screen: screen,
            regionLocalFlipped: regionLocalFlipped,
            settings: settings,
            onCompleteImage: { [weak self] longImage in
                self?.presentScrollResultWindow(longImage)
            },
            onCancel: { [weak self] in
                self?.finishSession()
            }
        )
        scrollController = controller
        controller.start()
    }

    private func presentScrollResultWindow(_ longImage: CGImage) {
        scrollController = nil

        let resultWindow = ScrollResultWindowController(
            image: longImage,
            settings: settings,
            extensionManager: extensionManager,
            onCopy: { [weak self] img in
                self?.handleCopyImage(img, shadowContext: nil)
            },
            onSave: { [weak self] img, saveAs in
                self?.handleSaveImage(img, shadowContext: nil, showSavePanel: saveAs)
            },
            onOCR: { [weak self] img in
                self?.finishSession()
                self?.onOCRImage(img)
            },
            onTranslate: { [weak self] img in
                self?.finishSession()
                self?.onTranslateImage(img)
            },
            onClose: { [weak self] in
                self?.scrollResultWindow = nil
                self?.finishSession()
            }
        )
        scrollResultWindow = resultWindow
        NSApp.activate(ignoringOtherApps: true)
        resultWindow.showWindow(nil)
    }

    // MARK: - Export Actions

    private func resolveExportImage(
        fallback: CGImage,
        shadowContext: CaptureOverlayView.WindowShadowExportContext?
    ) async -> CGImage {
        guard let shadowContext else { return fallback }
        guard let shadowCapture = await ScreenSnapshotService.captureSingleWindowWithShadow(
            windowID: shadowContext.windowID,
            scaleFactor: shadowContext.scaleFactor
        ) else {
            return fallback
        }

        guard !shadowContext.annotations.isEmpty else {
            return shadowCapture.image
        }

        // Translate screen-space annotations into the window's padded shadow canvas coordinates
        let dx = shadowCapture.windowRectInImagePoints.minX - shadowContext.selectionRectPoints.minX
        let dy = shadowCapture.windowRectInImagePoints.minY - shadowContext.selectionRectPoints.minY
        let shiftedAnnotations: [AnnotationItem] = shadowContext.annotations.map { item in
            var copy = item
            switch item.geometry {
            case .rectangle(let r, let cr, let filled):
                copy.geometry = .rectangle(rect: r.offsetBy(dx: dx, dy: dy), cornerRadius: cr, filled: filled)
            case .ellipse(let r, let filled):
                copy.geometry = .ellipse(rect: r.offsetBy(dx: dx, dy: dy), filled: filled)
            case .line(let a, let b):
                copy.geometry = .line(start: CGPoint(x: a.x + dx, y: a.y + dy), end: CGPoint(x: b.x + dx, y: b.y + dy))
            case .arrow(let a, let b):
                copy.geometry = .arrow(start: CGPoint(x: a.x + dx, y: a.y + dy), end: CGPoint(x: b.x + dx, y: b.y + dy))
            case .text(let origin, let text, let size, let backdrop):
                copy.geometry = .text(origin: CGPoint(x: origin.x + dx, y: origin.y + dy), content: text, fontSize: size, backdrop: backdrop)
            }
            return copy
        }

        return AnnotationRenderer.renderCroppedExport(
            sourceImage: shadowCapture.image,
            displaySizePoints: shadowCapture.contentSizePoints,
            cropRectPoints: CGRect(origin: .zero, size: shadowCapture.contentSizePoints),
            annotations: shiftedAnnotations
        ) ?? shadowCapture.image
    }

    private func handleCopyImage(
        _ cgImage: CGImage,
        shadowContext: CaptureOverlayView.WindowShadowExportContext?
    ) {
        if let shadowContext {
            finishSession()
            Task { @MainActor [weak self] in
                guard let self else { return }
                let resolved = await self.resolveExportImage(fallback: cgImage, shadowContext: shadowContext)
                self.writeImageToPasteboardAndNotify(resolved)
            }
            return
        }

        finishSession()
        writeImageToPasteboardAndNotify(cgImage)
    }

    private func writeImageToPasteboardAndNotify(_ cgImage: CGImage) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()

        let item = NSPasteboardItem()
        if let pngData = AnnotationRenderer.encode(image: cgImage, format: .png) {
            item.setData(pngData, forType: .png)
        }
        let rep = NSBitmapImageRep(cgImage: cgImage)
        if let tiffData = rep.tiffRepresentation {
            item.setData(tiffData, forType: .tiff)
        }
        pasteboard.writeObjects([item])

        playFeedbackSoundIfNeeded()
        EphemeralToastHUD.show("已复制截图（\(cgImage.width) × \(cgImage.height) px）")
    }

    private func handleCopyHexColor(_ hex: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(hex, forType: .string)

        playFeedbackSoundIfNeeded()
        finishSession()
        EphemeralToastHUD.show("已复制色值 \(hex)")
    }

    private func handleSaveImage(
        _ cgImage: CGImage,
        shadowContext: CaptureOverlayView.WindowShadowExportContext?,
        showSavePanel: Bool
    ) {
        let format = settings.imageFormat
        let quality = settings.jpegQuality
        let defaultDir = URL(fileURLWithPath: settings.saveDirectoryPath, isDirectory: true)
        let prefix = (mode == .manualScroll || scrollResultWindow != nil) ? "scroll" : "screenshot"
        let defaultName = settings.makeFileName(type: prefix, fileExtension: format.fileExtension)

        // Tear down overlays BEFORE presenting Save As dialog or capturing clean window shadow.
        finishSession()

        Task { @MainActor [weak self] in
            guard let self else { return }
            let finalImage = await self.resolveExportImage(fallback: cgImage, shadowContext: shadowContext)
            guard let encoded = AnnotationRenderer.encode(image: finalImage, format: format, jpegQuality: quality) else {
                return
            }

            if showSavePanel {
                let panel = NSSavePanel()
                panel.directoryURL = defaultDir
                panel.nameFieldStringValue = defaultName
                panel.allowedContentTypes = [format == .png ? .png : .jpeg]
                panel.canCreateDirectories = true

                NSApp.activate(ignoringOtherApps: true)
                if panel.runModal() == .OK, let dest = panel.url {
                    self.writeImageData(encoded, to: dest)
                }
            } else {
                try? FileManager.default.createDirectory(at: defaultDir, withIntermediateDirectories: true)
                let dest = self.uniqueFileURL(in: defaultDir, fileName: defaultName)
                self.writeImageData(encoded, to: dest)
            }
        }
    }

    private func writeImageData(_ data: Data, to url: URL) {
        do {
            try data.write(to: url, options: .atomic)
            playFeedbackSoundIfNeeded()
            EphemeralToastHUD.show("已保存至 \(url.lastPathComponent)")
        } catch {
            let alert = NSAlert()
            alert.messageText = "保存截图失败"
            alert.informativeText = error.localizedDescription
            alert.alertStyle = .warning
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    private func uniqueFileURL(in directory: URL, fileName: String) -> URL {
        let candidate = directory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: candidate.path) else {
            return candidate
        }
        let stem = candidate.deletingPathExtension().lastPathComponent
        let ext = candidate.pathExtension
        for idx in 1...999 {
            let alt = directory.appendingPathComponent("\(stem)_\(idx).\(ext)")
            if !FileManager.default.fileExists(atPath: alt.path) {
                return alt
            }
        }
        return candidate
    }

    private func playFeedbackSoundIfNeeded() {
        guard settings.playSoundFeedback else { return }
        NSSound(named: NSSound.Name("Pop"))?.play()
    }

    private func showCaptureError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "无法捕获屏幕画面"
        alert.informativeText = "请确认已在「系统设置 > 隐私与安全性 > 屏幕与系统音频录制」中勾选 SnipZL（授权后如仍失败请重启一次 SnipZL）。\n\n详情：\(error.localizedDescription)"
        alert.alertStyle = .warning
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func finishSession() {
        guard !isFinished else { return }
        isFinished = true
        teardown()
        onFinish()
    }

    private func teardownOverlaysOnly() {
        captureTask?.cancel()
        captureTask = nil
        for entry in entries {
            entry.view.teardown()
            entry.panel.contentView = nil
            entry.panel.orderOut(nil)
            entry.panel.close()
        }
        entries.removeAll()
        NSCursor.arrow.set()
    }

    /// Explicitly destroys all panels, scroll capture streams, result windows, and Retina CGImages.
    func teardown() {
        teardownOverlaysOnly()
        scrollController?.teardown()
        scrollController = nil
        scrollResultWindow?.close()
        scrollResultWindow = nil
    }
}

/// Ultra-lightweight self-destructing HUD toast & completion notifier (holds zero memory after fade-out).
@MainActor
final class EphemeralToastHUD {
    static var noticeStyleProvider: (() -> CompletionNoticeStyle)?
    private static var activePanel: NSPanel?

    static func show(_ message: String, forceHUD: Bool = false) {
        let style: CompletionNoticeStyle = forceHUD ? .toastHUD : (noticeStyleProvider?() ?? .toastHUD)
        switch style {
        case .silent:
            return
        case .systemNotification:
            postSystemNotification(message)
        case .toastHUD:
            presentHUDPanel(message)
        }
    }

    private static func postSystemNotification(_ message: String) {
        // UNUserNotificationCenter requires a valid app bundle identifier; fall back to Toast HUD in swift run dev mode.
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            presentHUDPanel(message)
            return
        }
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let granted = (try? await center.requestAuthorization(options: [.alert])) ?? false
            guard granted else {
                presentHUDPanel(message)
                return
            }
            let content = UNMutableNotificationContent()
            content.title = "SnipZL"
            content.body = message
            let request = UNNotificationRequest(
                identifier: "com.snipzl.notice.\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            try? await center.add(request)
        }
    }

    private static func presentHUDPanel(_ message: String) {
        activePanel?.close()
        activePanel = nil

        let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        guard let screen else { return }

        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.sizeToFit()

        let width = label.frame.width + 32
        let height: CGFloat = 36
        let origin = CGPoint(
            x: screen.frame.midX - width / 2,
            y: screen.frame.minY + 96
        )

        let panel = NSPanel(
            contentRect: NSRect(origin: origin, size: CGSize(width: width, height: height)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true

        let visual = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        visual.material = .hudWindow
        visual.blendingMode = .behindWindow
        visual.state = .active
        visual.appearance = NSAppearance(named: .darkAqua)
        visual.wantsLayer = true
        visual.layer?.cornerRadius = 18
        visual.layer?.masksToBounds = true

        label.frame.origin = CGPoint(x: 16, y: (height - label.frame.height) / 2)
        visual.addSubview(label)
        panel.contentView = visual
        panel.orderFrontRegardless()
        activePanel = panel

        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1600))
            if activePanel === panel {
                panel.contentView = nil
                panel.close()
                activePanel = nil
            }
        }
    }
}
