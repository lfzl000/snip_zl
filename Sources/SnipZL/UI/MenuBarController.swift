import AppKit
import Combine
import SnipZLCore

/// Ultra-lightweight menu bar status item built on demand via `NSMenuDelegate` (zero polling timers).
@MainActor
final class MenuBarController: NSObject, NSMenuDelegate {
    struct Actions {
        let captureArea: () -> Void
        let scrollCapture: () -> Void
        let quickOCR: () -> Void
        let quickTranslate: () -> Void
        let toggleRecording: () -> Void
        let openVideoTrimmer: () -> Void
        let openExtensions: () -> Void
        let openSettings: () -> Void
        let openPermissions: () -> Void
        let cancelCurrentSession: () -> Void
        let toggleLaunchAtLogin: () -> Void
        let quitApp: () -> Void
    }

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let sessionManager: SessionManager
    private let hotkeyManager: GlobalHotkeyManager
    private let extensionManager: ExtensionManager
    private let actions: Actions
    private var cancellables: Set<AnyCancellable> = []

    init(
        sessionManager: SessionManager,
        hotkeyManager: GlobalHotkeyManager,
        extensionManager: ExtensionManager,
        actions: Actions
    ) {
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
                self?.updateStatusIcon(for: newState)
            }
            .store(in: &cancellables)
    }

    private func updateStatusIcon(for state: AppSessionState) {
        guard let button = statusItem.button else { return }

        switch state {
        case .recording:
            button.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "录屏中")
            button.contentTintColor = .systemRed
            button.title = " REC"
        case .recordingPaused:
            button.image = NSImage(systemSymbolName: "pause.circle.fill", accessibilityDescription: "录屏已暂停")
            button.contentTintColor = .systemOrange
            button.title = " 暂停"
        case .scrollingCapture:
            button.image = NSImage(systemSymbolName: "arrow.up.and.down.text.horizontal", accessibilityDescription: "滚动截图中")
            button.contentTintColor = .controlAccentColor
            button.title = ""
        default:
            let image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "SnipZL")
            image?.isTemplate = true
            button.image = image
            button.contentTintColor = nil
            button.title = ""
        }
    }

    // MARK: - NSMenuDelegate (Lazy menu population only when clicked)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        if sessionManager.state != .idle && sessionManager.state != .settingsOpen {
            let label = (sessionManager.state == .recording || sessionManager.state == .recordingPaused)
                ? "停止当前录屏（\(sessionManager.state.displayName)）"
                : "取消当前操作（\(sessionManager.state.displayName)）"
            addMenuItem(
                title: label,
                action: (sessionManager.state == .recording || sessionManager.state == .recordingPaused)
                    ? #selector(handleToggleRecording)
                    : #selector(handleCancelCurrentSession)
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

        let ocrSuffix = extensionManager.isInstalled(.ocr) ? "" : "（按需下载）"
        addMenuItem(
            title: "文字提取 OCR\(ocrSuffix)",
            action: #selector(handleQuickOCR),
            shortcutHint: hotkeyManager.binding(for: .quickOCR)?.displayString
        )

        let translateSuffix = extensionManager.isInstalled(.translate) ? "" : "（按需下载）"
        addMenuItem(
            title: "截图翻译\(translateSuffix)",
            action: #selector(handleQuickTranslate),
            shortcutHint: hotkeyManager.binding(for: .quickTranslate)?.displayString
        )

        menu.addItem(.separator())

        let isRecording = (sessionManager.state == .recording || sessionManager.state == .recordingPaused)
        addMenuItem(
            title: isRecording ? "停止录制屏幕" : "录制屏幕",
            action: #selector(handleToggleRecording),
            shortcutHint: hotkeyManager.binding(for: .toggleRecording)?.displayString
        )

        addMenuItem(title: "打开本地视频裁剪…", action: #selector(handleOpenVideoTrimmer))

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
    @objc private func handleOpenVideoTrimmer() { actions.openVideoTrimmer() }
    @objc private func handleOpenExtensions() { actions.openExtensions() }
    @objc private func handleOpenSettings() { actions.openSettings() }
    @objc private func handleOpenPermissions() { actions.openPermissions() }
    @objc private func handleCancelCurrentSession() { actions.cancelCurrentSession() }
    @objc private func handleToggleLaunchAtLogin() { actions.toggleLaunchAtLogin() }
    @objc private func handleQuit() { actions.quitApp() }
}
