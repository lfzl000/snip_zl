import AVFoundation
import CoreMedia
import Foundation

/// Real-time Float32 stereo audio mixer for combining macOS 15+ ScreenCaptureKit system audio and microphone streams
/// into a single universally compatible AAC audio track with soft clipping protection.
public final class AudioSampleMixer {
    public let sampleRate: Double
    public let channelCount: Int = 2

    private var systemLeft: [Float] = []
    private var systemRight: [Float] = []
    private var micLeft: [Float] = []
    private var micRight: [Float] = []

    private var outputFormatDesc: CMAudioFormatDescription?
    private var basePTS: CMTime?
    private var lastEmittedEndPTS: CMTime = .invalid
    private var emittedSampleCount: Int64 = 0

    /// Maximum buffered samples (~0.5s) to prevent unbounded memory growth if one stream stalls.
    private let maxBufferedSamples: Int

    public init(sampleRate: Double = 48_000) {
        self.sampleRate = sampleRate
        self.maxBufferedSamples = Int(sampleRate * 0.5)
        self.outputFormatDesc = Self.makeStereoFloatFormatDescription(sampleRate: sampleRate)
    }

    public func reset() {
        systemLeft.removeAll(keepingCapacity: false)
        systemRight.removeAll(keepingCapacity: false)
        micLeft.removeAll(keepingCapacity: false)
        micRight.removeAll(keepingCapacity: false)
        basePTS = nil
        lastEmittedEndPTS = .invalid
        emittedSampleCount = 0
    }

    /// Soft limiter preventing digital distortion when system media audio + microphone voice peak simultaneously.
    public static func softClip(_ sample: Float) -> Float {
        if sample > 0.95 || sample < -0.95 {
            return tanhf(sample)
        }
        return sample
    }

