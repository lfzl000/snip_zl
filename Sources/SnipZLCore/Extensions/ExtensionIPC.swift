import CoreGraphics
import Darwin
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

/// Normalized top-left-origin bounding box (`0...1`) for a recognized OCR text line.
public struct OCRTextBlock: Codable, Sendable, Equatable, Identifiable {
    public let id: Int
    public let text: String
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(id: Int, text: String, x: Double, y: Double, width: Double, height: Double) {
        self.id = id
        self.text = text
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var normalizedTopLeftRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

public struct OCRResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let rawText: String
    public let mergedText: String
    public let lineCount: Int
    public let blocks: [OCRTextBlock]
    public let qrCodes: [String]
    public let error: String?

    public init(
        ok: Bool,
        rawText: String,
        mergedText: String,
        lineCount: Int,
        blocks: [OCRTextBlock] = [],
        qrCodes: [String] = [],
        error: String? = nil
    ) {
        self.ok = ok
        self.rawText = rawText
        self.mergedText = mergedText
        self.lineCount = lineCount
        self.blocks = blocks
        self.qrCodes = qrCodes
        self.error = error
    }

    private enum CodingKeys: String, CodingKey {
        case ok, rawText, mergedText, lineCount, blocks, qrCodes, error
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try container.decode(Bool.self, forKey: .ok)
        self.rawText = try container.decode(String.self, forKey: .rawText)
        self.mergedText = try container.decode(String.self, forKey: .mergedText)
        self.lineCount = try container.decode(Int.self, forKey: .lineCount)
        self.blocks = try container.decodeIfPresent([OCRTextBlock].self, forKey: .blocks) ?? []
        self.qrCodes = try container.decodeIfPresent([String].self, forKey: .qrCodes) ?? []
        self.error = try container.decodeIfPresent(String.self, forKey: .error)
    }
}

public struct TranslateRequest: Codable, Sendable, Equatable {
    public let text: String
    public let sourceLanguage: String?
    public let targetLanguage: String
    public let allowLanguagePackDownload: Bool?
    public let segments: [String]?

    public init(
        text: String, sourceLanguage: String? = nil, targetLanguage: String = "zh-Hans",
        allowLanguagePackDownload: Bool? = nil, segments: [String]? = nil
    ) {
        self.text = text
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.allowLanguagePackDownload = allowLanguagePackDownload
        self.segments = segments
    }
}

public struct TranslateResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let translatedText: String
    public let translatedSegments: [String]?
    public let detectedSourceLanguage: String?
    public let resolvedTargetLanguage: String
    public let needsLanguagePackDownload: Bool
    public let languagePackInstalled: Bool
    public let error: String?

    public init(
        ok: Bool,
        translatedText: String,
        detectedSourceLanguage: String? = nil,
        resolvedTargetLanguage: String,
        needsLanguagePackDownload: Bool = false,
        languagePackInstalled: Bool = false,
        translatedSegments: [String]? = nil,
        error: String? = nil
    ) {
        self.ok = ok
        self.translatedText = translatedText
        self.translatedSegments = translatedSegments
        self.detectedSourceLanguage = detectedSourceLanguage
        self.resolvedTargetLanguage = resolvedTargetLanguage
        self.needsLanguagePackDownload = needsLanguagePackDownload
        self.languagePackInstalled = languagePackInstalled
        self.error = error
    }

    private enum CodingKeys: String, CodingKey {
        case ok
        case translatedText
        case translatedSegments
        case detectedSourceLanguage
        case resolvedTargetLanguage
        case needsLanguagePackDownload
        case languagePackInstalled
        case error
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try container.decode(Bool.self, forKey: .ok)
        self.translatedText = try container.decode(String.self, forKey: .translatedText)
        self.translatedSegments = try container.decodeIfPresent([String].self, forKey: .translatedSegments)
        self.detectedSourceLanguage = try container.decodeIfPresent(String.self, forKey: .detectedSourceLanguage)
        self.resolvedTargetLanguage = try container.decode(String.self, forKey: .resolvedTargetLanguage)
        self.needsLanguagePackDownload = try container.decodeIfPresent(Bool.self, forKey: .needsLanguagePackDownload) ?? false
        self.languagePackInstalled = try container.decodeIfPresent(Bool.self, forKey: .languagePackInstalled) ?? false
        self.error = try container.decodeIfPresent(String.self, forKey: .error)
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
        case .timedOut: return "扩展子进程响应超时（已自动终止保护主进程）"
        case .invalidResponse(let detail): return "扩展返回数据格式异常：\(detail)"
        case .helperFailed(let detail): return detail
        }
    }
}

