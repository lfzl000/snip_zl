import AppKit
import Combine
import SnipZLCore

/// Ultra-lightweight menu bar status item built on demand via `NSMenuDelegate` (zero idle polling timers).
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    struct Actions {
        let captureArea: () -> Void
        let scrollCapture: () -> Void
        let quickOCR: () -> Void
        let quickTranslate: () -> Void
        let toggleRecording: () -> Void
        let togglePauseRecording: () -> Void
        let discardRecording: () -> Void
        let openVideoTrimmer: () -> Void
        let openRecentRecordingTrimmer: (URL) -> Void
        let openExtensions: () -> Void
        let openSettings: () -> Void
        let openPermissions: () -> Void
        let cancelCurrentSession: () -> Void
        let toggleLaunchAtLogin: () -> Void
        let quitApp: () -> Void
    }

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let settings: AppSettings
    private let sessionManager: SessionManager
    private let hotkeyManager: GlobalHotkeyManager
    private let extensionManager: ExtensionManager
    private let actions: Actions
    private var cancellables: Set<AnyCancellable> = []
    private var recordingElapsedSeconds: Int = 0
    private var recentRecordingURL: URL?

    init(
        settings: AppSettings,
        sessionManager: SessionManager,
        hotkeyManager: GlobalHotkeyManager,
        extensionManager: ExtensionManager,
        actions: Actions
    ) {
        self.settings = settings
        self.sessionManager = sessionManager
        self.hotkeyManager = hotkeyManager
        self.extensionManager = extensionManager
        self.actions = actions
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        menu.delegate = self
        statusItem.menu = menu
        updateStatusIcon(for: sessionManager.state)

        sessionManager.$state
            .sink { [weak self] newState in
                guard let self else { return }
                if newState != .recording && newState != .recordingPaused {
                    self.recordingElapsedSeconds = 0
                }
                self.updateStatusIcon(for: newState)
            }
            .store(in: &cancellables)

        settings.$menuBarIconStyle
            .sink { [weak self] _ in
                guard let self else { return }
                self.updateStatusIcon(for: self.sessionManager.state)
            }
            .store(in: &cancellables)
    }

    /// Pushes live recording duration from `RecordingSessionController` to the menu bar readout (`● 01:24`).
    func updateRecordingElapsedSeconds(_ seconds: Int) {
        recordingElapsedSeconds = max(0, seconds)
        if sessionManager.state == .recording || sessionManager.state == .recordingPaused {
            updateStatusIcon(for: sessionManager.state)
        }
    }

    private func formattedElapsed(_ seconds: Int) -> String {
        String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }

    private func updateStatusIcon(for state: AppSessionState) {
        guard let button = statusItem.button else { return }

        switch state {
        case .recording:
            button.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "录屏中")
            button.contentTintColor = .systemRed
            button.title = " \(formattedElapsed(recordingElapsedSeconds))"
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        case .recordingPaused:
            button.image = NSImage(systemSymbolName: "pause.circle.fill", accessibilityDescription: "录屏已暂停")
            button.contentTintColor = .systemOrange
            button.title = " \(formattedElapsed(recordingElapsedSeconds))"
            button.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        case .scrollingCapture:
            button.image = NSImage(systemSymbolName: "arrow.up.and.down.text.horizontal", accessibilityDescription: "滚动截图中")
            button.contentTintColor = .controlAccentColor
            button.title = " 滚动中"
            button.font = .systemFont(ofSize: 12, weight: .medium)
        default:
            let symbolName = settings.menuBarIconStyle.symbolName
            let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "SnipZL")
            image?.isTemplate = true
            button.image = image
            button.contentTintColor = nil
            button.title = ""
        }
    }

    // MARK: - NSMenuDelegate (Lazy menu population only when clicked)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let isRecording = (sessionManager.state == .recording || sessionManager.state == .recordingPaused)

        if isRecording {
            let pauseTitle = sessionManager.state == .recordingPaused ? "继续录屏" : "暂停录屏"
            addMenuItem(
                title: pauseTitle,
                action: #selector(handleTogglePauseRecording),
                shortcutHint: hotkeyManager.binding(for: .pauseRecording)?.displayString
            )
            addMenuItem(
                title: "停止录屏（\(formattedElapsed(recordingElapsedSeconds))）",
                action: #selector(handleToggleRecording),
                shortcutHint: hotkeyManager.binding(for: .toggleRecording)?.displayString
            )
            addMenuItem(
                title: "取消并丢弃当前录屏",
                action: #selector(handleDiscardRecording)
            )
            menu.addItem(.separator())
        } else if sessionManager.state != .idle && sessionManager.state != .settingsOpen {
            addMenuItem(
                title: "终止当前操作（\(sessionManager.state.displayName)）",
                action: #selector(handleCancelCurrentSession)
            )
            menu.addItem(.separator())
        }

        addMenuItem(
            title: "区域 / 窗口截图",
            action: #selector(handleCaptureArea),
            shortcutHint: hotkeyManager.binding(for: .captureArea)?.displayString
        )

        addMenuItem(
            title: "滚动截图",
            action: #selector(handleScrollCapture),
            shortcutHint: hotkeyManager.binding(for: .scrollCapture)?.displayString
        )

        if settings.isExtensionEnabled(.ocr) {
            let ocrInstalled = extensionManager.isInstalled(.ocr)
            let ocrSuffix = ocrInstalled ? "" : "（未安装）"
            addMenuItem(
                title: "文字提取 OCR\(ocrSuffix)",
                action: #selector(handleQuickOCR),
                shortcutHint: ocrInstalled ? hotkeyManager.binding(for: .quickOCR)?.displayString : nil
            )
        }

        if settings.isExtensionEnabled(.translate) {
            let translateInstalled = extensionManager.isInstalled(.translate)
            let translateSuffix = translateInstalled ? "" : "（未安装）"
            addMenuItem(
                title: "截图翻译\(translateSuffix)",
                action: #selector(handleQuickTranslate),
                shortcutHint: translateInstalled ? hotkeyManager.binding(for: .quickTranslate)?.displayString : nil
            )
        }

        menu.addItem(.separator())

        if !isRecording {
            addMenuItem(
                title: "录制屏幕",
                action: #selector(handleToggleRecording),
                shortcutHint: hotkeyManager.binding(for: .toggleRecording)?.displayString
            )
        }

        addMenuItem(title: "打开本地视频裁剪…", action: #selector(handleOpenVideoTrimmer))

        // On-demand check for any uncleaned temporary recording for quick recovery (PRD §4.1.2)
        recentRecordingURL = isRecording ? nil : TempCacheManager.inspect().latestUnfinishedRecordingURL
        if let recent = recentRecordingURL {
            addMenuItem(
                title: "恢复最近未保存录屏（\(recent.lastPathComponent)）",
                action: #selector(handleOpenRecentRecording)
            )
        }

        menu.addItem(.separator())

        addMenuItem(title: "扩展与资源管理…", action: #selector(handleOpenExtensions))

        let settingsTitle = hotkeyManager.failedHotkeyCount > 0
            ? "偏好设置…（\(hotkeyManager.failedHotkeyCount) 个热键冲突）"
            : "偏好设置…"
        let settingsItem = NSMenuItem(title: settingsTitle, action: #selector(handleOpenSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let launchItem = NSMenuItem(
            title: "开机自启动",
            action: #selector(handleToggleLaunchAtLogin),
            keyEquivalent: ""
        )
        launchItem.target = self
        launchItem.state = LaunchAtLoginManager.isEnabled ? .on : .off
        menu.addItem(launchItem)

        let memText = MemoryFootprintMonitor.currentSample()?.formattedPhysicalFootprint ?? "--"
        addMenuItem(
            title: "权限与关于（当前内存 \(memText)）",
            action: #selector(handleOpenPermissions)
        )

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 SnipZL", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func addMenuItem(title: String, action: Selector, shortcutHint: String? = nil) {
        let displayTitle: String
        if let shortcutHint, !shortcutHint.isEmpty {
            displayTitle = "\(title)   \(shortcutHint)"
        } else {
            displayTitle = title
        }
        let item = NSMenuItem(title: displayTitle, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    // MARK: - Objective-C Selectors

    @objc private func handleCaptureArea() { actions.captureArea() }
    @objc private func handleScrollCapture() { actions.scrollCapture() }
    @objc private func handleQuickOCR() { actions.quickOCR() }
    @objc private func handleQuickTranslate() { actions.quickTranslate() }
    @objc private func handleToggleRecording() { actions.toggleRecording() }
    @objc private func handleTogglePauseRecording() { actions.togglePauseRecording() }
    @objc private func handleDiscardRecording() { actions.discardRecording() }
    @objc private func handleOpenVideoTrimmer() { actions.openVideoTrimmer() }
    @objc private func handleOpenRecentRecording() {
        if let url = recentRecordingURL {
            actions.openRecentRecordingTrimmer(url)
        }
    }
    @objc private func handleOpenExtensions() { actions.openExtensions() }
    @objc private func handleOpenSettings() { actions.openSettings() }
    @objc private func handleOpenPermissions() { actions.openPermissions() }
    @objc private func handleCancelCurrentSession() { actions.cancelCurrentSession() }
    @objc private func handleToggleLaunchAtLogin() { actions.toggleLaunchAtLogin() }
    @objc private func handleQuit() { actions.quitApp() }
}
