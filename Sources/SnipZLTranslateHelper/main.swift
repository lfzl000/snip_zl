import Foundation
import NaturalLanguage
import SnipZLCore
import Translation

/// Standalone out-of-process Offline Translation Helper (`com.snipzl.ext.translate`).
/// Executes macOS native `TranslationSession` in an isolated process and exits on EOF or 15s idle.
@main
struct SnipZLTranslateHelperMain {
    static func main() async {
        let watchdog = makeIdleWatchdog(timeout: ExtensionManager.helperIdleExitSeconds)

        while let line = await readLineOffMainThread() {
            watchdog.suspend()

            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let data = trimmed.data(using: .utf8) {
                let response: TranslateResponse
                if let request = try? JSONDecoder().decode(TranslateRequest.self, from: data) {
                    response = await handleTranslate(request)
                } else {
                    response = TranslateResponse(
                        ok: false,
                        translatedText: "",
                        resolvedTargetLanguage: "zh-Hans",
                        error: "无效翻译请求 JSON"
                    )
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

    private static func handleTranslate(_ request: TranslateRequest) async -> TranslateResponse {
        let trimmedText = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else {
            return TranslateResponse(
                ok: false,
                translatedText: "",
                resolvedTargetLanguage: request.targetLanguage,
                error: "待翻译文本为空"
            )
        }

        let detectedID: String
        if let explicit = request.sourceLanguage, !explicit.isEmpty, explicit != "auto" {
            detectedID = explicit
        } else {
            detectedID = detectLanguageID(for: trimmedText)
        }

        // Smart flip: if detected source matches requested target (e.g. Chinese -> Chinese), flip to English
        var resolvedTargetID = request.targetLanguage
        if isSameBaseLanguage(detectedID, resolvedTargetID) {
            resolvedTargetID = detectedID.hasPrefix("zh") ? "en-US" : "zh-Hans"
        }

        let sourceLang = Locale.Language(identifier: detectedID)
        let targetLang = Locale.Language(identifier: resolvedTargetID)

        let availability = LanguageAvailability()
        let status = await availability.status(from: sourceLang, to: targetLang)

        switch status {
        case .installed:
            if #available(macOS 26.0, *) {
                do {
                    let session = TranslationSession(installedSource: sourceLang, target: targetLang)
                    let result = try await session.translate(trimmedText)
                    return TranslateResponse(
                        ok: true,
                        translatedText: result.targetText,
                        detectedSourceLanguage: detectedID,
                        resolvedTargetLanguage: resolvedTargetID,
                        needsLanguagePackDownload: false,
                        languagePackInstalled: true
                    )
                } catch {
                    return TranslateResponse(
                        ok: false,
                        translatedText: "",
                        detectedSourceLanguage: detectedID,
                        resolvedTargetLanguage: resolvedTargetID,
                        needsLanguagePackDownload: false,
                        languagePackInstalled: true,
                        error: "系统离线翻译执行失败：\(error.localizedDescription)"
                    )
                }
            } else {
                // On macOS 15.x the offline language pack IS installed; signal host to run seamless SwiftUI session without download prompt.
                return TranslateResponse(
                    ok: false,
                    translatedText: "",
                    detectedSourceLanguage: detectedID,
                    resolvedTargetLanguage: resolvedTargetID,
                    needsLanguagePackDownload: false,
                    languagePackInstalled: true
                )
            }

        case .supported:
            return TranslateResponse(
                ok: false,
                translatedText: "",
                detectedSourceLanguage: detectedID,
                resolvedTargetLanguage: resolvedTargetID,
                needsLanguagePackDownload: true,
                languagePackInstalled: false,
                error: "尚未下载 \(detectedID) → \(resolvedTargetID) 的 macOS 离线语言包"
            )

        case .unsupported:
            return TranslateResponse(
                ok: false,
                translatedText: "",
                detectedSourceLanguage: detectedID,
                resolvedTargetLanguage: resolvedTargetID,
                error: "macOS 原生翻译暂不支持语言对：\(detectedID) → \(resolvedTargetID)"
            )

        @unknown default:
            return TranslateResponse(
                ok: false,
                translatedText: "",
                detectedSourceLanguage: detectedID,
                resolvedTargetLanguage: resolvedTargetID,
                error: "未知语言包状态"
            )
        }
    }

    private static func detectLanguageID(for text: String) -> String {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        if let dominant = recognizer.dominantLanguage {
            switch dominant {
            case .simplifiedChinese: return "zh-Hans"
            case .traditionalChinese: return "zh-Hant"
            case .english: return "en-US"
            case .japanese: return "ja-JP"
            case .korean: return "ko-KR"
            case .french: return "fr-FR"
            case .german: return "de-DE"
            case .spanish: return "es-ES"
            default:
                return dominant.rawValue
            }
        }
        return "en-US"
    }

    private static func isSameBaseLanguage(_ a: String, _ b: String) -> Bool {
        let baseA = a.split(separator: "-").first?.lowercased() ?? a.lowercased()
        let baseB = b.split(separator: "-").first?.lowercased() ?? b.lowercased()
        return baseA == baseB
    }
}
