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

    @Test("Persists per-tool annotation styles, preferences, saved recording region, and extension toggles")
    @MainActor
    func persistsNewP0Settings() {
        let suiteName = "com.snipzl.tests.p0.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = AppSettings(defaults: defaults)
        settings.menuBarIconStyle = .scissors
        settings.completionNoticeStyle = .systemNotification
        settings.loupeColorFormat = .rgb
        settings.recordingContainer = .mov
        settings.lastRecordingRegion = SavedRecordingRegion(displayID: 1, rect: CGRect(x: 100, y: 80, width: 1280, height: 720))
        settings.setExtensionEnabled(.translate, enabled: false)
        settings.updateStyle(for: .rectangle) { preset in
            preset.color = .blue
            preset.cornerRadius = 8.0
            preset.filled = true
        }

        let reloaded = AppSettings(defaults: defaults)
        #expect(reloaded.menuBarIconStyle == .scissors)
        #expect(reloaded.completionNoticeStyle == .systemNotification)
        #expect(reloaded.loupeColorFormat == .rgb)
        #expect(reloaded.recordingContainer == .mov)
        #expect(reloaded.lastRecordingRegion?.cgRect == CGRect(x: 100, y: 80, width: 1280, height: 720))
        #expect(!reloaded.isExtensionEnabled(.translate))
        #expect(reloaded.isExtensionEnabled(.ocr))
        #expect(reloaded.style(for: .rectangle).color == .blue)
        #expect(reloaded.style(for: .rectangle).cornerRadius == 8.0)
        #expect(reloaded.style(for: .rectangle).filled == true)
    }

    @Test("TempCacheManager inspects uncleaned recordings and clears all temporary files")
    func tempCacheInspectAndClear() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnipZLCacheTest-\(UUID().uuidString)", isDirectory: true)
        let recDir = root.appendingPathComponent("rec", isDirectory: true)
        let tmpDir = root.appendingPathComponent("tmp", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: recDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let recFile = recDir.appendingPathComponent("snipzl_rec_123.mp4")
        try Data(repeating: 0xAA, count: 4096).write(to: recFile)

        let scrollDir = tmpDir.appendingPathComponent("SnipZLScroll-test", isDirectory: true)
        try FileManager.default.createDirectory(at: scrollDir, withIntermediateDirectories: true)
        try Data(repeating: 0xBB, count: 2048).write(to: scrollDir.appendingPathComponent("strip_0.png"))

        let summary = TempCacheManager.inspect(recordingDirectory: recDir, tempRoot: tmpDir)
        #expect(summary.fileCount == 2)
        #expect(summary.totalBytes == 6144)
        #expect(summary.latestUnfinishedRecordingURL?.lastPathComponent == "snipzl_rec_123.mp4")

        let freed = TempCacheManager.clearAll(recordingDirectory: recDir, tempRoot: tmpDir)
        #expect(freed == 6144)

        let after = TempCacheManager.inspect(recordingDirectory: recDir, tempRoot: tmpDir)
        #expect(after.fileCount == 0)
        #expect(after.totalBytes == 0)
        #expect(after.latestUnfinishedRecordingURL == nil)
    }
}
