import Foundation

/// Summary of ephemeral temporary cache directories owned by SnipZL.
public struct TempCacheSummary: Sendable, Equatable {
    public let totalBytes: Int64
    public let fileCount: Int
    public let latestUnfinishedRecordingURL: URL?

    public init(totalBytes: Int64, fileCount: Int, latestUnfinishedRecordingURL: URL?) {
        self.totalBytes = totalBytes
        self.fileCount = fileCount
        self.latestUnfinishedRecordingURL = latestUnfinishedRecordingURL
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }
}

/// Manages temporary recording caches (`~/Library/Caches/com.snipzl/temp/`) and orphaned scroll/OCR temp files.
public enum TempCacheManager {
    public static var recordingTempDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appendingPathComponent("com.snipzl/temp", isDirectory: true)
    }

    /// Computes total temporary disk footprint and finds the latest uncleaned temporary screen recording, if any.
    public static func inspect(
        recordingDirectory: URL = recordingTempDirectory,
        tempRoot: URL = FileManager.default.temporaryDirectory
    ) -> TempCacheSummary {
        let fm = FileManager.default
        var totalBytes: Int64 = 0
        var fileCount = 0
        var latestRecording: (url: URL, modified: Date)?

        if let recEntries = try? fm.contentsOfDirectory(
            at: recordingDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in recEntries {
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
                guard values?.isRegularFile == true else { continue }
                let size = Int64(values?.fileSize ?? 0)
                totalBytes += size
                fileCount += 1

                let ext = url.pathExtension.lowercased()
                if (ext == "mp4" || ext == "mov") && size > 1024 {
                    let modDate = values?.contentModificationDate ?? .distantPast
                    if latestRecording == nil || modDate > latestRecording!.modified {
                        latestRecording = (url, modDate)
                    }
                }
            }
        }

        if let tmpEntries = try? fm.contentsOfDirectory(
            at: tempRoot,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for url in tmpEntries where isSnipZLTempItem(url.lastPathComponent) {
                let (bytes, count) = directoryMetrics(at: url, fileManager: fm)
                totalBytes += bytes
                fileCount += count
            }
        }

        return TempCacheSummary(
            totalBytes: totalBytes,
            fileCount: fileCount,
            latestUnfinishedRecordingURL: latestRecording?.url
        )
    }

    /// Removes all SnipZL temporary recording, scroll stitching, and OCR staging files.
    @discardableResult
    public static func clearAll(
        recordingDirectory: URL = recordingTempDirectory,
        tempRoot: URL = FileManager.default.temporaryDirectory
    ) -> Int64 {
        let before = inspect(recordingDirectory: recordingDirectory, tempRoot: tempRoot).totalBytes
        let fm = FileManager.default

        if let recEntries = try? fm.contentsOfDirectory(at: recordingDirectory, includingPropertiesForKeys: nil) {
            for url in recEntries {
                try? fm.removeItem(at: url)
            }
        }

        if let tmpEntries = try? fm.contentsOfDirectory(at: tempRoot, includingPropertiesForKeys: nil) {
            for url in tmpEntries where isSnipZLTempItem(url.lastPathComponent) {
                try? fm.removeItem(at: url)
            }
        }

        return before
    }

    private static func isSnipZLTempItem(_ name: String) -> Bool {
        name.hasPrefix("SnipZLScroll-") || name.hasPrefix("snipzl_ocr_") || name.hasPrefix("snipzl_ext_dl_")
    }

    private static func directoryMetrics(at url: URL, fileManager: FileManager) -> (Int64, Int) {
        var isDir: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDir) else { return (0, 0) }
        if !isDir.boolValue {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            return (size, 1)
        }
        var total: Int64 = 0
        var count = 0
        if let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator {
                let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if vals?.isRegularFile == true {
                    total += Int64(vals?.fileSize ?? 0)
                    count += 1
                }
            }
        }
        return (total, count)
    }
}
