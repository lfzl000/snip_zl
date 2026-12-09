import AppKit
import Foundation
import NaturalLanguage
import SnipZLCore
import SwiftUI
import Translation

/// Standalone out-of-process Offline Translation Helper (`com.snipzl.ext.translate`).
/// Executes macOS native `TranslationSession` in an isolated process and exits on EOF or 15s idle.
@main
@MainActor
struct SnipZLTranslateHelperMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { await serveRequests() }
        app.run()
    }

    private static func serveRequests() async {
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
            return await translate(
                request.segments ?? [trimmedText], sourceID: detectedID, targetID: resolvedTargetID, needsDownload: false
            )

        case .supported:
            if request.allowLanguagePackDownload == true {
                return await translate(
                    request.segments ?? [trimmedText], sourceID: detectedID, targetID: resolvedTargetID, needsDownload: true
                )
            }
            return TranslateResponse(
                ok: false,
                translatedText: "",
                detectedSourceLanguage: detectedID,
                resolvedTargetLanguage: resolvedTargetID,
                needsLanguagePackDownload: true,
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

    private static func translate(_ texts: [String], sourceID: String, targetID: String, needsDownload: Bool) async -> TranslateResponse {
        let source = Locale.Language(identifier: sourceID)
        let target = Locale.Language(identifier: targetID)
        do {
            let translated: [String]
            if #available(macOS 26.0, *), !needsDownload {
                let session = TranslationSession(installedSource: source, target: target)
                translated = try await translateBatch(texts, session: session)
            } else {
                translated = try await TranslationWindow().translate(
                    texts, source: source, target: target, needsDownload: needsDownload
                )
            }
            return TranslateResponse(
                ok: true, translatedText: translated.joined(separator: "\n"), detectedSourceLanguage: sourceID,
                resolvedTargetLanguage: targetID, languagePackInstalled: true, translatedSegments: translated
            )
        } catch {
            return TranslateResponse(
                ok: false, translatedText: "", detectedSourceLanguage: sourceID, resolvedTargetLanguage: targetID,
                needsLanguagePackDownload: needsDownload, error: "离线翻译失败：\(error.localizedDescription)"
            )
        }
    }

    fileprivate nonisolated static func translateBatch(_ texts: [String], session: sending TranslationSession) async throws -> [String] {
        if texts.count == 1, let text = texts.first {
            return [try await session.translate(text).targetText]
        }
        let requests = texts.enumerated().map { index, text in
            TranslationSession.Request(sourceText: text, clientIdentifier: String(index))
        }
        let responses = try await session.translations(from: requests)
        var indexed: [String: String] = [:]
        for response in responses {
            if let id = response.clientIdentifier { indexed[id] = response.targetText }
        }
        let translated = texts.indices.compactMap { indexed[String($0)] }
        guard translated.count == texts.count else { throw CocoaError(.coderReadCorrupt) }
        return translated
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

/// macOS 15 vends TranslationSession from a mounted SwiftUI view.
@MainActor
private final class TranslationWindow: NSObject, NSWindowDelegate {
    private var continuation: CheckedContinuation<[String], any Error>?

    func translate(
        _ texts: [String], source: Locale.Language, target: Locale.Language, needsDownload: Bool
    ) async throws -> [String] {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 100),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.title = "SnipZL 离线翻译"
        window.level = .floating
        window.center()

        defer {
            window.delegate = nil
            window.close()
            window.contentView = nil
        }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            window.contentView = NSHostingView(rootView:
                ProgressView("正在准备离线语言包")
                    .padding(24)
                    .translationTask(source: source, target: target) { [weak self] session in
                        nonisolated(unsafe) let session = session
                        do {
                            if needsDownload { try await session.prepareTranslation() }
                            let translated = try await SnipZLTranslateHelperMain.translateBatch(texts, session: session)
                            self?.finish(.success(translated))
                        } catch {
                            self?.finish(.failure(error))
                        }
                    }
            )
            if needsDownload {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            } else {
                window.alphaValue = 0
                window.ignoresMouseEvents = true
                window.orderFrontRegardless()
            }
        }
    }

    func windowWillClose(_ notification: Notification) {
        finish(.failure(CocoaError(.userCancelled)))
    }

    private func finish(_ result: Result<[String], any Error>) {
        let waiting = continuation
        continuation = nil
        waiting?.resume(with: result)
    }
}
