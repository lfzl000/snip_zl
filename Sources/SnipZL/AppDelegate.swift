import AppKit
import SnipZLCore
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let settings = AppSettings()
    let sessionManager = SessionManager()
    let hotkeyManager = GlobalHotkeyManager()
    let extensionManager = ExtensionManager()
    private lazy var extensionWorkflow = ExtensionWorkflowCoordinator(
        settings: settings,
        extensionManager: extensionManager
    )

    private var menuBarController: MenuBarController?
    private var settingsWindowController: SettingsWindowController?
    private var captureController: CaptureSessionController?
    private var recordingController: RecordingSessionController?
    private var standaloneTrimmerController: VideoTrimmerWindowController?
    private var wakeObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        EphemeralToastHUD.noticeStyleProvider = { [weak self] in
            self?.settings.completionNoticeStyle ?? .toastHUD
        }

        extensionWorkflow.onRequestRecapture = { [weak self] wantsTranslate in
            self?.startExtensionFlow(wantsTranslate ? .translate : .ocr)
        }

        hotkeyManager.onActionTriggered = { [weak self] action in
            self?.handleHotkeyAction(action)
        }

        menuBarController = MenuBarController(
            settings: settings,
            sessionManager: sessionManager,
            hotkeyManager: hotkeyManager,
            extensionManager: extensionManager,
            actions: MenuBarController.Actions(
                captureArea: { [weak self] in self?.startScreenshotCapture(mode: .areaOrWindow) },
                scrollCapture: { [weak self] in self?.startScreenshotCapture(mode: .manualScroll) },
                quickOCR: { [weak self] in self?.startExtensionFlow(.ocr) },
                quickTranslate: { [weak self] in self?.startExtensionFlow(.translate) },
                toggleRecording: { [weak self] in self?.toggleRecordingFlow() },
                togglePauseRecording: { [weak self] in self?.recordingController?.togglePause() },
                discardRecording: { [weak self] in self?.recordingController?.cancelAndDiscardRecording() },
                openVideoTrimmer: { [weak self] in self?.openLocalVideoForTrimming() },
                openRecentRecordingTrimmer: { [weak self] url in self?.openVideoInTrimmer(url: url, isTemporary: true) },
                openExtensions: { [weak self] in self?.openSettings(initialTab: .extensions) },
                openSettings: { [weak self] in self?.openSettings(initialTab: .general) },
                openPermissions: { [weak self] in self?.openSettings(initialTab: .permissions) },
                cancelCurrentSession: { [weak self] in self?.sessionManager.endCurrentSession() },
                toggleLaunchAtLogin: { [weak self] in self?.toggleLaunchAtLogin() },
                quitApp: { NSApp.terminate(nil) }
            )
        )

        // Re-verify global hotkeys cleanly after system sleep/wake (PRD §4.2.4 & §6).
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.hotkeyManager.reverifyAndRegisterAll()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        extensionWorkflow.teardown()
        standaloneTrimmerController?.close()
        standaloneTrimmerController = nil
        sessionManager.endCurrentSession()
        hotkeyManager.unregisterAll()
    }

    // MARK: - Action Routing

    private func handleHotkeyAction(_ action: HotkeyAction) {
        switch action {
        case .captureArea:
            startScreenshotCapture(mode: .areaOrWindow)
        case .scrollCapture:
            startScreenshotCapture(mode: .manualScroll)
        case .toggleRecording:
            toggleRecordingFlow()
        case .pauseRecording:
            recordingController?.togglePause()
        case .quickOCR:
            startExtensionFlow(.ocr)
        case .quickTranslate:
            startExtensionFlow(.translate)
        }
    }

    private func ensureScreenRecordingPermission(featureName: String) -> Bool {
        if PermissionManager.screenRecordingStatus().isAuthorized {
            return true
        }
        PermissionManager.requestScreenRecordingAccess()
        showPermissionGuidanceAlert(
            permission: .screenRecording,
            featureName: featureName
        )
        return false
    }

    private func startScreenshotCapture(mode: CaptureSessionController.Mode) {
        if sessionManager.state == .recording || sessionManager.state == .recordingPaused {
            EphemeralToastHUD.show("正在录屏中，请先停止录屏再截图")
            return
        }

        // Self-heal: cleanly tear down any lingering non-recording selection/settings session so screenshot is NEVER locked out!
        if sessionManager.state != .idle {
            sessionManager.endCurrentSession()
        }

        guard ensureScreenRecordingPermission(featureName: mode.displayName) else { return }

        let targetState: AppSessionState = (mode == .manualScroll) ? .scrollingCapture : .capturing
        let controller = CaptureSessionController(
            mode: mode,
            settings: settings,
            extensionManager: extensionManager,
            sessionManager: sessionManager,
            onOCRImage: { [weak self] cgImage in
                self?.extensionWorkflow.runOCR(on: cgImage, autoTranslate: false)
            },
            onTranslateImage: { [weak self] cgImage in
                self?.extensionWorkflow.runOCR(on: cgImage, autoTranslate: true)
            },
            onFinish: { [weak self] in
                self?.sessionManager.endCurrentSession()
            }
        )

        let started = sessionManager.begin(targetState) { [weak self] in
            self?.captureController?.teardown()
            self?.captureController = nil
        }

        guard started else { return }
        captureController = controller
        controller.start()
    }

    private func startExtensionFlow(_ extensionID: ExtensionID) {
        if !settings.isExtensionEnabled(extensionID) {
            EphemeralToastHUD.show("扩展「\(extensionID.displayName)」已被禁用，可在设置 → 扩展与资源中重新开启", forceHUD: true)
            openSettings(initialTab: .extensions)
            return
        }
        let required = extensionWorkflow.requiredExtensions(autoTranslate: extensionID == .translate)
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard await self.extensionWorkflow.ensureExtensionsInstalled(required) else { return }
            guard self.ensureScreenRecordingPermission(featureName: extensionID.displayName) else { return }
            self.startScreenshotCapture(mode: extensionID == .ocr ? .quickOCR : .quickTranslate)
        }
    }

    private func toggleRecordingFlow() {
        if sessionManager.state == .recording || sessionManager.state == .recordingPaused {
            recordingController?.stopRecording()
            return
        }

        // Pressing ⌥+R again while selecting cancels selection cleanly instead of getting stuck!
        if sessionManager.state == .recordSelecting {
            sessionManager.endCurrentSession()
            return
        }

        if sessionManager.state != .idle {
            sessionManager.endCurrentSession()
        }

        guard ensureScreenRecordingPermission(featureName: "录制屏幕") else { return }

        let controller = RecordingSessionController(
            settings: settings,
            sessionManager: sessionManager,
            hotkeyManager: hotkeyManager,
            onElapsedSecondsChanged: { [weak self] seconds in
                self?.menuBarController?.updateRecordingElapsedSeconds(seconds)
            },
            onFinished: { [weak self] in
                self?.sessionManager.endCurrentSession()
            }
        )

        let started = sessionManager.begin(.recordSelecting) { [weak self] in
            self?.hotkeyManager.setRecordingActive(false)
            self?.recordingController?.teardown()
            self?.recordingController = nil
        }

        guard started else { return }
        recordingController = controller
        controller.beginSelection()
    }

    private func openLocalVideoForTrimming() {
        let panel = NSOpenPanel()
        panel.title = "选择要裁剪的视频文件"
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false

        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openVideoInTrimmer(url: url, isTemporary: false)
    }

    private func openVideoInTrimmer(url: URL, isTemporary: Bool) {
        standaloneTrimmerController?.close()
        let controller = VideoTrimmerWindowController(
            videoURL: url,
            isTemporaryRecording: isTemporary,
            settings: settings,
            onClose: { [weak self] in
                self?.standaloneTrimmerController = nil
                if self?.sessionManager.state == .videoTrimming {
                    self?.sessionManager.endCurrentSession()
                }
            }
        )

        if sessionManager.state == .idle {
            sessionManager.begin(.videoTrimming) { [weak self] in
                self?.standaloneTrimmerController?.close()
                self?.standaloneTrimmerController = nil
            }
        }

        standaloneTrimmerController = controller
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
    }

    private func openSettings(initialTab: SettingsTab) {
        if let existing = settingsWindowController {
            existing.selectTab(initialTab)
            existing.showWindow(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let controller = SettingsWindowController(
            initialTab: initialTab,
            settings: settings,
            hotkeyManager: hotkeyManager,
            extensionManager: extensionManager,
            onClose: { [weak self] in
                // Ephemeral window teardown: destroy window & SwiftUI hierarchy completely on close.
                self?.settingsWindowController = nil
                if self?.sessionManager.state == .settingsOpen {
                    self?.sessionManager.endCurrentSession()
                }
            }
        )

        if sessionManager.state == .idle {
            sessionManager.begin(.settingsOpen) { [weak self] in
                self?.settingsWindowController?.close()
                self?.settingsWindowController = nil
            }
        }

        settingsWindowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func toggleLaunchAtLogin() {
        let target = !LaunchAtLoginManager.isEnabled
        do {
            try LaunchAtLoginManager.setEnabled(target)
        } catch {
            let alert = NSAlert()
            alert.messageText = "无法更新开机自启动设置"
            alert.informativeText = "开机自启动需要以独立 .app 包形式运行（例如 build/SnipZL.app）。\n错误详情：\(error.localizedDescription)"
            alert.alertStyle = .warning
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    private func showPermissionGuidanceAlert(permission: SystemPermissionKind, featureName: String) {
        let alert = NSAlert()
        alert.messageText = "需要「\(permission.displayName)」权限"
        alert.informativeText = "使用「\(featureName)」前，请在 macOS 系统设置中允许 SnipZL 访问\(permission.displayName)。\n\n说明：\(permission.usageSummary)\nSnipZL 永远不会请求辅助功能权限。"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "稍后")

        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn, let url = permission.systemSettingsURL {
            NSWorkspace.shared.open(url)
        }
    }
}