/// Pure paragraph-merging utility shared by OCR Helper and unit tests.
public enum OCRTextPostProcessor {
    /// Groups text by reading order, keeping independent columns separate during paragraph merging.
    public static func readingGroups(_ blocks: [OCRTextBlock]) -> [[OCRTextBlock]] {
        guard !blocks.isEmpty else { return [] }
        let byY = blocks.sorted { ($0.y, $0.x, $0.id) < ($1.y, $1.x, $1.id) }
        guard byY.count >= 4 else { return [orderedRows(byY)] }

        // Try gutters to the right of a line. Both sides must contain vertically overlapping text.
        var best: (left: [OCRTextBlock], right: [OCRTextBlock], spanning: [OCRTextBlock], score: Int)?
        for edge in Set(byY.map { $0.x + $0.width }).sorted() {
            let rightEdge = edge + 0.025
            let left = byY.filter { $0.x + $0.width <= edge }
            let right = byY.filter { $0.x >= rightEdge }
            guard left.count >= 2, right.count >= 2,
                  let leftBottom = left.map({ $0.y + $0.height }).max(),
                  let rightBottom = right.map({ $0.y + $0.height }).max(),
                  max(left[0].y, right[0].y) < min(leftBottom, rightBottom) else { continue }
            let spanning = byY.filter { $0.x < rightEdge && $0.x + $0.width > edge }
            let overlapTop = max(left[0].y, right[0].y)
            let overlapBottom = min(leftBottom, rightBottom)
            guard !spanning.contains(where: { $0.y < overlapBottom && $0.y + $0.height > overlapTop }) else { continue }
            let score = min(left.count, right.count)
            if let best, (score, -spanning.count) <= (best.score, -best.spanning.count) {
                continue
            }
            best = (left, right, spanning, score)
        }
        guard let best else { return [orderedRows(byY)] }

        var groups: [[OCRTextBlock]] = []
        var lowerBound = -Double.infinity
        for separator in best.spanning {
            groups += readingGroups(best.left.filter { $0.y >= lowerBound && $0.y < separator.y })
            groups += readingGroups(best.right.filter { $0.y >= lowerBound && $0.y < separator.y })
            groups.append([separator])
            lowerBound = separator.y
        }
        groups += readingGroups(best.left.filter { $0.y >= lowerBound })
        groups += readingGroups(best.right.filter { $0.y >= lowerBound })
        return groups
    }

    private static func orderedRows(_ byY: [OCRTextBlock]) -> [OCRTextBlock] {
        var result: [OCRTextBlock] = []
        var row: [OCRTextBlock] = []
        for block in byY {
            if let first = row.first, block.y - first.y > min(first.height, block.height) / 2 {
                result += row.sorted { ($0.x, $0.id) < ($1.x, $1.id) }
                row.removeAll(keepingCapacity: true)
            }
            row.append(block)
        }
        return result + row.sorted { ($0.x, $0.id) < ($1.x, $1.id) }
    }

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

/// Manages warm out-of-process Helper sessions that stay alive for at most 15 seconds between consecutive requests,
/// then exit completely so macOS reclaims 100% of Vision / Translation / CoreML physical memory.
public final class ExtensionHelperSessionPool: @unchecked Sendable {
    public static let shared = ExtensionHelperSessionPool()

    private final class ManagedHelperSession: @unchecked Sendable {
        let executableURL: URL
        let idleTimeoutSeconds: TimeInterval
        private let serialQueue: DispatchQueue
        private let stateLock = NSLock()

        private var process: Process?
        private var stdinHandle: FileHandle?
        private var stdoutHandle: FileHandle?
        private var readBuffer = Data()
        private var idleTimer: DispatchSourceTimer?

        init(executableURL: URL, idleTimeoutSeconds: TimeInterval) {
            self.executableURL = executableURL
            self.idleTimeoutSeconds = idleTimeoutSeconds
            self.serialQueue = DispatchQueue(
                label: "com.snipzl.ext.ipc.\(executableURL.lastPathComponent)",
                qos: .userInitiated
            )
        }

