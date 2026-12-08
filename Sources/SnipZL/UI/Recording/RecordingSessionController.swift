import AppKit
import SnipZLCore

/// Ephemeral screen recording & post-recording trimmer coordinator (Phase 1 skeleton).
/// Ensures ScreenCaptureKit streams and AVAssetWriter handles are released completely on exit.
@MainActor
final class RecordingSessionController {
    private let settings: AppSettings
    private let sessionManager: SessionManager
    private let hotkeyManager: GlobalHotkeyManager
    private let onFinished: () -> Void

    init(
        settings: AppSettings,
        sessionManager: SessionManager,
        hotkeyManager: GlobalHotkeyManager,
        onFinished: @escaping () -> Void
    ) {
        self.settings = settings
        self.sessionManager = sessionManager
        self.hotkeyManager = hotkeyManager
        self.onFinished = onFinished
    }

    func beginSelection() {
        let alert = NSAlert()
        alert.messageText = "已进入录屏准备会话"
        alert.informativeText = """
        音频模式：\(settings.recordingAudio.modeSummary)
        画质参数：\(settings.recordingFrameRate.displayName) · \(settings.recordingCodec.displayName)
        录前倒计时：\(settings.recordingCountdown) 秒

        Phase 2 将在此接入录屏框选面板、macOS 15 原生 ScreenCaptureKit 音视频采集与 AVFoundation 裁剪器。
        """
        alert.addButton(withTitle: "模拟开始录制")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)

        if alert.runModal() == .alertFirstButtonReturn {
            hotkeyManager.setRecordingActive(true)
            sessionManager.transition(to: .recording)
        } else {
            onFinished()
        }
    }

    func togglePause() {
        switch sessionManager.state {
        case .recording:
            sessionManager.transition(to: .recordingPaused)
        case .recordingPaused:
            sessionManager.transition(to: .recording)
        default:
            break
        }
    }

    func stopRecording() {
        hotkeyManager.setRecordingActive(false)
        onFinished()
    }

    func teardown() {
        hotkeyManager.setRecordingActive(false)
    }
}
