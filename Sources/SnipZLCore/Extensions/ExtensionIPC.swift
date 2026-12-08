import Foundation

// MARK: - Out-of-Process JSON-RPC Models

public struct OCRRequest: Codable, Sendable, Equatable {
    public let imagePath: String
    public let languages: [String]

    public init(
        imagePath: String,
        languages: [String] = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]
    ) {
        self.imagePath = imagePath
        self.languages = languages
    }
}

public struct OCRResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let rawText: String
    public let mergedText: String
    public let lineCount: Int
    public let error: String?

    public init(ok: Bool, rawText: String, mergedText: String, lineCount: Int, error: String? = nil) {
        self.ok = ok
        self.rawText = rawText
        self.mergedText = mergedText
        self.lineCount = lineCount
        self.error = error
    }
}

public struct TranslateRequest: Codable, Sendable, Equatable {
    public let text: String
    public let sourceLanguage: String?
    public let targetLanguage: String

    public init(text: String, sourceLanguage: String? = nil, targetLanguage: String = "zh-Hans") {
        self.text = text
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
    }
}

public struct TranslateResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let translatedText: String
    public let detectedSourceLanguage: String?
    public let resolvedTargetLanguage: String
    public let needsLanguagePackDownload: Bool
    public let error: String?

    public init(
        ok: Bool,
        translatedText: String,
        detectedSourceLanguage: String? = nil,
        resolvedTargetLanguage: String,
        needsLanguagePackDownload: Bool = false,
        error: String? = nil
    ) {
        self.ok = ok
        self.translatedText = translatedText
        self.detectedSourceLanguage = detectedSourceLanguage
        self.resolvedTargetLanguage = resolvedTargetLanguage
        self.needsLanguagePackDownload = needsLanguagePackDownload
        self.error = error
    }
}

public enum ExtensionIPCError: LocalizedError, Sendable {
    case launchFailed(String)
    case timedOut
    case invalidResponse(String)
    case helperFailed(String)

    public var errorDescription: String? {
        switch self {
        case .launchFailed(let detail): return "无法启动扩展子进程：\(detail)"
        case .timedOut: return "扩展子进程响应超时（已自动终止以保护内存）"
        case .invalidResponse(let detail): return "扩展返回数据格式异常：\(detail)"
        case .helperFailed(let detail): return detail
        }
    }
}

/// Pure paragraph-merging utility shared by OCR Helper and unit tests.
public enum OCRTextPostProcessor {
    /// Merges line-wrapped sentences intelligently while preserving genuine paragraph breaks.
    public static func mergeLines(_ lines: [String]) -> String {
        let cleaned = lines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return "" }

        var result = cleaned[0]
        let terminalPunctuation: Set<Character> = ["。", "！", "？", ".", "!", "?", "：", ":", "；", ";"]

        for idx in 1..<cleaned.count {
            let prev = cleaned[idx - 1]
            let next = cleaned[idx]
            let prevEndsSentence = prev.last.map { terminalPunctuation.contains($0) } ?? false
            let nextStartsBullet = next.hasPrefix("-") || next.hasPrefix("•") || next.hasPrefix("*")

            if prevEndsSentence || nextStartsBullet {
                result += "\n" + next
            } else {
                let needsSpace = isASCIIAlphaNumeric(prev.last) && isASCIIAlphaNumeric(next.first)
                result += (needsSpace ? " " : "") + next
            }
        }
        return result
    }

    private static func isASCIIAlphaNumeric(_ ch: Character?) -> Bool {
        guard let scalar = ch?.unicodeScalars.first, ch?.unicodeScalars.count == 1 else { return false }
        return CharacterSet.alphanumerics.contains(scalar) && scalar.isASCII
    }
}

/// Runs a short-lived isolated extension Helper subprocess via stdin/stdout JSON-RPC.
/// Once the Helper completes and exits, macOS reclaims 100% of Vision / Translation / CoreML memory.
public enum ExtensionIPCClient {
    public static func runRequest<Req: Encodable & Sendable, Res: Decodable & Sendable>(
        executableURL: URL,
        request: Req,
        responseType: Res.Type,
        timeoutSeconds: TimeInterval = 90
    ) async throws -> Res {
        let requestData = try JSONEncoder().encode(request)
        var mutableLine = requestData
        mutableLine.append(0x0A) // newline delimiter
        let lineData = mutableLine

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = executableURL

                let stdinPipe = Pipe()
                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardInput = stdinPipe
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let lock = NSLock()
                var resumed = false
                func finish(_ result: Result<Res, Error>) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(with: result)
                }

                // Timeout watchdog terminates runaway helper cleanly
                let timeoutWork = DispatchWorkItem {
                    if process.isRunning {
                        process.terminate()
                    }
                    finish(.failure(ExtensionIPCError.timedOut))
                }
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + timeoutSeconds,
                    execute: timeoutWork
                )

                do {
                    try process.run()
                } catch {
                    timeoutWork.cancel()
                    finish(.failure(ExtensionIPCError.launchFailed(error.localizedDescription)))
                    return
                }

                stdinPipe.fileHandleForWriting.write(lineData)
                try? stdinPipe.fileHandleForWriting.close()

                let outputData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                timeoutWork.cancel()

                guard !outputData.isEmpty else {
                    let errStr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "无输出"
                    finish(.failure(ExtensionIPCError.invalidResponse(errStr)))
                    return
                }

                // Decode the last non-empty JSON line
                let lines = String(data: outputData, encoding: .utf8)?
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty } ?? []

                guard let lastLine = lines.last,
                      let jsonData = lastLine.data(using: .utf8) else {
                    finish(.failure(ExtensionIPCError.invalidResponse("空响应")))
                    return
                }

                do {
                    let decoded = try JSONDecoder().decode(Res.self, from: jsonData)
                    finish(.success(decoded))
                } catch {
                    finish(.failure(ExtensionIPCError.invalidResponse(error.localizedDescription)))
                }
            }
        }
    }
}