        func send(lineData: Data, timeoutSeconds: TimeInterval) async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                serialQueue.async { [weak self] in
                    guard let self else {
                        continuation.resume(throwing: ExtensionIPCError.helperFailed("扩展会话已释放"))
                        return
                    }
                    do {
                        let responseLine = try self.performSynchronizedRequest(
                            lineData: lineData,
                            timeoutSeconds: timeoutSeconds
                        )
                        continuation.resume(returning: responseLine)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }

        func terminate() {
            stateLock.lock()
            let proc = process
            let inHandle = stdinHandle
            let outHandle = stdoutHandle
            let timer = idleTimer
            process = nil
            stdinHandle = nil
            stdoutHandle = nil
            idleTimer = nil
            readBuffer.removeAll(keepingCapacity: false)
            stateLock.unlock()

            timer?.cancel()
            try? inHandle?.close()
            try? outHandle?.close()
            if let proc, proc.isRunning {
                proc.terminate()
            }
        }

        private func performSynchronizedRequest(lineData: Data, timeoutSeconds: TimeInterval) throws -> Data {
            cancelIdleTimer()

            do {
                try ensureProcessRunning()
            } catch {
                terminate()
                throw error
            }

            guard let inHandle = currentStdinHandle(),
                  let outHandle = currentStdoutHandle() else {
                terminate()
                throw ExtensionIPCError.launchFailed("无法建立管道连接")
            }

            let timeoutFlag = AtomicBool()
            let watchdog = DispatchWorkItem { [weak self] in
                timeoutFlag.setTrue()
                self?.terminate()
            }
            DispatchQueue.global(qos: .utility).asyncAfter(
                deadline: .now() + timeoutSeconds,
                execute: watchdog
            )
            defer { watchdog.cancel() }

            do {
                try inHandle.write(contentsOf: lineData)
            } catch {
                terminate()
                throw ExtensionIPCError.helperFailed("向扩展子进程写入请求失败：\(error.localizedDescription)")
            }

            guard let responseData = readNextJSONLine(from: outHandle.fileDescriptor) else {
                terminate()
                if timeoutFlag.value {
                    throw ExtensionIPCError.timedOut
                }
                throw ExtensionIPCError.invalidResponse("扩展子进程意外退出或未返回数据")
            }

            if timeoutFlag.value {
                terminate()
                throw ExtensionIPCError.timedOut
            }

            scheduleIdleTimer()
            return responseData
        }

        private func ensureProcessRunning() throws {
            stateLock.lock()
            let alreadyAlive = process?.isRunning == true && stdinHandle != nil && stdoutHandle != nil
            stateLock.unlock()
            if alreadyAlive { return }

            terminate()

            let proc = Process()
            proc.executableURL = executableURL

            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            proc.standardInput = stdinPipe
            proc.standardOutput = stdoutPipe
            proc.standardError = stderrPipe

            // Drain stderr asynchronously so helper log lines never block stderr pipe buffer
            stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                }
            }

            do {
                try proc.run()
            } catch {
                throw ExtensionIPCError.launchFailed(error.localizedDescription)
            }

            stateLock.lock()
            process = proc
            stdinHandle = stdinPipe.fileHandleForWriting
            stdoutHandle = stdoutPipe.fileHandleForReading
            readBuffer.removeAll(keepingCapacity: false)
            stateLock.unlock()
        }

        private func currentStdinHandle() -> FileHandle? {
            stateLock.lock()
            defer { stateLock.unlock() }
            return stdinHandle
        }

        private func currentStdoutHandle() -> FileHandle? {
            stateLock.lock()
            defer { stateLock.unlock() }
            return stdoutHandle
        }

        private func readNextJSONLine(from fd: Int32) -> Data? {
            var temp = [UInt8](repeating: 0, count: 4096)

            while true {
                if let nlIndex = readBuffer.firstIndex(of: 0x0A) {
                    let line = Data(readBuffer[..<nlIndex])
                    readBuffer.removeSubrange(...nlIndex)
                    if !line.isEmpty {
                        return line
                    }
                    continue
                }

                let bytesRead = Darwin.read(fd, &temp, temp.count)
                if bytesRead > 0 {
                    readBuffer.append(contentsOf: temp[0..<bytesRead])
                } else if bytesRead == 0 {
                    if !readBuffer.isEmpty {
                        let remainder = readBuffer
                        readBuffer.removeAll(keepingCapacity: false)
                        return remainder
                    }
                    return nil
                } else {
                    if errno == EINTR { continue }
                    return nil
                }
            }
        }

