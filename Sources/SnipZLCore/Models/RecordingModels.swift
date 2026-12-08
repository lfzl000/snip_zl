import CoreGraphics
import Foundation

/// Four-state audio capture configuration (0 virtual audio drivers, native macOS 15+ ScreenCaptureKit).
public struct AudioCaptureSelection: Codable, Sendable, Equatable {
    public var captureMicrophone: Bool
    public var captureSystemAudio: Bool
    public var microphoneDeviceID: String?

    public init(
        captureMicrophone: Bool = false,
        captureSystemAudio: Bool = true,
        microphoneDeviceID: String? = nil
    ) {
        self.captureMicrophone = captureMicrophone
        self.captureSystemAudio = captureSystemAudio
        self.microphoneDeviceID = microphoneDeviceID
    }

    public var modeSummary: String {
        switch (captureMicrophone, captureSystemAudio) {
        case (false, false): return "静音"
        case (true, false): return "仅麦克风"
        case (false, true): return "仅媒体声音"
        case (true, true): return "麦克风 + 媒体声音"
        }
    }
}

public enum RecordingFrameRate: Int, Codable, Sendable, CaseIterable, Identifiable {
    case fps30 = 30
    case fps60 = 60

    public var id: Int { rawValue }
    public var displayName: String { "\(rawValue) fps" }
}

public enum RecordingCodec: String, Codable, Sendable, CaseIterable, Identifiable {
    case h264
    case hevc

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .h264: return "H.264 (MP4，兼容性最佳)"
        case .hevc: return "HEVC / H.265 (体积更小)"
        }
    }
}

public enum PostRecordingAction: String, Codable, Sendable, CaseIterable, Identifiable {
    case openTrimmer
    case saveDirectly

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openTrimmer: return "打开视频裁剪窗口"
        case .saveDirectly: return "直接保存到默认目录"
        }
    }
}

public enum RecordingTarget: Sendable, Equatable {
    case region(displayID: CGDirectDisplayID, rect: CGRect)
    case window(windowID: CGWindowID)
    case display(displayID: CGDirectDisplayID)
}

public struct RecordingConfig: Sendable, Equatable {
    public var target: RecordingTarget
    public var audio: AudioCaptureSelection
    public var frameRate: RecordingFrameRate
    public var codec: RecordingCodec
    public var showsCursor: Bool
    public var countdownSeconds: Int

    public init(
        target: RecordingTarget,
        audio: AudioCaptureSelection = AudioCaptureSelection(),
        frameRate: RecordingFrameRate = .fps60,
        codec: RecordingCodec = .h264,
        showsCursor: Bool = true,
        countdownSeconds: Int = 3
    ) {
        self.target = target
        self.audio = audio
        self.frameRate = frameRate
        self.codec = codec
        self.showsCursor = showsCursor
        self.countdownSeconds = countdownSeconds
    }
}