    /// Mixes two equal-length mono/stereo Float arrays with soft clipping (pure helper for direct testing).
    public static func mixBuffers(system: [Float], microphone: [Float], systemGain: Float = 0.85, micGain: Float = 1.0) -> [Float] {
        let count = max(system.count, microphone.count)
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            let s = i < system.count ? system[i] * systemGain : 0
            let m = i < microphone.count ? microphone[i] * micGain : 0
            out[i] = softClip(s + m)
        }
        return out
    }

    /// Pushes a ScreenCaptureKit system audio or microphone `CMSampleBuffer` and returns a mixed stereo `CMSampleBuffer` when ready.
    public func ingest(
        sampleBuffer: CMSampleBuffer,
        isMicrophone: Bool,
        adjustedPTS: CMTime,
        bothStreamsEnabled: Bool
    ) -> CMSampleBuffer? {
        guard let (left, right) = extractStereoFloatSamples(from: sampleBuffer), !left.isEmpty else {
            return nil
        }

        if basePTS == nil {
            basePTS = adjustedPTS
        }

        if !bothStreamsEnabled {
            // Single active audio source: use its real adjustedPTS (clamped strictly monotonic) so silence gaps stay synced!
            return makeOutputSampleBuffer(left: left, right: right, explicitPTS: adjustedPTS)
        }

        if isMicrophone {
            micLeft.append(contentsOf: left)
            micRight.append(contentsOf: right)
            trimIfOversized(&micLeft, &micRight)
        } else {
            systemLeft.append(contentsOf: left)
            systemRight.append(contentsOf: right)
            trimIfOversized(&systemLeft, &systemRight)
        }

        // Prefer mixing whenever system audio chunk arrives (or flush mic if system audio is silent/stalled)
        let chunkSize = 1024
        if systemLeft.count >= chunkSize {
            let take = systemLeft.count
            let sL = Array(systemLeft.prefix(take))
            let sR = Array(systemRight.prefix(take))
            systemLeft.removeFirst(take)
            systemRight.removeFirst(take)

            let mTake = min(take, micLeft.count)
            let mL = mTake > 0 ? Array(micLeft.prefix(mTake)) : []
            let mR = mTake > 0 ? Array(micRight.prefix(mTake)) : []
            if mTake > 0 {
                micLeft.removeFirst(mTake)
                micRight.removeFirst(mTake)
            }

            let mixedL = Self.mixBuffers(system: sL, microphone: mL)
            let mixedR = Self.mixBuffers(system: sR, microphone: mR)
            return makeOutputSampleBuffer(left: mixedL, right: mixedR)
        }

        // If system audio has produced nothing (e.g. silent desktop) and mic accumulated >= 2048 frames (~42ms), emit mic directly
        if systemLeft.isEmpty && micLeft.count >= 2048 {
            let take = micLeft.count
            let mL = Array(micLeft.prefix(take))
            let mR = Array(micRight.prefix(take))
            micLeft.removeFirst(take)
            micRight.removeFirst(take)
            return makeOutputSampleBuffer(left: mL, right: mR)
        }

        return nil
    }

    private func trimIfOversized(_ left: inout [Float], _ right: inout [Float]) {
        if left.count > maxBufferedSamples {
            let excess = left.count - maxBufferedSamples
            left.removeFirst(excess)
            right.removeFirst(min(excess, right.count))
        }
    }

    /// Extracts planar or interleaved Float32/Int16 PCM samples from a `CMSampleBuffer` into stereo Float32 channels.
    private func extractStereoFloatSamples(from sampleBuffer: CMSampleBuffer) -> ([Float], [Float])? {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) else {
            return nil
        }

        let asbd = asbdPtr.pointee
        let frameCount = CMSampleBufferGetNumSamples(sampleBuffer)
        guard frameCount > 0 else { return nil }

        let channels = max(1, Int(asbd.mChannelsPerFrame))
        let isFloat = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0
        let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0

        let flags = UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment)
        var bufferListSize = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &bufferListSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: flags,
            blockBufferOut: nil
        )
        guard sizeStatus == noErr, bufferListSize >= MemoryLayout<AudioBufferList>.size else { return nil }

        var blockBuffer: CMBlockBuffer?
        let rawList = UnsafeMutableRawPointer.allocate(
            byteCount: bufferListSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { rawList.deallocate() }

        let ablPtr = rawList.bindMemory(to: AudioBufferList.self, capacity: 1)
        let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: nil,
            bufferListOut: ablPtr,
            bufferListSize: bufferListSize,
            blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil,
            flags: flags,
            blockBufferOut: &blockBuffer
        )
        guard status == noErr else { return nil }

        let buffers = UnsafeMutableAudioBufferListPointer(ablPtr)
        guard !buffers.isEmpty, isFloat else { return nil }

        if isNonInterleaved {
            guard let ptr0 = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return nil }
            let count0 = min(frameCount, Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size)
            let left = Array(UnsafeBufferPointer(start: ptr0, count: count0))
            if buffers.count > 1, let ptr1 = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                let count1 = min(frameCount, Int(buffers[1].mDataByteSize) / MemoryLayout<Float>.size)
                let right = Array(UnsafeBufferPointer(start: ptr1, count: count1))
                let n = min(left.count, right.count)
                return (Array(left.prefix(n)), Array(right.prefix(n)))
            }
            return (left, left)
        } else {
            guard let ptr = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return nil }
            let totalFloats = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
            let frames = min(frameCount, totalFloats / channels)
            var left = [Float](repeating: 0, count: frames)
            var right = [Float](repeating: 0, count: frames)
            for i in 0..<frames {
                let l = ptr[i * channels]
                left[i] = l
                right[i] = channels > 1 ? ptr[i * channels + 1] : l
            }
            return (left, right)
        }
    }

    private func makeOutputSampleBuffer(left: [Float], right: [Float], explicitPTS: CMTime? = nil) -> CMSampleBuffer? {
        guard let formatDesc = outputFormatDesc else { return nil }
        let frameCount = min(left.count, right.count)
        guard frameCount > 0 else { return nil }

        // Pack interleaved stereo Float32 into CMBlockBuffer
        var interleaved = [Float](repeating: 0, count: frameCount * 2)
        for i in 0..<frameCount {
            interleaved[i * 2] = left[i]
            interleaved[i * 2 + 1] = right[i]
        }

        let byteCount = interleaved.count * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else { return nil }

        let copyStatus = interleaved.withUnsafeBytes { rawBuf in
            CMBlockBufferReplaceDataBytes(
                with: rawBuf.baseAddress!,
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteCount
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else { return nil }

        var pts: CMTime
        if let explicitPTS, explicitPTS.isValid {
            pts = explicitPTS
        } else {
            let startBase = basePTS ?? .zero
            let offsetTime = CMTime(value: emittedSampleCount, timescale: CMTimeScale(sampleRate))
            pts = CMTimeAdd(startBase, offsetTime)
        }
        // Guarantee strictly monotonic audio PTS so AVAssetWriter never rejects out-of-order buffers
        if lastEmittedEndPTS.isValid, CMTimeCompare(pts, lastEmittedEndPTS) < 0 {
            pts = lastEmittedEndPTS
        }
        let bufferDuration = CMTime(value: Int64(frameCount), timescale: CMTimeScale(sampleRate))
        lastEmittedEndPTS = CMTimeAdd(pts, bufferDuration)
        emittedSampleCount += Int64(frameCount)

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleSize = MemoryLayout<Float>.size * 2

        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            formatDescription: formatDesc,
            sampleCount: frameCount,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr else { return nil }
        return sampleBuffer
    }

    private static func makeStereoFloatFormatDescription(sampleRate: Double) -> CMAudioFormatDescription? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var desc: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &desc
        )
        return status == noErr ? desc : nil
    }
}
