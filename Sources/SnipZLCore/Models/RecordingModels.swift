import CoreGraphics
import Foundation

/// Four-state audio capture configuration (0 virtual audio drivers, native macOS 15+ ScreenCaptureKit).
public struct AudioCaptureSelection: Codable, Sendable, Equatable {
    public var captureMicrophone: Bool
    public var captureSystemAudio: Bool
    public var microphoneDeviceID: String?
    /// When recording a single window, optionally restrict system audio capture to only that window's owning app.
    public var captureWindowAppAudioOnly: Bool
    public var separateAudioTracks: Bool

    public init(
        captureMicrophone: Bool = false,
        captureSystemAudio: Bool = true,
        microphoneDeviceID: String? = nil,
        captureWindowAppAudioOnly: Bool = false,
        separateAudioTracks: Bool = false
    ) {
        self.captureMicrophone = captureMicrophone
        self.captureSystemAudio = captureSystemAudio
        self.microphoneDeviceID = microphoneDeviceID
        self.captureWindowAppAudioOnly = captureWindowAppAudioOnly
        self.separateAudioTracks = separateAudioTracks
    }

    private enum CodingKeys: String, CodingKey {
        case captureMicrophone
        case captureSystemAudio
        case microphoneDeviceID
        case captureWindowAppAudioOnly
        case separateAudioTracks
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.captureMicrophone = try container.decodeIfPresent(Bool.self, forKey: .captureMicrophone) ?? false
        self.captureSystemAudio = try container.decodeIfPresent(Bool.self, forKey: .captureSystemAudio) ?? true
        self.microphoneDeviceID = try container.decodeIfPresent(String.self, forKey: .microphoneDeviceID)
        self.captureWindowAppAudioOnly = try container.decodeIfPresent(Bool.self, forKey: .captureWindowAppAudioOnly) ?? false
        self.separateAudioTracks = try container.decodeIfPresent(Bool.self, forKey: .separateAudioTracks) ?? false
    }

    public var modeSummary: String {
        switch (captureMicrophone, captureSystemAudio) {
        case (false, false): return "静音"
        case (true, false): return "仅麦克风"
        case (false, true): return "仅媒体声音"
        case (true, true): return separateAudioTracks ? "麦克风 + 媒体声音（双音轨）" : "麦克风 + 媒体声音"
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
        case .h264: return "H.264（兼容性最佳）"
        case .hevc: return "HEVC / H.265（体积更小）"
        }
    }
}

public enum RecordingContainer: String, Codable, Sendable, CaseIterable, Identifiable {
    case mp4
    case mov

    public var id: String { rawValue }

    public var fileExtension: String { rawValue }

    public var displayName: String {
        switch self {
        case .mp4: return "MP4（通用推荐）"
        case .mov: return "MOV（QuickTime 原生）"
        }
    }
}

public enum RecordingAspectRatio: String, Codable, Sendable, CaseIterable, Identifiable {
    case free
    case ratio16x9
    case ratio4x3
    case ratio1x1

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .free: return "自由比例"
        case .ratio16x9: return "16:9"
        case .ratio4x3: return "4:3"
        case .ratio1x1: return "1:1"
        }
    }

    /// Width-to-height ratio, or `nil` for unconstrained dragging.
    public var widthToHeightRatio: CGFloat? {
        switch self {
        case .free: return nil
        case .ratio16x9: return 16.0 / 9.0
        case .ratio4x3: return 4.0 / 3.0
        case .ratio1x1: return 1.0
        }
    }
}

/// Persisted last custom recording region for fast one-click reuse.
public struct SavedRecordingRegion: Codable, Sendable, Equatable {
    public let displayID: UInt32
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(displayID: CGDirectDisplayID, rect: CGRect) {
        self.displayID = displayID
        self.x = rect.origin.x
        self.y = rect.origin.y
        self.width = rect.size.width
        self.height = rect.size.height
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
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
    public var container: RecordingContainer
    public var showsCursor: Bool
    public var countdownSeconds: Int

    public init(
        target: RecordingTarget,
        audio: AudioCaptureSelection = AudioCaptureSelection(),
        frameRate: RecordingFrameRate = .fps60,
        codec: RecordingCodec = .h264,
        container: RecordingContainer = .mp4,
        showsCursor: Bool = true,
        countdownSeconds: Int = 3
    ) {
        self.target = target
        self.audio = audio
        self.frameRate = frameRate
        self.codec = codec
        self.container = container
        self.showsCursor = showsCursor
        self.countdownSeconds = countdownSeconds
    }
}
