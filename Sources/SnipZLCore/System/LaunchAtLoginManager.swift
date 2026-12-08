import Foundation
import ServiceManagement

/// Thin wrapper over native `SMAppService.mainApp` for zero-daemon Launch at Login.
public enum LaunchAtLoginManager {
    public static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    public static var statusDescription: String {
        switch SMAppService.mainApp.status {
        case .enabled:
            return "已启用"
        case .requiresApproval:
            return "需要在「系统设置 > 登录项」中允许"
        case .notRegistered, .notFound:
            return "未启用"
        @unknown default:
            return "未知状态"
        }
    }

    public static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}
