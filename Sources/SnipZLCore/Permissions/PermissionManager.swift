import AVFoundation
import CoreGraphics
import Foundation

/// Minimal permission model: only Screen Recording (core) and Microphone (on-demand).
/// Accessibility permission is intentionally NEVER requested.
public enum SystemPermissionKind: String, Sendable, CaseIterable, Identifiable {
    case screenRecording
    case microphone

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .screenRecording: return "屏幕与系统音频录制"
        case .microphone: return "麦克风"
        }
    }

    public var usageSummary: String {
        switch self {
        case .screenRecording:
            return "核心必需：用于区域/窗口截图、手动滚动截图、录屏以及免驱动系统媒体声音采集。"
        case .microphone:
            return "按需申请：仅在您开启录屏「麦克风」开关时用于采集旁白音频。"
        }
    }

    public var systemSettingsURL: URL? {
        switch self {
        case .screenRecording:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        case .microphone:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        }
    }
}

public enum PermissionAuthorizationStatus: String, Sendable, Equatable {
    case authorized
    case notDetermined
    case denied

    public var displayName: String {
        switch self {
        case .authorized: return "已授权"
        case .notDetermined: return "未请求"
        case .denied: return "未授权"
        }
    }

    public var isAuthorized: Bool {
        self == .authorized
    }
}

public struct PermissionSnapshot: Sendable, Equatable {
    public let screenRecording: PermissionAuthorizationStatus
    public let microphone: PermissionAuthorizationStatus

    public init(
        screenRecording: PermissionAuthorizationStatus,
        microphone: PermissionAuthorizationStatus
    ) {
        self.screenRecording = screenRecording
        self.microphone = microphone
    }
}

/// Checks and requests minimal macOS permissions on demand without background polling.
public enum PermissionManager {
    public static func currentSnapshot() -> PermissionSnapshot {
        PermissionSnapshot(
            screenRecording: screenRecordingStatus(),
            microphone: microphoneStatus()
        )
    }

    /// Non-prompting check for Screen & System Audio Recording access.
    public static func screenRecordingStatus() -> PermissionAuthorizationStatus {
        CGPreflightScreenCaptureAccess() ? .authorized : .denied
    }

    /// Requests Screen Recording permission (registers the app in System Settings).
    @discardableResult
    public static func requestScreenRecordingAccess() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// Non-prompting check for Microphone access.
    public static func microphoneStatus() -> PermissionAuthorizationStatus {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return .authorized
        case .notDetermined:
            return .notDetermined
        case .denied, .restricted:
            return .denied
        @unknown default:
            return .denied
        }
    }

    /// Requests Microphone permission on demand when the user turns on mic capture.
    public static func requestMicrophoneAccess() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .audio)
    }
}
