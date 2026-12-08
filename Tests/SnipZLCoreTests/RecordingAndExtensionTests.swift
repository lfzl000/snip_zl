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
}
