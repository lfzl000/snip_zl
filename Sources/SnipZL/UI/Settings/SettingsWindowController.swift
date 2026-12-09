import AppKit
import SnipZLCore
import SwiftUI

enum SettingsTab: String, Hashable, CaseIterable, Identifiable {
    case general
    case shortcuts
    case capture
    case recording
    case extensions
    case permissions

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "通用"
        case .shortcuts: return "快捷键"
        case .capture: return "截图"
        case .recording: return "录屏"
        case .extensions: return "扩展与资源"
        case .permissions: return "权限与关于"
        }
    }

    var symbolName: String {
        switch self {
        case .general: return "gearshape"
        case .shortcuts: return "keyboard"
        case .capture: return "camera.viewfinder"
        case .recording: return "record.circle"
        case .extensions: return "puzzlepiece.extension"
        case .permissions: return "checkmark.shield"
        }
    }
}

@MainActor
final class SettingsNavigationState: ObservableObject {
    @Published var selectedTab: SettingsTab

    init(initialTab: SettingsTab) {
        self.selectedTab = initialTab
    }
}

/// Ephemeral Settings window controller: completely destroys its SwiftUI hosting hierarchy on close.
@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let navState: SettingsNavigationState
    private let onClose: () -> Void

    init(
        initialTab: SettingsTab,
        settings: AppSettings,
        hotkeyManager: GlobalHotkeyManager,
        extensionManager: ExtensionManager,
        onClose: @escaping () -> Void
    ) {
        self.navState = SettingsNavigationState(initialTab: initialTab)
        self.onClose = onClose

        let rootView = SettingsView(
            navState: navState,
            settings: settings,
            hotkeyManager: hotkeyManager,
            extensionManager: extensionManager
        )
        let hostingController = NSHostingController(rootView: rootView)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 540),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: true
        )
        window.title = "SnipZL 偏好设置"
        window.contentViewController = hostingController
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func selectTab(_ tab: SettingsTab) {
        navState.selectedTab = tab
    }

    func windowWillClose(_ notification: Notification) {
        // Detach SwiftUI hosting controller immediately so zero view memory remains in idle state.
        window?.contentViewController = nil
        onClose()
    }
}
