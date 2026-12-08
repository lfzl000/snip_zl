import AppKit
import SnipZLCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let settings = AppSettings()
    let sessionManager = SessionManager()
    let hotkeyManager = GlobalHotkeyManager()
    let extensionManager = ExtensionManager()

    private var menuBarController: MenuBarController?
    private var settingsWindowController: SettingsWindowController?
    private var captureController: CaptureSessionController?
    private var recordingController: RecordingSessionController?
    private var wakeObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        hotkeyManager.onActionTriggered = { [weak self] action in
            self?.handleHotkeyAction(action)
        }

        menuBarController = MenuBarController(
            sessionManager: sessionManager,
            hotkeyManager: hotkeyManager,
            extensionManager: extensionManager,
            actions: MenuBarController.Actions(
                captureArea: { [weak self] in self?.startScreenshotCapture(mode: .areaOrWindow) },
                scrollCapture: { [weak self] in self?.startScreenshotCapture(mode: .manualScroll) },
                quickOCR: { [weak self] in self?.startExtensionFlow(.ocr) },
                quickTranslate: { [weak self] in self?.startExtensionFlow(.translate) },
                toggleRecording: { [weak self] in self?.toggleRecordingFlow() },
                openVideoTrimmer: { [weak self] in self?.openLocalVideoForTrimming() },
                openExtensions: { [weak self] in self?.openSettings(initialTab: .extensions) },
                openSettings: { [weak self] in self?.openSettings(initialTab: .general) },
                openPermissions: { [weak self] in self?.openSettings(initialTab: .permissions) },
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
        guard ensureScreenRecordingPermission(featureName: mode.displayName) else { return }

        let targetState: AppSessionState = (mode == .manualScroll) ? .scrollingCapture : .capturing
        let controller = CaptureSessionController(
            mode: mode,
            settings: settings,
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
        let missing = ([extensionID] + extensionID.dependencies).filter { !extensionManager.isInstalled($0) }
        if !missing.isEmpty {
            let names = missing.map(\.displayName).joined(separator: "、")
            let alert = NSAlert()
            alert.messageText = "需要下载按需扩展模块"
            alert.informativeText = "「\(extensionID.displayName)」属于非核心按需下载扩展，当前尚未安装：\(names)。\n\n下载后将存放在独立扩展目录并采用隔离进程运行，不影响主程序体积与后台待机内存。"
            alert.alertStyle = .informational
            alert.addButton(withTitle: "前往扩展管理下载")
            alert.addButton(withTitle: "取消")

            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertFirstButtonReturn {
                openSettings(initialTab: .extensions)
            }
            return
        }

        guard ensureScreenRecordingPermission(featureName: extensionID.displayName) else { return }
        startScreenshotCapture(mode: extensionID == .ocr ? .quickOCR : .quickTranslate)
    }

    private func toggleRecordingFlow() {
        if sessionManager.state == .recording || sessionManager.state == .recordingPaused {
            recordingController?.stopRecording()
            return
        }

        guard ensureScreenRecordingPermission(featureName: "录制屏幕") else { return }

        let controller = RecordingSessionController(
            settings: settings,
            sessionManager: sessionManager,
            hotkeyManager: hotkeyManager,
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

        let alert = NSAlert()
        alert.messageText = "视频裁剪模块已就绪（骨架阶段）"
        alert.informativeText = "已选中视频：\(url.lastPathComponent)\nPhase 2 将在此接入原生 AVFoundation 胶片时间轴无损裁剪窗口。"
        alert.runModal()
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
