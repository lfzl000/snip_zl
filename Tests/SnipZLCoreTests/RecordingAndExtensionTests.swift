import AudioToolbox
import CoreMedia
import Foundation
import SnipZLCore
import Testing

@Suite("Recording, Trimmer & OCR Post-Processing Tests")
struct RecordingAndExtensionTests {
    @Test("AudioSampleMixer combines system + mic audio cleanly with soft clipping protection")
    func audioSoftClippingMixer() {
        let sys: [Float] = [0.2, 0.9, -0.9, 0.0]
        let mic: [Float] = [0.3, 0.9, -0.9, 0.5]

        let mixed = AudioSampleMixer.mixBuffers(system: sys, microphone: mic, systemGain: 0.85, micGain: 1.0)
        #expect(mixed.count == 4)
        // Normal linear region: 0.2 * 0.85 + 0.3 = 0.47
        #expect(abs(mixed[0] - 0.47) < 0.001)
        // Peak region: soft-clipped strictly inside (-1.0, 1.0)
        #expect(mixed[1] < 1.0 && mixed[1] > 0.90)
        #expect(mixed[2] > -1.0 && mixed[2] < -0.90)
        // Mic-only silence region
        #expect(abs(mixed[3] - 0.5) < 0.001)
    }

    @Test("AudioSampleMixer reads a stereo PCM sample buffer using Core Media's required list size")
    func audioBufferLayout() throws {
        var stream = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0
        )
        var format: CMAudioFormatDescription?
        #expect(CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, asbd: &stream, layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &format
        ) == noErr)
        let frames = 16
        let bytes = frames * 8
        var data: CMBlockBuffer?
        #expect(CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: bytes, flags: 0, blockBufferOut: &data
        ) == noErr)
        let buffer = try #require(data)
        #expect(CMBlockBufferFillDataBytes(with: 0, blockBuffer: buffer, offsetIntoDestination: 0, dataLength: bytes) == noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                       presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sampleSize = 8
        var source: CMSampleBuffer?
        #expect(CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: buffer, formatDescription: try #require(format),
            sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &source
        ) == noErr)
        let output = AudioSampleMixer().ingest(sampleBuffer: try #require(source), isMicrophone: false,
                                               adjustedPTS: .zero, bothStreamsEnabled: false)
        #expect(CMSampleBufferGetNumSamples(try #require(output)) == frames)
    }

    @Test("VideoTrimExporter formats timecodes accurately")
    func videoTimecodeFormatting() {
        #expect(VideoTrimExporter.formatTimecode(0) == "00:00.0")
        #expect(VideoTrimExporter.formatTimecode(5.25) == "00:05.2" || VideoTrimExporter.formatTimecode(5.25) == "00:05.3")
        #expect(VideoTrimExporter.formatTimecode(68.4) == "01:08.4")
        #expect(VideoTrimExporter.formatTimecode(-3.0) == "00:00.0")
    }

    @Test("OCRTextPostProcessor merges broken lines intelligently for Chinese and English")
    func ocrParagraphMerging() {
        let lines = [
            "这是一个跨行的中文",
            "长句子示例。",
            "Hello world from",
            "macOS Vision.",
            "- Bullet item one",
            "- Bullet item two"
        ]
        let merged = OCRTextPostProcessor.mergeLines(lines)
        #expect(merged == "这是一个跨行的中文长句子示例。\nHello world from macOS Vision.\n- Bullet item one\n- Bullet item two")
    }

    @Test("OCR reads a full-width title, each column in turn, then the footer")
    func ocrColumnOrder() {
        func block(_ id: Int, x: Double, y: Double, width: Double) -> OCRTextBlock {
            OCRTextBlock(id: id, text: String(id), x: x, y: y, width: width, height: 0.03)
        }
        let blocks = [
            block(5, x: 0.56, y: 0.31, width: 0.26),
            block(0, x: 0.07, y: 0.08, width: 0.84),
            block(2, x: 0.07, y: 0.29, width: 0.31),
            block(4, x: 0.56, y: 0.20, width: 0.35),
            block(6, x: 0.07, y: 0.82, width: 0.84),
            block(1, x: 0.07, y: 0.22, width: 0.36),
            block(3, x: 0.08, y: 0.36, width: 0.25)
        ]
        #expect(OCRTextPostProcessor.readingGroups(blocks).map { $0.map(\.id) } == [
            [0], [1, 2, 3], [4, 5], [6]
        ])
    }

    @Test("OCRResponse with bounding boxes and TranslateResponse preserve backward compatibility")
    func ipcModelsBackwardCompatibility() throws {
        // Legacy OCRResponse without `blocks` decodes cleanly
        let legacyOCRJSON = Data(#"{"ok":true,"rawText":"Hello","mergedText":"Hello","lineCount":1}"#.utf8)
        let decodedLegacyOCR = try JSONDecoder().decode(OCRResponse.self, from: legacyOCRJSON)
        #expect(decodedLegacyOCR.ok)
        #expect(decodedLegacyOCR.blocks.isEmpty)
        #expect(decodedLegacyOCR.qrCodes.isEmpty)

        // New OCRResponse with normalized text blocks round-trips cleanly
        let block = OCRTextBlock(id: 0, text: "测试", x: 0.1, y: 0.2, width: 0.4, height: 0.08)
        let modern = OCRResponse(ok: true, rawText: "测试", mergedText: "测试", lineCount: 1, blocks: [block])
        let roundTrip = try JSONDecoder().decode(OCRResponse.self, from: try JSONEncoder().encode(modern))
        #expect(roundTrip.blocks == [block])

        // Legacy AudioCaptureSelection without `captureWindowAppAudioOnly` decodes cleanly
        let legacyAudioJSON = Data(#"{"captureMicrophone":true,"captureSystemAudio":true}"#.utf8)
        let decodedAudio = try JSONDecoder().decode(AudioCaptureSelection.self, from: legacyAudioJSON)
        #expect(decodedAudio.captureMicrophone == true)
        #expect(decodedAudio.captureWindowAppAudioOnly == false)
        #expect(decodedAudio.separateAudioTracks == false)
    }
}
