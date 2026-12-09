import Foundation
import ImageIO
import SnipZLCore
import Vision

/// Standalone out-of-process OCR Helper (`com.snipzl.ext.ocr`).
/// Executes Apple Vision on a background worker queue (never deadlocking main thread) and exits on EOF or 15s idle
/// so macOS reclaims 100% of Vision / Espresso / CoreML memory without polluting SnipZL.app's RSS.
@main
struct SnipZLOCRHelperMain {
    static func main() async {
        let watchdog = makeIdleWatchdog(timeout: ExtensionManager.helperIdleExitSeconds)

        while let line = await readLineOffMainThread() {
            // Pause idle timer while actively processing a request
            watchdog.suspend()

            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let data = trimmed.data(using: .utf8) {
                let response: OCRResponse
                if let request = try? JSONDecoder().decode(OCRRequest.self, from: data) {
                    response = await runOCROffMainThread(request: request)
                } else {
                    response = OCRResponse(ok: false, rawText: "", mergedText: "", lineCount: 0, error: "无效 OCR 请求 JSON")
                }

                if let encoded = try? JSONEncoder().encode(response),
                   let jsonStr = String(data: encoded, encoding: .utf8) {
                    print(jsonStr)
                    fflush(stdout)
                }
            }

            watchdog.schedule(deadline: .now() + ExtensionManager.helperIdleExitSeconds)
            watchdog.resume()
        }

        watchdog.cancel()
        exit(0)
    }

    private nonisolated static func makeIdleWatchdog(timeout: TimeInterval) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler(handler: {
            exit(0)
        })
        timer.resume()
        return timer
    }

    private nonisolated static func readLineOffMainThread() async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: readLine(strippingNewline: true))
            }
        }
    }

    private nonisolated static func runOCROffMainThread(request: OCRRequest) async -> OCRResponse {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: performVisionOCR(request: request))
            }
        }
    }

    private nonisolated static func performVisionOCR(request: OCRRequest) -> OCRResponse {
        let url = URL(fileURLWithPath: request.imagePath)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return OCRResponse(ok: false, rawText: "", mergedText: "", lineCount: 0, error: "无法读取待识别图片")
        }

        let vnRequest = VNRecognizeTextRequest()
        vnRequest.recognitionLevel = .accurate
        vnRequest.usesLanguageCorrection = true
        vnRequest.automaticallyDetectsLanguage = true
        if !request.languages.isEmpty {
            vnRequest.recognitionLanguages = request.languages
        }

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        let qrRequest = VNDetectBarcodesRequest()
        qrRequest.symbologies = [.qr]
        try? handler.perform([qrRequest])
        var seenCodes = Set<String>()
        let qrCodes = (qrRequest.results ?? []).compactMap(\.payloadStringValue)
            .filter { seenCodes.insert($0).inserted }
        do {
            try handler.perform([vnRequest])
        } catch {
            return OCRResponse(
                ok: !qrCodes.isEmpty, rawText: "", mergedText: "", lineCount: 0,
                qrCodes: qrCodes, error: qrCodes.isEmpty ? "Vision 识别失败：\(error.localizedDescription)" : nil
            )
        }
        let observations = vnRequest.results ?? []
        let recognized = observations.enumerated().compactMap { idx, observation -> OCRTextBlock? in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            let box = observation.boundingBox // Vision normalized bottom-left origin
            return OCRTextBlock(
                id: idx,
                text: text,
                x: Double(box.minX),
                y: Double(max(0, 1.0 - box.maxY)),
                width: Double(box.width),
                height: Double(box.height)
            )
        }

        let groups = OCRTextPostProcessor.readingGroups(recognized)
        let blocks = groups.flatMap { $0 }
        let rawText = blocks.map(\.text).joined(separator: "\n")
        let mergedText = groups.map { OCRTextPostProcessor.mergeLines($0.map(\.text)) }.joined(separator: "\n\n")
        return OCRResponse(
            ok: true,
            rawText: rawText,
            mergedText: mergedText,
            lineCount: blocks.count,
            blocks: blocks,
            qrCodes: qrCodes
        )
    }
}
