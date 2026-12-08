import Foundation

/// Single-active-session state machine enforcing strict ephemeral resource lifetimes.
public enum AppSessionState: String, Sendable, Equatable, CaseIterable {
    case idle
    case capturing
    case scrollingCapture
    case recordSelecting
    case recording
    case recordingPaused
    case videoTrimming
    case settingsOpen

    /// Whether the application is currently in an active capture or recording workflow.
    public var isCaptureOrRecordingActive: Bool {
        switch self {
        case .capturing, .scrollingCapture, .recordSelecting, .recording, .recordingPaused, .videoTrimming:
            return true
        case .idle, .settingsOpen:
            return false
        }
    }

    public var displayName: String {
        switch self {
        case .idle: return "待机"
        case .capturing: return "截图中"
        case .scrollingCapture: return "滚动截图中"
        case .recordSelecting: return "准备录屏"
        case .recording: return "录屏中"
        case .recordingPaused: return "录屏已暂停"
        case .videoTrimming: return "视频裁剪中"
        case .settingsOpen: return "偏好设置"
        }
    }
}
