import AppKit
import SnipZLCore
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
    private var captureModeDisplayID: CGDirectDisplayID?
    private var scrollController: ScrollCaptureController?
    private var isEditingScrollResult = false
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
        let triggerLocation = NSEvent.mouseLocation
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
                self.presentOverlays(for: snapshots, triggerLocation: triggerLocation)
            } catch {
                guard !self.isFinished else { return }
                self.showCaptureError(error)
                self.finishSession()
            }
        }
    }

    private func presentOverlays(for snapshots: [DisplayCaptureSnapshot], triggerLocation: CGPoint) {
        let pointerLocation = NSEvent.mouseLocation
        let activeDisplayID = snapshots.first { $0.screen.frame.contains(pointerLocation) }?.displayID
            ?? snapshots.first { $0.screen.frame.contains(triggerLocation) }?.displayID
            ?? snapshots.first { $0.displayID == CGMainDisplayID() }?.displayID
            ?? snapshots.first?.displayID

        for snapshot in snapshots {
            let panel = CaptureOverlayPanel(screen: snapshot.screen)
            let view = makeOverlay(for: snapshot, instantAction: mode.instantAction)
            panel.contentView = view
            entries.append((panel, view))
        }
        if let activeDisplayID {
            moveCaptureModeControl(to: activeDisplayID)
        }

        NSApp.activate(ignoringOtherApps: true)
        for entry in entries {
            entry.panel.orderFrontRegardless()
        }

        if let target = entries.first(where: { $0.view.snapshot.displayID == activeDisplayID }) {
            target.panel.makeKeyAndOrderFront(nil)
            target.panel.makeFirstResponder(target.view)
            target.view.initializeCursorStateIfInside()
        }
    }

    private func makeOverlay(
        for snapshot: DisplayCaptureSnapshot,
        instantAction: CaptureOverlayView.InstantAction
    ) -> CaptureOverlayView {
        CaptureOverlayView(
            snapshot: snapshot,
            settings: settings,
            extensionManager: extensionManager,
            instantAction: instantAction,
            isScrollResult: isEditingScrollResult,
            delegate: CaptureOverlayView.Delegate(
                onPointerOverDisplay: { [weak self] displayID in
                    self?.moveCaptureModeControl(to: displayID)
                },
                onDidStartSelectionOnThisDisplay: { [weak self] activeDisplayID in
                    self?.clearSelectionsOnOtherDisplays(except: activeDisplayID)
                },
                onSelectScrollMode: { [weak self] isScrolling in
                    guard let self else { return }
                    for entry in self.entries {
                        entry.view.setScrollMode(isScrolling)
                    }
                },
                onStartScrollCapture: { [weak self] snap, rect in
                    self?.transitionToManualScrollCapture(snapshot: snap, regionLocalFlipped: rect)
                },
                onPinImage: { [weak self] image in
                    guard let self else { return }
                    self.finishSession()
                    PinnedScreenshotWindow.show(
                        image, on: snapshot.screen, settings: self.settings,
                        type: self.isEditingScrollResult ? "scroll" : "screenshot"
                    )
                },
                onOCRImage: { [weak self] image in
                    guard let self else { return }
                    self.finishSession()
                    self.onOCRImage(image)
                },
                onTranslateImage: { [weak self] image in
                    guard let self else { return }
                    self.finishSession()
                    self.onTranslateImage(image)
                },
                onCopyImage: { [weak self] image, shadowContext in
                    self?.handleCopyImage(image, shadowContext: shadowContext)
                },
                onSaveImage: { [weak self] image, shadowContext, saveAs in
                    self?.handleSaveImage(image, shadowContext: shadowContext, showSavePanel: saveAs)
                },
                onCopyColorString: { [weak self] color in
                    self?.handleCopyHexColor(color)
                },
                onCancelSession: { [weak self] in
                    self?.finishSession()
                }
            )
        )
    }

    private func moveCaptureModeControl(to displayID: CGDirectDisplayID) {
        guard displayID != captureModeDisplayID,
              entries.allSatisfy({ $0.view.isWaitingForSelection }) else { return }
        captureModeDisplayID = displayID
        for entry in entries {
            entry.view.setCaptureModeControlActive(entry.view.snapshot.displayID == displayID)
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
                self?.presentScrollResult(longImage, screen: screen, displayID: displayID)
            },
            onCancel: { [weak self] in
                self?.finishSession()
            }
        )
        scrollController = controller
        controller.start()
    }

    private func presentScrollResult(_ image: CGImage, screen: NSScreen, displayID: CGDirectDisplayID) {
        guard !isFinished, sessionManager.state == .scrollingCapture else { return }
        scrollController = nil
        sessionManager.transition(to: .capturing)
        isEditingScrollResult = true

        let panel = CaptureOverlayPanel(screen: screen)
        let width = min(CGFloat(image.width) / screen.backingScaleFactor, screen.visibleFrame.width - 80)
        let scale = CGFloat(image.width) / width
        let size = CGSize(width: width, height: CGFloat(image.height) / scale)
        let snapshot = DisplayCaptureSnapshot(
            displayID: displayID,
            screen: screen,
            displayBoundsCG: CGRect(origin: .zero, size: size),
            scaleFactor: scale,
            image: image,
            localWindows: []
        )
        let editor = makeOverlay(for: snapshot, instantAction: .none)
        let container = ScrollCaptureEditingView(editor: editor, screen: screen)
        panel.contentView = container
        entries.append((panel, editor))
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(editor)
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
            copy.translate(dx: dx, dy: dy)
            return copy
        }

        return AnnotationRenderer.renderCroppedExport(
            sourceImage: shadowCapture.image,
            displaySizePoints: shadowCapture.contentSizePoints,
            cropRectPoints: CGRect(origin: .zero, size: shadowCapture.contentSizePoints),
            annotations: shiftedAnnotations
        ) ?? fallback
    }

    private func handleCopyImage(
        _ cgImage: CGImage,
        shadowContext: CaptureOverlayView.WindowShadowExportContext?
    ) {
        if let shadowContext {
            finishSession()
            Task { @MainActor in
                let resolved = await self.resolveExportImage(fallback: cgImage, shadowContext: shadowContext)
                ScreenshotExport.copy(resolved, settings: self.settings)
            }
            return
        }

        finishSession()
        ScreenshotExport.copy(cgImage, settings: settings)
    }

    private func handleCopyHexColor(_ hex: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(hex, forType: .string)

        ScreenshotExport.playFeedbackSoundIfNeeded(settings)
        finishSession()
        EphemeralToastHUD.show("已复制色值 \(hex)")
    }

    private func handleSaveImage(
        _ cgImage: CGImage,
        shadowContext: CaptureOverlayView.WindowShadowExportContext?,
        showSavePanel: Bool
    ) {
        let prefix = isEditingScrollResult ? "scroll" : "screenshot"
        finishSession()

        Task { @MainActor in
            let finalImage = await self.resolveExportImage(fallback: cgImage, shadowContext: shadowContext)
            ScreenshotExport.save(finalImage, settings: self.settings, type: prefix, showSavePanel: showSavePanel)
        }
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
        captureModeDisplayID = nil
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