        private func cancelIdleTimer() {
            stateLock.lock()
            let timer = idleTimer
            idleTimer = nil
            stateLock.unlock()
            timer?.cancel()
        }

        private func scheduleIdleTimer() {
            cancelIdleTimer()
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + idleTimeoutSeconds)
            timer.setEventHandler { [weak self] in
                self?.terminate()
            }
            stateLock.lock()
            idleTimer = timer
            stateLock.unlock()
            timer.resume()
        }
    }

    private final class AtomicBool: @unchecked Sendable {
        private let lock = NSLock()
        private var flag = false

        var value: Bool {
            lock.lock()
            defer { lock.unlock() }
            return flag
        }

        func setTrue() {
            lock.lock()
            flag = true
            lock.unlock()
        }
    }

    private let lock = NSLock()
    private var sessions: [URL: ManagedHelperSession] = [:]
    private let idleTimeoutSeconds: TimeInterval

    public init(idleTimeoutSeconds: TimeInterval = 15.0) {
        self.idleTimeoutSeconds = idleTimeoutSeconds
    }

    fileprivate func send(
        executableURL: URL,
        lineData: Data,
        timeoutSeconds: TimeInterval
    ) async throws -> Data {
        let session = sessionFor(executableURL)
        return try await session.send(lineData: lineData, timeoutSeconds: timeoutSeconds)
    }

    /// Terminates and evicts any warm helper session for `executableURL` (e.g. before update or uninstall).
    public func invalidate(executableURL: URL) {
        lock.lock()
        let session = sessions.removeValue(forKey: executableURL)
        lock.unlock()
        session?.terminate()
    }

    /// Terminates all warm helper processes immediately (e.g. on application exit).
    public func shutdownAll() {
        lock.lock()
        let active = Array(sessions.values)
        sessions.removeAll()
        lock.unlock()
        for session in active {
            session.terminate()
        }
    }

    private func sessionFor(_ executableURL: URL) -> ManagedHelperSession {
        lock.lock()
        defer { lock.unlock() }
        if let existing = sessions[executableURL] {
            return existing
        }
        let created = ManagedHelperSession(
            executableURL: executableURL,
            idleTimeoutSeconds: idleTimeoutSeconds
        )
        sessions[executableURL] = created
        return created
    }
}

/// Runs isolated extension Helper subprocesses via newline-delimited JSON-RPC over stdin/stdout.
/// Reuses warm helpers for up to 15s of inactivity, then exits completely so OS reclaims 100% of ML RAM.
public enum ExtensionIPCClient {
    public static func runRequest<Req: Encodable & Sendable, Res: Decodable & Sendable>(
        executableURL: URL,
        request: Req,
        responseType: Res.Type,
        timeoutSeconds: TimeInterval = 12,
        reusePool: Bool = true
    ) async throws -> Res {
        let requestData = try JSONEncoder().encode(request)
        var mutableLine = requestData
        mutableLine.append(0x0A)
        let lineData = mutableLine

        let jsonData: Data
        if reusePool {
            jsonData = try await ExtensionHelperSessionPool.shared.send(
                executableURL: executableURL,
                lineData: lineData,
                timeoutSeconds: timeoutSeconds
            )
        } else {
            jsonData = try await runOneShot(
                executableURL: executableURL,
                lineData: lineData,
                timeoutSeconds: timeoutSeconds
            )
        }

        do {
            return try JSONDecoder().decode(Res.self, from: jsonData)
        } catch {
            throw ExtensionIPCError.invalidResponse(error.localizedDescription)
        }
    }

    private static func runOneShot(
        executableURL: URL,
        lineData: Data,
        timeoutSeconds: TimeInterval
    ) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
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
                func finish(_ result: Result<Data, Error>) {
                    lock.lock()
                    defer { lock.unlock() }
                    guard !resumed else { return }
                    resumed = true
                    continuation.resume(with: result)
                }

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

                let lines = String(data: outputData, encoding: .utf8)?
                    .components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty } ?? []

                guard let lastLine = lines.last,
                      let lineBytes = lastLine.data(using: .utf8) else {
                    finish(.failure(ExtensionIPCError.invalidResponse("空响应")))
                    return
                }

                finish(.success(lineBytes))
            }
        }
    }
}
