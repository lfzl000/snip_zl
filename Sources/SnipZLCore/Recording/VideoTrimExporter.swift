import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum VideoTrimError: LocalizedError, Sendable {
    case invalidRange
    case invalidCrop
    case exportSessionCreationFailed
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidCrop: return "画面裁切范围无效。"
        case .invalidRange:
            return "裁剪区间无效，结束时间必须大于开始时间。"
        case .exportSessionCreationFailed:
            return "无法创建视频导出管线。"
        case .exportFailed(let reason):
            return "视频导出失败：\(reason)"
        }
    }
}

public struct VideoAssetMetadata: Sendable, Equatable {
    public let durationSeconds: Double
    public let width: Int
    public let height: Int
    public let fileSizeBytes: Int64

    public init(durationSeconds: Double, width: Int, height: Int, fileSizeBytes: Int64) {
        self.durationSeconds = durationSeconds
        self.width = width
        self.height = height
        self.fileSizeBytes = fileSizeBytes
    }
}

/// Zero-FFmpeg native AVFoundation video inspector, filmstrip generator, and lossless/hardware trim exporter.
public enum VideoTrimExporter {
    public static func loadMetadata(for url: URL) async throws -> VideoAssetMetadata {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)

        var width = 0
        var height = 0
        if let firstTrack = videoTracks.first {
            let naturalSize = try await firstTrack.load(.naturalSize)
            let transform = try await firstTrack.load(.preferredTransform)
            let transformed = naturalSize.applying(transform)
            width = Int(abs(transformed.width).rounded())
            height = Int(abs(transformed.height).rounded())
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0

        return VideoAssetMetadata(
            durationSeconds: max(0, duration.seconds.isFinite ? duration.seconds : 0),
            width: width,
            height: height,
            fileSizeBytes: fileSize
        )
    }

