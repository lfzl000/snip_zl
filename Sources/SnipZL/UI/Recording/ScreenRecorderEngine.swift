import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit
import SnipZLCore

enum ScreenRecorderError: LocalizedError {
    case insufficientDiskSpace(availableMB: Int)
    case targetNotFound
    case writerSetupFailed(String)

    var errorDescription: String? {
        switch self {
        case .insufficientDiskSpace(let mb):
            return "磁盘剩余空间不足（仅剩 \(mb) MB，至少需要 500 MB 才能开始录屏）。"
        case .targetNotFound:
            return "找不到选定的录屏目标（显示器或窗口已关闭）。"
        case .writerSetupFailed(let detail):
            return "初始化视频编码器失败：\(detail)"
        }
    }
}

/// Hardware-accelerated, streaming ScreenCaptureKit + AVAssetWriter recorder (zero virtual audio drivers).
/// Runs encoding strictly on a dedicated serial queue to keep memory flat (≤ 90 MB) over long recordings.
final class ScreenRecorderEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let config: RecordingConfig
    private let outputURL: URL
    private let pixelSize: CGSize
    private let sourceRectLocalFlipped: CGRect?

    private let mediaQueue = DispatchQueue(label: "com.snipzl.recorder.media", qos: .userInitiated)
    private let audioMixer = AudioSampleMixer(sampleRate: 48_000)

    private var stream: SCStream?
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?

    private var hasStartedSession = false
    private var isPaused = false
    private var pauseStartTime: CMTime?
    private var totalPausedDuration: CMTime = .zero
    private var lastVideoPTS: CMTime = .invalid
    private var isFinishing = false

    var onUnexpectedError: (@Sendable (Error) -> Void)?

    init(
        config: RecordingConfig,
        outputURL: URL,
        pixelSize: CGSize,
        sourceRectLocalFlipped: CGRect?
    ) {
        self.config = config
        self.outputURL = outputURL
        // VideoToolbox requires even pixel dimensions
        self.pixelSize = CGSize(
            width: CGFloat(max(2, Int(pixelSize.width.rounded()) & ~1)),
            height: CGFloat(max(2, Int(pixelSize.height.rounded()) & ~1))
        )
        self.sourceRectLocalFlipped = sourceRectLocalFlipped
        super.init()
    }

    func start() async throws {
        try checkDiskSpace(minimumMB: 500)

        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownApps = shareable.applications.filter { $0.processID == ownPID }

        let filter: SCContentFilter
        switch config.target {
        case .display(let displayID), .region(let displayID, _):
            guard let scDisplay = shareable.displays.first(where: { $0.displayID == displayID }) else {
                throw ScreenRecorderError.targetNotFound
            }
            filter = SCContentFilter(display: scDisplay, excludingApplications: ownApps, exceptingWindows: [])

        case .window(let windowID):
            guard let scWindow = shareable.windows.first(where: { $0.windowID == windowID }) else {
                throw ScreenRecorderError.targetNotFound
            }
            filter = SCContentFilter(desktopIndependentWindow: scWindow)
        }

        try setupAssetWriter()

        let streamConfig = SCStreamConfiguration()
        streamConfig.width = Int(pixelSize.width)
        streamConfig.height = Int(pixelSize.height)
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.frameRate.rawValue))
        streamConfig.queueDepth = 5
        streamConfig.showsCursor = config.showsCursor
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA

        if let src = sourceRectLocalFlipped {
            streamConfig.sourceRect = src
        }

        // Four-state native audio configuration (macOS 15+ ScreenCaptureKit, zero virtual audio drivers)
        streamConfig.capturesAudio = config.audio.captureSystemAudio
        streamConfig.excludesCurrentProcessAudio = true
        streamConfig.captureMicrophone = config.audio.captureMicrophone
        if config.audio.captureMicrophone, let micID = config.audio.microphoneDeviceID, !micID.isEmpty {
            streamConfig.microphoneCaptureDeviceID = micID
        }
        streamConfig.sampleRate = 48_000
        streamConfig.channelCount = 2

        let scStream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: mediaQueue)
        if config.audio.captureSystemAudio {
            try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: mediaQueue)
        }
        if config.audio.captureMicrophone {
            try scStream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: mediaQueue)
        }

        stream = scStream
        try await scStream.startCapture()
    }

    func setPaused(_ paused: Bool) {
        mediaQueue.async { [weak self] in
            guard let self, self.isPaused != paused else { return }
            self.isPaused = paused
            if paused {
                self.pauseStartTime = self.lastVideoPTS.isValid ? self.lastVideoPTS : nil
            } else {
                // Resume offset will be computed cleanly upon the very next video frame
            }
        }
    }

    func stop() async -> URL? {
        let activeStream = stream
        stream = nil

        if let activeStream {
            try? await activeStream.stopCapture()
        }

        return await withCheckedContinuation { continuation in
            mediaQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                self.isFinishing = true
                self.videoInput?.markAsFinished()
                self.audioInput?.markAsFinished()

                guard let writer = self.assetWriter, self.hasStartedSession else {
                    self.releaseWriterResources()
                    continuation.resume(returning: nil)
                    return
                }

                let finishedURL = self.outputURL
                nonisolated(unsafe) let finishingWriter = writer
                finishingWriter.finishWriting { [weak self] in
                    let ok = (finishingWriter.status == .completed)
                    self?.releaseWriterResources()
                    continuation.resume(returning: ok ? finishedURL : nil)
                }
            }
        }
    }

    func cancelAndDiscard() async {
        let activeStream = stream
        stream = nil
        if let activeStream {
            try? await activeStream.stopCapture()
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            mediaQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                self.isFinishing = true
                self.assetWriter?.cancelWriting()
                self.releaseWriterResources()
                try? FileManager.default.removeItem(at: self.outputURL)
                continuation.resume()
            }
        }
    }

    // MARK: - AVAssetWriter Setup

    private func setupAssetWriter() throws {
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        // Fragmented MP4 every 10s guarantees crash safety even if interrupted unexpectedly
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
        writer.shouldOptimizeForNetworkUse = true

        let codecType: AVVideoCodecType = (config.codec == .hevc) ? .hevc : .h264
        let pixels = Double(pixelSize.width * pixelSize.height)
        let targetBitrate = max(3_000_000, min(20_000_000, Int(pixels * Double(config.frameRate.rawValue) * 0.08)))

        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: Int(pixelSize.width),
            AVVideoHeightKey: Int(pixelSize.height),
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: targetBitrate,
                AVVideoMaxKeyFrameIntervalKey: config.frameRate.rawValue * 2
            ]
        ]

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(vInput) else {
            throw ScreenRecorderError.writerSetupFailed("无法添加视频轨道")
        }
        writer.add(vInput)
        videoInput = vInput

        if config.audio.captureSystemAudio || config.audio.captureMicrophone {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000
            ]
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = true
            if writer.canAdd(aInput) {
                writer.add(aInput)
                audioInput = aInput
            }
        }

        guard writer.startWriting() else {
            throw ScreenRecorderError.writerSetupFailed(writer.error?.localizedDescription ?? "未知写入错误")
        }
        assetWriter = writer
    }

    private func releaseWriterResources() {
        audioMixer.reset()
        videoInput = nil
        audioInput = nil
        assetWriter = nil
    }

    private func checkDiskSpace(minimumMB: Int) throws {
        let dir = outputURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let values = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let bytes = values.volumeAvailableCapacityForImportantUsage {
            let mb = Int(bytes / (1024 * 1024))
            if mb < minimumMB {
                throw ScreenRecorderError.insufficientDiskSpace(availableMB: mb)
            }
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isFinishing, sampleBuffer.isValid, let writer = assetWriter, writer.status == .writing else {
            return
        }

        if type == .screen {
            handleVideoSample(sampleBuffer, writer: writer)
        } else if type == .audio || type == .microphone {
            handleAudioSample(sampleBuffer, isMicrophone: type == .microphone)
        }
    }

    private func handleVideoSample(_ sampleBuffer: CMSampleBuffer, writer: AVAssetWriter) {
        // Skip idle/empty screen status frames (macOS ScreenCaptureKit sends status-only frames without image buffers)
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let frameStatus = SCFrameStatus(rawValue: statusRaw),
              frameStatus == .complete,
              CMSampleBufferGetImageBuffer(sampleBuffer) != nil else {
            return
        }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard rawPTS.isValid else { return }

        if isPaused {
            if pauseStartTime == nil {
                pauseStartTime = rawPTS
            }
            return
        }

        if let pauseStart = pauseStartTime {
            let delta = CMTimeSubtract(rawPTS, pauseStart)
            if delta.seconds > 0 {
                totalPausedDuration = CMTimeAdd(totalPausedDuration, delta)
            }
            pauseStartTime = nil
        }

        let adjustedPTS = CMTimeSubtract(rawPTS, totalPausedDuration)
        lastVideoPTS = rawPTS

        if !hasStartedSession {
            writer.startSession(atSourceTime: adjustedPTS)
            hasStartedSession = true
        }

        guard let videoInput, videoInput.isReadyForMoreMediaData else { return }

        if totalPausedDuration == .zero {
            videoInput.append(sampleBuffer)
        } else if let shifted = shiftSampleTiming(sampleBuffer, by: CMTimeMultiply(totalPausedDuration, multiplier: -1)) {
            videoInput.append(shifted)
        }
    }

    private func handleAudioSample(_ sampleBuffer: CMSampleBuffer, isMicrophone: Bool) {
        guard hasStartedSession, !isPaused, let audioInput, audioInput.isReadyForMoreMediaData else {
            return
        }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let adjustedPTS = CMTimeSubtract(rawPTS, totalPausedDuration)
        let bothEnabled = config.audio.captureSystemAudio && config.audio.captureMicrophone

        if let mixed = audioMixer.ingest(
            sampleBuffer: sampleBuffer,
            isMicrophone: isMicrophone,
            adjustedPTS: adjustedPTS,
            bothStreamsEnabled: bothEnabled
        ) {
            audioInput.append(mixed)
        }
    }

    private func shiftSampleTiming(_ sampleBuffer: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        guard count > 0 else { return nil }

        var timingInfo = [CMSampleTimingInfo](repeating: .invalid, count: Int(count))
        CMSampleBufferGetSampleTimingInfoArray(
            sampleBuffer,
            entryCount: count,
            arrayToFill: &timingInfo,
            entriesNeededOut: &count
        )

        for i in 0..<Int(count) {
            if timingInfo[i].presentationTimeStamp.isValid {
                timingInfo[i].presentationTimeStamp = CMTimeAdd(timingInfo[i].presentationTimeStamp, offset)
            }
            if timingInfo[i].decodeTimeStamp.isValid {
                timingInfo[i].decodeTimeStamp = CMTimeAdd(timingInfo[i].decodeTimeStamp, offset)
            }
        }

        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: count,
            sampleTimingArray: &timingInfo,
            sampleBufferOut: &copy
        )
        return status == noErr ? copy : nil
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        if !isFinishing {
            onUnexpectedError?(error)
        }
    }
}
