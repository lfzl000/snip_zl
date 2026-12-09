import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit
import SnipZLCore

enum ScreenRecorderError: LocalizedError {
    case insufficientDiskSpace(availableMB: Int)
    case targetNotFound
    case writerSetupFailed(String)
    case writerFailed(String)

    var errorDescription: String? {
        switch self {
        case .insufficientDiskSpace(let mb):
            return "磁盘剩余空间不足（仅剩 \(mb) MB，至少需要 500 MB 才能开始录屏）。"
        case .targetNotFound:
            return "找不到选定的录屏目标（显示器或窗口已关闭）。"
        case .writerSetupFailed(let detail):
            return "初始化视频编码器失败：\(detail)"
        case .writerFailed(let detail):
            return "录屏写入失败：\(detail)"
        }
    }
}

/// Hardware-accelerated, streaming ScreenCaptureKit + AVAssetWriter recorder (zero virtual audio drivers).
/// Uses `AVAssetWriterInputPixelBufferAdaptor` and guarded state transitions so stopping NEVER deadlocks or crashes.
final class ScreenRecorderEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let config: RecordingConfig
    private let outputURL: URL
    private let pixelSize: CGSize
    private let sourceRectLocalFlipped: CGRect?

    private let mediaQueue = DispatchQueue(label: "com.snipzl.recorder.media", qos: .userInitiated)
    private let audioMixer = AudioSampleMixer(sampleRate: 48_000)
    private let microphoneTrackMixer = AudioSampleMixer(sampleRate: 48_000)

    private var stream: SCStream?
    private var currentStreamConfig: SCStreamConfiguration?
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?
    private var microphoneTrackInput: AVAssetWriterInput?
    private var diskMonitorTimer: DispatchSourceTimer?
    private var audioDisconnectObserver: NSObjectProtocol?
    private var activeMicDeviceID: String?
    private var activeMicCaptureEnabled: Bool

    private var hasStartedSession = false
    private var sessionStartPTS: CMTime = .invalid
    private var lastAppendedVideoPTS: CMTime = .invalid
    private var lastRawVideoPTS: CMTime = .invalid
    private var lastPixelBuffer: CVPixelBuffer?
    private var isPaused = false
    private var pauseStartTime: CMTime?
    private var totalPausedDuration: CMTime = .zero
    private var isFinishing = false
    private var didReportWriterFailure = false
    private var didTriggerLowDiskStop = false

    var onUnexpectedError: (@Sendable (Error) -> Void)?
    var onLowDiskSpaceAutoStop: (@Sendable (Int) -> Void)?
    var onAudioDeviceNotice: (@Sendable (String) -> Void)?

    init(
        config: RecordingConfig,
        outputURL: URL,
        pixelSize: CGSize,
        sourceRectLocalFlipped: CGRect?
    ) {
        self.config = config
        self.outputURL = outputURL
        self.activeMicDeviceID = config.audio.microphoneDeviceID
        self.activeMicCaptureEnabled = config.audio.captureMicrophone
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
        var resolvedSourceRect = sourceRectLocalFlipped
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
            if config.audio.captureSystemAudio,
               config.audio.captureWindowAppAudioOnly,
               let ownerApp = scWindow.owningApplication,
               let hostDisplay = shareable.displays.first(where: {
                   CGDisplayBounds($0.displayID).intersects(scWindow.frame)
               }) ?? shareable.displays.first {
                // Capture ONLY the target application's audio & target window region (PRD §4.9.1)
                let otherAppWindows = shareable.windows.filter {
                    $0.owningApplication?.processID == ownerApp.processID && $0.windowID != scWindow.windowID
                }
                filter = SCContentFilter(
                    display: hostDisplay,
                    including: [ownerApp],
                    exceptingWindows: otherAppWindows
                )
                let dispBounds = CGDisplayBounds(hostDisplay.displayID)
                let localWinRect = scWindow.frame
                    .offsetBy(dx: -dispBounds.origin.x, dy: -dispBounds.origin.y)
                    .intersection(CGRect(origin: .zero, size: dispBounds.size))
                if !localWinRect.isNull, localWinRect.width >= 20, localWinRect.height >= 20 {
                    resolvedSourceRect = localWinRect
                }
            } else {
                filter = SCContentFilter(desktopIndependentWindow: scWindow)
            }
        }

        try setupAssetWriter()

        let streamConfig = SCStreamConfiguration()
        streamConfig.width = Int(pixelSize.width)
        streamConfig.height = Int(pixelSize.height)
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(config.frameRate.rawValue))
        streamConfig.queueDepth = 5
        streamConfig.showsCursor = config.showsCursor
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.scalesToFit = true

        if let src = resolvedSourceRect {
            streamConfig.sourceRect = src
        }

        // Four-state native audio configuration (macOS 15+ ScreenCaptureKit, zero virtual audio drivers)
        streamConfig.capturesAudio = config.audio.captureSystemAudio
        streamConfig.excludesCurrentProcessAudio = true
        streamConfig.captureMicrophone = activeMicCaptureEnabled
        if activeMicCaptureEnabled, let micID = activeMicDeviceID, !micID.isEmpty {
            streamConfig.microphoneCaptureDeviceID = micID
        }
        streamConfig.sampleRate = 48_000
        streamConfig.channelCount = 2

        let scStream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        try scStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: mediaQueue)
        if config.audio.captureSystemAudio {
            try scStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: mediaQueue)
        }
        if activeMicCaptureEnabled {
            try scStream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: mediaQueue)
        }

        currentStreamConfig = streamConfig
        stream = scStream
        try await scStream.startCapture()
        startDiskSpaceWatchdog()
        installAudioHotplugMonitor()
    }

    func setPaused(_ paused: Bool) {
        mediaQueue.async { [weak self] in
            guard let self, self.isPaused != paused else { return }
            self.isPaused = paused
            if paused {
                self.pauseStartTime = self.lastRawVideoPTS.isValid ? self.lastRawVideoPTS : nil
            }
        }
    }

    /// Safely stops capture and finalizes the MP4/MOV file, guaranteed to ALWAYS resume and never deadlock.
    func stop() async -> URL? {
        stopRuntimeMonitors()
        let activeStream = stream
        stream = nil
        currentStreamConfig = nil

        if let activeStream {
            try? await activeStream.stopCapture()
        }

        final class OnceContinuationGate: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<URL?, Never>?

            init(_ continuation: CheckedContinuation<URL?, Never>) {
                self.continuation = continuation
            }

            func resumeOnce(_ result: URL?) {
                lock.lock()
                let cont = continuation
                continuation = nil
                lock.unlock()
                cont?.resume(returning: result)
            }
        }

        return await withCheckedContinuation { continuation in
            let gate = OnceContinuationGate(continuation)

            // Safety timeout guarantees caller NEVER hangs forever even if AVAssetWriter stalls
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 6.0) {
                gate.resumeOnce(nil)
            }

            mediaQueue.async { [weak self] in
                guard let self else {
                    gate.resumeOnce(nil)
                    return
                }
                self.isFinishing = true

                guard let writer = self.assetWriter else {
                    self.releaseWriterResources()
                    gate.resumeOnce(nil)
                    return
                }

                // NEVER call markAsFinished() or finishWriting() unless writer is actively .writing AND session started!
                guard writer.status == .writing, self.hasStartedSession else {
                    writer.cancelWriting()
                    self.releaseWriterResources()
                    try? FileManager.default.removeItem(at: self.outputURL)
                    gate.resumeOnce(nil)
                    return
                }

                // Append a final hold frame at current host time so recording a still screen always has full duration!
                if let lastPB = self.lastPixelBuffer,
                   let vInput = self.videoInput,
                   let adaptor = self.pixelBufferAdaptor,
                   vInput.isReadyForMoreMediaData,
                   self.lastAppendedVideoPTS.isValid {
                    let hostNow = CMClockGetTime(CMClockGetHostTimeClock())
                    let endPTS = CMTimeSubtract(hostNow, self.totalPausedDuration)
                    if CMTimeCompare(endPTS, self.lastAppendedVideoPTS) > 0 {
                        _ = adaptor.append(lastPB, withPresentationTime: endPTS)
                    }
                }

                self.videoInput?.markAsFinished()
                self.audioInput?.markAsFinished()
                self.microphoneTrackInput?.markAsFinished()

                let finishedURL = self.outputURL
                nonisolated(unsafe) let finishingWriter = writer
                finishingWriter.finishWriting { [weak self] in
                    let ok = (finishingWriter.status == .completed)
                    self?.releaseWriterResources()
                    if !ok {
                        try? FileManager.default.removeItem(at: finishedURL)
                    }
                    gate.resumeOnce(ok ? finishedURL : nil)
                }
            }
        }
    }

    func cancelAndDiscard() async {
        stopRuntimeMonitors()
        let activeStream = stream
        stream = nil
        currentStreamConfig = nil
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
                if self.assetWriter?.status == .writing {
                    self.assetWriter?.cancelWriting()
                }
                self.releaseWriterResources()
                try? FileManager.default.removeItem(at: self.outputURL)
                continuation.resume()
            }
        }
    }

    // MARK: - AVAssetWriter Setup

    private func setupAssetWriter() throws {
        let fileType: AVFileType = (config.container == .mov) ? .mov : .mp4
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: fileType)
        // Fragmented MP4/MOV every 10s guarantees crash safety even if interrupted unexpectedly
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)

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

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: Int(pixelSize.width),
                kCVPixelBufferHeightKey as String: Int(pixelSize.height)
            ]
        )

        writer.add(vInput)
        videoInput = vInput
        pixelBufferAdaptor = adaptor

        if config.audio.captureSystemAudio || config.audio.captureMicrophone {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 192_000
            ]
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aInput.expectsMediaDataInRealTime = true
            guard writer.canAdd(aInput) else {
                throw ScreenRecorderError.writerSetupFailed("无法创建音频轨道")
            }
            writer.add(aInput)
            audioInput = aInput

            if config.audio.separateAudioTracks && config.audio.captureSystemAudio && config.audio.captureMicrophone {
                let micInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                micInput.expectsMediaDataInRealTime = true
                guard writer.canAdd(micInput) else {
                    throw ScreenRecorderError.writerSetupFailed("无法创建独立麦克风音轨")
                }
                writer.add(micInput)
                microphoneTrackInput = micInput
            }
        }

        guard writer.startWriting() else {
            throw ScreenRecorderError.writerSetupFailed(writer.error?.localizedDescription ?? "未知写入错误")
        }
        assetWriter = writer
    }

    private func releaseWriterResources() {
        audioMixer.reset()
        microphoneTrackMixer.reset()
        lastPixelBuffer = nil
        pixelBufferAdaptor = nil
        videoInput = nil
        audioInput = nil
        microphoneTrackInput = nil
        assetWriter = nil
    }

    private func availableDiskSpaceMB() -> Int? {
        let dir = outputURL.deletingLastPathComponent()
        if let values = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let bytes = values.volumeAvailableCapacityForImportantUsage {
            return Int(bytes / (1024 * 1024))
        }
        return nil
    }

    private func checkDiskSpace(minimumMB: Int) throws {
        let dir = outputURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let mb = availableDiskSpaceMB(), mb < minimumMB {
            throw ScreenRecorderError.insufficientDiskSpace(availableMB: mb)
        }
    }

    /// Low-frequency in-flight disk monitor (every 5s during active recording only; zero idle timers).
    /// Automatically finishes and preserves the recording cleanly if free space drops below 300 MB (PRD §6).
    private func startDiskSpaceWatchdog() {
        stopDiskSpaceWatchdog()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self, !self.isFinishing, !self.didTriggerLowDiskStop else { return }
            if let mb = self.availableDiskSpaceMB(), mb < 300 {
                self.didTriggerLowDiskStop = true
                self.onLowDiskSpaceAutoStop?(mb)
            }
        }
        diskMonitorTimer = timer
        timer.resume()
    }

    private func stopDiskSpaceWatchdog() {
        diskMonitorTimer?.cancel()
        diskMonitorTimer = nil
    }

    /// Monitors external/Bluetooth microphone disconnection during recording so video continues uninterrupted (PRD §6).
    private func installAudioHotplugMonitor() {
        guard activeMicCaptureEnabled else { return }
        stopAudioHotplugMonitor()
        audioDisconnectObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureDevice.wasDisconnectedNotification,
            object: nil,
            queue: nil
        ) { [weak self] notification in
            guard let self, !self.isFinishing,
                  let device = notification.object as? AVCaptureDevice,
                  device.hasMediaType(.audio) else {
                return
            }
            self.handleMicrophoneDisconnected(deviceID: device.uniqueID, name: device.localizedName)
        }
    }

    private func stopAudioHotplugMonitor() {
        if let observer = audioDisconnectObserver {
            NotificationCenter.default.removeObserver(observer)
            audioDisconnectObserver = nil
        }
    }

    private func stopRuntimeMonitors() {
        stopDiskSpaceWatchdog()
        stopAudioHotplugMonitor()
    }

    private func handleMicrophoneDisconnected(deviceID: String, name: String) {
        mediaQueue.async { [weak self] in
            guard let self, !self.isFinishing, self.activeMicCaptureEnabled else { return }
            if let activeID = self.activeMicDeviceID, !activeID.isEmpty, activeID != deviceID {
                return
            }
            guard let activeStream = self.stream, let streamConfig = self.currentStreamConfig else {
                return
            }

            let remainingMics = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.microphone],
                mediaType: .audio,
                position: .unspecified
            ).devices.filter { $0.uniqueID != deviceID }

            let notice: String
            if let fallback = remainingMics.first {
                self.activeMicDeviceID = fallback.uniqueID
                streamConfig.captureMicrophone = true
                streamConfig.microphoneCaptureDeviceID = fallback.uniqueID
                notice = "麦克风「\(name)」已断开，已自动切换至「\(fallback.localizedName)」继续录屏"
            } else {
                self.activeMicCaptureEnabled = false
                self.activeMicDeviceID = nil
                streamConfig.captureMicrophone = false
                streamConfig.microphoneCaptureDeviceID = nil
                notice = "麦克风「\(name)」已断开，已自动静音麦克风继续录屏"
            }

            Task {
                try? await activeStream.updateConfiguration(streamConfig)
            }
            self.onAudioDeviceNotice?(notice)
        }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isFinishing, sampleBuffer.isValid, let writer = assetWriter else {
            return
        }

        if writer.status == .failed {
            if !didReportWriterFailure {
                didReportWriterFailure = true
                let msg = writer.error?.localizedDescription ?? "未知编码写入错误"
                onUnexpectedError?(ScreenRecorderError.writerFailed(msg))
            }
            return
        }

        guard writer.status == .writing else { return }

        if type == .screen {
            handleVideoSample(sampleBuffer, writer: writer)
        } else if type == .audio || type == .microphone {
            handleAudioSample(sampleBuffer, isMicrophone: type == .microphone)
        }
    }

    private func handleVideoSample(_ sampleBuffer: CMSampleBuffer, writer: AVAssetWriter) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        // Skip explicitly non-complete status frames when status metadata is present
        if let rawAttachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
           let statusNum = rawAttachments.first?[SCStreamFrameInfo.status.rawValue as CFString] as? Int,
           let status = SCFrameStatus(rawValue: statusNum),
           status != .complete && status != .started {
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
        lastRawVideoPTS = rawPTS

        // Enforce strictly increasing video PTS
        if lastAppendedVideoPTS.isValid, CMTimeCompare(adjustedPTS, lastAppendedVideoPTS) <= 0 {
            return
        }

        if !hasStartedSession {
            writer.startSession(atSourceTime: adjustedPTS)
            sessionStartPTS = adjustedPTS
            hasStartedSession = true
        }

        guard let videoInput, videoInput.isReadyForMoreMediaData, let adaptor = pixelBufferAdaptor else {
            return
        }

        if adaptor.append(pixelBuffer, withPresentationTime: adjustedPTS) {
            lastAppendedVideoPTS = adjustedPTS
            lastPixelBuffer = pixelBuffer
        }
    }

    private func handleAudioSample(_ sampleBuffer: CMSampleBuffer, isMicrophone: Bool) {
        let separateTracks = microphoneTrackInput != nil
        let useMicrophoneTrack = separateTracks && isMicrophone
        let destination = useMicrophoneTrack ? microphoneTrackInput : audioInput
        guard hasStartedSession, !isPaused, let destination, destination.isReadyForMoreMediaData else {
            return
        }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard rawPTS.isValid else { return }
        let adjustedPTS = CMTimeSubtract(rawPTS, totalPausedDuration)

        // Never feed audio earlier than the AVAssetWriter session start timestamp
        if sessionStartPTS.isValid, CMTimeCompare(adjustedPTS, sessionStartPTS) < 0 {
            return
        }

        let bothEnabled = !separateTracks && config.audio.captureSystemAudio && activeMicCaptureEnabled
        let mixer = useMicrophoneTrack ? microphoneTrackMixer : audioMixer

        if let mixed = mixer.ingest(
            sampleBuffer: sampleBuffer,
            isMicrophone: isMicrophone,
            adjustedPTS: adjustedPTS,
            bothStreamsEnabled: bothEnabled
        ) {
            destination.append(mixed)
        }
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        if !isFinishing {
            onUnexpectedError?(error)
        }
    }
}
