import Foundation
import SnipZLCore
import Testing

@Suite("Memory & Settings Tests")
struct MemoryAndSettingsTests {
    @Test("Mach phys_footprint sampler returns positive physical memory metrics")
    func memorySamplerReturnsValidMetrics() {
        let sample = MemoryFootprintMonitor.currentSample()
        #expect(sample != nil)
        if let sample {
            #expect(sample.physicalFootprintBytes > 0)
            #expect(sample.physicalFootprintMB > 0)
            #expect(sample.formattedPhysicalFootprint.hasSuffix("MB"))
        }
    }

    @Test("Four-state audio selection produces expected Chinese summaries")
    func audioSelectionSummaries() {
        #expect(AudioCaptureSelection(captureMicrophone: false, captureSystemAudio: false).modeSummary == "静音")
        #expect(AudioCaptureSelection(captureMicrophone: true, captureSystemAudio: false).modeSummary == "仅麦克风")
        #expect(AudioCaptureSelection(captureMicrophone: false, captureSystemAudio: true).modeSummary == "仅媒体声音")
        #expect(AudioCaptureSelection(captureMicrophone: true, captureSystemAudio: true).modeSummary == "麦克风 + 媒体声音")
    }

    @Test("Filename template expands type, date, time, and extension cleanly")
    @MainActor
    func filenameTemplateExpansion() {
        let suiteName = "com.snipzl.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        var components = DateComponents()
        components.year = 2026
        components.month = 12
        components.day = 8
        components.hour = 14
        components.minute = 30
        components.second = 5
        let fixedDate = Calendar.current.date(from: components)!

        let name = settings.makeFileName(type: "screenshot", fileExtension: "png", date: fixedDate)
        #expect(name == "SnipZL_screenshot_2026-12-08_14-30-05.png")
    }
}