    /// Generates evenly spaced filmstrip thumbnails for the trimmer timeline.
    public static func generateFilmstrip(
        for url: URL,
        frameCount: Int = 10,
        maxThumbnailHeight: CGFloat = 96
    ) async -> [CGImage] {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration),
              duration.seconds.isFinite,
              duration.seconds > 0.05 else {
            return []
        }

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: maxThumbnailHeight)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.25, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.25, preferredTimescale: 600)

        let count = max(1, frameCount)
        var images: [CGImage] = []
        images.reserveCapacity(count)

        for idx in 0..<count {
            let fraction = count == 1 ? 0.0 : Double(idx) / Double(count - 1)
            let sec = min(duration.seconds - 0.02, max(0, duration.seconds * fraction))
            let time = CMTime(seconds: sec, preferredTimescale: 600)
            if let result = try? await generator.image(at: time) {
                images.append(result.image)
            }
        }
        return images
    }

    /// Exports a trimmed `[startSeconds, endSeconds]` clip to `outputURL` as `.mp4` or `.mov`.
    /// Prefers `AVAssetExportPresetPassthrough` for instant lossless remuxing, falling back to hardware re-encode if needed.
    public static func trimVideo(
        sourceURL: URL,
        startSeconds: Double,
        endSeconds: Double,
        outputURL: URL,
        container: RecordingContainer = .mp4,
        preferPassthrough: Bool = true,
        crop: CGRect? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        guard endSeconds > startSeconds + 0.05 else {
            throw VideoTrimError.invalidRange
        }

        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        let asset = AVURLAsset(url: sourceURL)
        let start = CMTime(seconds: max(0, startSeconds), preferredTimescale: 600)
        let end = CMTime(seconds: endSeconds, preferredTimescale: 600)
        let timeRange = CMTimeRange(start: start, end: end)

        let fileType: AVFileType = (container == .mov || outputURL.pathExtension.lowercased() == "mov")
            ? .mov
            : .mp4

        let composition: AVVideoComposition?
        if let crop { composition = try await makeCropComposition(asset: asset, crop: crop) }
        else { composition = nil }
        let presets = preferPassthrough && composition == nil
            ? [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality]
            : [AVAssetExportPresetHighestQuality]

        var lastError: Error?
        for preset in presets {
            guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
                continue
            }
            session.timeRange = timeRange
            session.videoComposition = composition
            session.shouldOptimizeForNetworkUse = true

            if FileManager.default.fileExists(atPath: outputURL.path) {
                try? FileManager.default.removeItem(at: outputURL)
            }

            nonisolated(unsafe) let progressSession = session
            let progressTask: Task<Void, Never>? = onProgress.map { callback in
                Task.detached(priority: .utility) {
                    for await state in progressSession.states(updateInterval: 0.1) {
                        if case .exporting(let progress) = state {
                            callback(progress.fractionCompleted)
                        }
                    }
                }
            }

            do {
                try await session.export(to: outputURL, as: fileType)
                progressTask?.cancel()
                onProgress?(1.0)
                return outputURL
            } catch {
                progressTask?.cancel()
                lastError = error
            }
        }

        if let lastError {
            throw VideoTrimError.exportFailed(lastError.localizedDescription)
        }
        throw VideoTrimError.exportSessionCreationFailed
    }

    /// Crop coordinates are fractions of the oriented frame, measured from its top-left corner.
    private static func makeCropComposition(asset: AVURLAsset, crop: CGRect) async throws -> AVVideoComposition {
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw VideoTrimError.invalidCrop
        }
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let oriented = CGRect(origin: .zero, size: size).applying(transform).standardized
        let pixels = try cropPixels(crop, width: oriented.width, height: oriented.height)
        let width = Int(pixels.width) & ~1
        let height = Int(pixels.height) & ~1
        guard width > 0, height > 0 else { throw VideoTrimError.invalidCrop }

        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: width, height: height)
        let frameDuration = try await track.load(.minFrameDuration)
        composition.frameDuration = frameDuration.isNumeric && frameDuration > .zero
            ? frameDuration : CMTime(value: 1, timescale: 30)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(
            transform.concatenating(CGAffineTransform(
                translationX: -oriented.minX - pixels.minX,
                y: -oriented.minY - pixels.minY
            )),
            at: .zero
        )
        instruction.layerInstructions = [layer]
        composition.instructions = [instruction]
        return composition
    }

    @discardableResult
    public static func exportGIF(
        sourceURL: URL, startSeconds: Double, endSeconds: Double, outputURL: URL,
        scale: Double, framesPerSecond: Int, crop: CGRect? = nil,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        guard startSeconds.isFinite, endSeconds.isFinite, startSeconds >= 0, endSeconds > startSeconds,
              [0.5, 0.75, 1.0].contains(scale), [10, 15, 20].contains(framesPerSecond),
              sourceURL.resolvingSymlinksInPath() != outputURL.resolvingSymlinksInPath() else {
            throw VideoTrimError.invalidRange
        }
        let asset = AVURLAsset(url: sourceURL)
        let duration = min(endSeconds, try await asset.load(.duration).seconds) - startSeconds
        let frameCount = Int(ceil(max(0, duration) * Double(framesPerSecond)))
        guard frameCount > 0 else { throw VideoTrimError.invalidRange }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let video = try await loadMetadata(for: sourceURL)
        guard video.width > 0, video.height > 0 else { throw VideoTrimError.invalidRange }
        generator.maximumSize = CGSize(width: Double(video.width) * scale, height: Double(video.height) * scale)

        let directory = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(".\(UUID().uuidString).gif")
        defer { try? FileManager.default.removeItem(at: staged) }
        guard let destination = CGImageDestinationCreateWithURL(
            staged as CFURL, UTType.gif.identifier as CFString, frameCount, nil
        ) else { throw VideoTrimError.exportFailed("无法创建 GIF 文件") }
        CGImageDestinationSetProperties(destination, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
        ] as CFDictionary)
        let interval = 1.0 / Double(framesPerSecond)
        for index in 0..<frameCount {
            try Task.checkCancellation()
            let time = CMTime(seconds: startSeconds + Double(index) * interval, preferredTimescale: 600)
            let result = try await generator.image(at: time)
            var frame = result.image
            if let crop {
                let pixels = try cropPixels(crop, width: CGFloat(frame.width), height: CGFloat(frame.height))
                guard let cropped = frame.cropping(to: pixels) else { throw VideoTrimError.invalidCrop }
                frame = cropped
            }
            let delay = min(interval, duration - Double(index) * interval)
            CGImageDestinationAddImage(destination, frame, [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFUnclampedDelayTime: delay,
                    kCGImagePropertyGIFDelayTime: delay
                ]
            ] as CFDictionary)
            onProgress?(Double(index + 1) / Double(frameCount))
        }
        guard CGImageDestinationFinalize(destination) else { throw VideoTrimError.exportFailed("无法完成 GIF 编码") }
        if FileManager.default.fileExists(atPath: outputURL.path) {
            _ = try FileManager.default.replaceItemAt(outputURL, withItemAt: staged)
        } else {
            try FileManager.default.moveItem(at: staged, to: outputURL)
        }
        return outputURL
    }

    private static func cropPixels(_ crop: CGRect, width: CGFloat, height: CGFloat) throws -> CGRect {
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        guard !crop.isInfinite, !crop.isNull, unit.contains(crop), crop.width > 0, crop.height > 0 else {
            throw VideoTrimError.invalidCrop
        }
        return CGRect(
            x: (crop.minX * width).rounded(.down), y: (crop.minY * height).rounded(.down),
            width: (crop.width * width).rounded(.down), height: (crop.height * height).rounded(.down)
        )
    }

    /// Formats seconds cleanly as `mm:ss.S` (e.g. `01:08.4`).
    public static func formatTimecode(_ seconds: Double) -> String {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        let mins = Int(clamped) / 60
        let secs = clamped - Double(mins * 60)
        return String(format: "%02d:%04.1f", mins, secs)
    }
}
