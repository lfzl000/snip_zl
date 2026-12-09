import CryptoKit
import Foundation
import Security

public enum ExtensionManagerError: LocalizedError, Sendable, Equatable {
    case invalidManifestURL
    case moduleNotInManifest(ExtensionID)
    case incompatibleAppVersion(required: String, current: String)
    case checksumMismatch(expected: String, actual: String)
    case codeSignatureInvalid(String)
    case downloadCancelled
    case downloadFailed(String)
    case missingExecutable(ExtensionID)

    public var errorDescription: String? {
        switch self {
        case .invalidManifestURL:
            return "扩展清单地址无效"
        case .moduleNotInManifest(let id):
            return "清单中未找到扩展模块：\(id.displayName)"
        case .incompatibleAppVersion(let required, let current):
            return "该扩展要求 SnipZL ≥ v\(required)（当前为 v\(current)）"
        case .checksumMismatch(let expected, let actual):
            return "SHA-256 校验失败（预期 \(expected.prefix(12))…，实际 \(actual.prefix(12))…）"
        case .codeSignatureInvalid(let detail):
            return "扩展代码签名校验未通过：\(detail)"
        case .downloadCancelled:
            return "已取消扩展下载"
        case .downloadFailed(let detail):
            return "下载失败：\(detail)"
        case .missingExecutable(let id):
            return "扩展 \(id.displayName) 可执行文件缺失，请重新安装"
        }
    }
}

/// Manages on-demand downloadable extension modules outside the `.app` bundle
/// (`~/Library/Application Support/SnipZL/Extensions/`) to preserve code signing and keep the core app minimal.
@MainActor
public final class ExtensionManager: ObservableObject {
    /// Out-of-process Helper idle timeout before automatic `exit(0)` so OS reclaims 100% of Vision/Translation RAM.
    public static let helperIdleExitSeconds: TimeInterval = 15.0

    @Published public private(set) var states: [ExtensionID: ExtensionInstallState] = [:]
    @Published public private(set) var availableManifest: ExtensionManifest?

    public let baseDirectory: URL
    public let currentAppVersion: String
    private let expectedTeamID: String?
    private let fileManager: FileManager
    private var activeDownloadTasks: [ExtensionID: Task<InstalledExtensionMetadata, Error>] = [:]
    private var manifestSource: URL?

    public init(
        baseDirectory: URL? = nil,
        currentAppVersion: String? = nil,
        expectedTeamID: String? = nil,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
        self.currentAppVersion = currentAppVersion
            ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
            ?? "0.1.0"
        self.expectedTeamID = expectedTeamID ?? Self.currentAppTeamIdentifier()

        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.baseDirectory = appSupport
                .appendingPathComponent("SnipZL", isDirectory: true)
                .appendingPathComponent("Extensions", isDirectory: true)
        }

        refreshInstalledStates()
    }

    public func state(for id: ExtensionID) -> ExtensionInstallState {
        states[id] ?? .notInstalled
    }

    public func isInstalled(_ id: ExtensionID) -> Bool {
        state(for: id).isInstalled
    }

    public func isDownloading(_ id: ExtensionID) -> Bool {
        if case .downloading = state(for: id) { return true }
        return false
    }

    /// Returns a newer manifest entry when the remote manifest advertises a higher semantic version.
    public func availableUpdate(for id: ExtensionID) -> ExtensionManifestEntry? {
        guard case .installed(let current) = state(for: id),
              let entry = availableManifest?.modules.first(where: { $0.id == id }) else {
            return nil
        }
        return Self.compareVersions(entry.version, current.version) == .orderedDescending ? entry : nil
    }

    /// Directory isolating a specific extension module outside `SnipZL.app`.
    public func moduleDirectory(for id: ExtensionID) -> URL {
        baseDirectory.appendingPathComponent(id.rawValue, isDirectory: true)
    }

    public func metadataFileURL(for id: ExtensionID) -> URL {
        moduleDirectory(for: id).appendingPathComponent("metadata.json")
    }

    /// Scans the local extension storage directory without launching any Helper process.
    public func refreshInstalledStates() {
        var nextStates: [ExtensionID: ExtensionInstallState] = [:]
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        for id in ExtensionID.allCases {
            let metaURL = metadataFileURL(for: id)
            guard let data = try? Data(contentsOf: metaURL),
                  let meta = try? decoder.decode(InstalledExtensionMetadata.self, from: data) else {
                nextStates[id] = .notInstalled
                continue
            }

            let execURL = moduleDirectory(for: id)
                .appendingPathComponent(meta.version, isDirectory: true)
                .appendingPathComponent(meta.executableName)

            if fileManager.isExecutableFile(atPath: execURL.path) {
                nextStates[id] = .installed(meta)
            } else {
                nextStates[id] = .notInstalled
            }
        }

        states = nextStates
    }

    /// Returns the verified executable URL for an installed out-of-process Helper module.
    public func executableURL(for id: ExtensionID) throws -> URL {
        guard case .installed(let meta) = state(for: id) else {
            throw ExtensionManagerError.missingExecutable(id)
        }
        let url = moduleDirectory(for: id)
            .appendingPathComponent(meta.version, isDirectory: true)
            .appendingPathComponent(meta.executableName)
        guard fileManager.isExecutableFile(atPath: url.path) else {
            throw ExtensionManagerError.missingExecutable(id)
        }
        return url
    }

    /// Computes lowercase hex SHA-256 digest using native CryptoKit.
    public nonisolated static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Compares dot-separated semantic versions (`"0.2.0"` vs `"0.1.9"`).
    public nonisolated static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lParts = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let rParts = rhs.split(separator: ".").map { Int($0) ?? 0 }
        let maxLen = max(lParts.count, rParts.count)
        for idx in 0..<maxLen {
            let l = idx < lParts.count ? lParts[idx] : 0
            let r = idx < rParts.count ? rParts[idx] : 0
            if l < r { return .orderedAscending }
            if l > r { return .orderedDescending }
        }
        return .orderedSame
    }

    /// Reads the host application's Apple Developer Team ID (`nil` for ad-hoc / unsigned dev builds).
    public nonisolated static func currentAppTeamIdentifier() -> String? {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var infoCF: CFDictionary?
        let status = SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF)
        guard status == errSecSuccess, let info = infoCF as? [String: Any] else { return nil }
        if let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String, !teamID.isEmpty {
            return teamID
        }
        return nil
    }

    /// Validates an executable's Apple code signature (strict Team ID match in signed builds; signature integrity for Mach-O in dev builds).
    public nonisolated static func verifyCodeSignature(
        at executableURL: URL,
        expectedTeamID: String?
    ) throws {
        let isMachO = isMachOBinary(at: executableURL)

        // When the host app has a Developer ID Team ID, EVERY helper executable must pass full validity + matching Team ID.
        // In ad-hoc dev builds (`expectedTeamID == nil`), still validate signature integrity for Mach-O binaries.
        guard expectedTeamID != nil || isMachO else {
            return
        }

        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(executableURL as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let staticCode else {
            throw ExtensionManagerError.codeSignatureInvalid("无法读取代码签名（错误码 \(createStatus)）")
        }

        let validStatus = SecStaticCodeCheckValidity(staticCode, [], nil)
        guard validStatus == errSecSuccess else {
            throw ExtensionManagerError.codeSignatureInvalid("二进制签名无效或已被篡改（错误码 \(validStatus)）")
        }

        if let expectedTeamID, !expectedTeamID.isEmpty {
            var infoCF: CFDictionary?
            let infoStatus = SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoCF)
            guard infoStatus == errSecSuccess,
                  let info = infoCF as? [String: Any],
                  let helperTeamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
                  helperTeamID == expectedTeamID else {
                throw ExtensionManagerError.codeSignatureInvalid("开发者签名 Team ID 与主程序不一致")
            }
        }
    }

    private nonisolated static func isMachOBinary(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 4), header.count == 4 else { return false }
        let magic = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        let knownMagics: Set<UInt32> = [
            0xfeedface, 0xcefaedfe, // 32-bit Mach-O
            0xfeedfacf, 0xcffaedfe, // 64-bit Mach-O
            0xcafebabe, 0xbebafeca  // Universal Fat binary
        ]
        return knownMagics.contains(magic)
    }

    /// Parses a remote manifest payload.
    public nonisolated static func decodeManifest(from data: Data) throws -> ExtensionManifest {
        try JSONDecoder().decode(ExtensionManifest.self, from: data)
    }

    /// Fetches the remote extension manifest JSON on demand.
    public func fetchManifest(from urlString: String) async throws -> ExtensionManifest {
        guard let url = URL(string: urlString),
              url.isFileURL || ["https", "http"].contains(url.scheme) else {
            throw ExtensionManagerError.invalidManifestURL
        }
        let data: Data
        let baseURL: URL
        if url.isFileURL {
            data = try Data(contentsOf: url)
            baseURL = url
        } else {
            let (fetched, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw ExtensionManagerError.downloadFailed("HTTP \(http.statusCode)")
            }
            data = fetched
            baseURL = response.url ?? url
        }
        let decoded = try Self.decodeManifest(from: data)
        let modules = try decoded.modules.map { entry in
            guard let downloadURL = URL(string: entry.downloadURL.relativeString, relativeTo: baseURL)?.absoluteURL,
                  (downloadURL.isFileURL && url.isFileURL) || ["https", "http"].contains(downloadURL.scheme) else {
                throw ExtensionManagerError.invalidManifestURL
            }
            return ExtensionManifestEntry(
                id: entry.id, version: entry.version, minAppVersion: entry.minAppVersion,
                downloadURL: downloadURL, sizeBytes: entry.sizeBytes, sha256: entry.sha256,
                executableName: entry.executableName
            )
        }
        let manifest = ExtensionManifest(schemaVersion: decoded.schemaVersion, publishedAt: decoded.publishedAt, modules: modules)
        availableManifest = manifest
        manifestSource = url
        return manifest
    }

    /// Refreshes manifest and returns all installed modules that have a newer version available.
    @discardableResult
    public func checkForUpdates(manifestURLString: String) async throws -> [ExtensionManifestEntry] {
        _ = try await fetchManifest(from: manifestURLString)
        return ExtensionID.allCases.compactMap { availableUpdate(for: $0) }
    }

    /// Installs a verified executable payload into a staging temp path first, validates `minAppVersion`,
    /// SHA-256 hash, and Apple code signature, then atomically moves it into the isolated module directory.
    public func installPayload(
        _ payloadData: Data,
        for entry: ExtensionManifestEntry
    ) throws -> InstalledExtensionMetadata {
        states[entry.id] = .verifying

        // 1. Minimum app version compatibility check
        if Self.compareVersions(currentAppVersion, entry.minAppVersion) == .orderedAscending {
            let err = ExtensionManagerError.incompatibleAppVersion(
                required: entry.minAppVersion,
                current: currentAppVersion
            )
            states[entry.id] = .failed(message: err.localizedDescription)
            throw err
        }

        // 2. SHA-256 integrity check
        let actualHash = Self.sha256Hex(of: payloadData)
        let expectedHash = entry.sha256.lowercased()
        guard actualHash == expectedHash else {
            let err = ExtensionManagerError.checksumMismatch(expected: expectedHash, actual: actualHash)
            states[entry.id] = .failed(message: err.localizedDescription)
            throw err
        }

        // 3. Stage into temp directory and verify Apple code signature BEFORE touching final directory
        let stagingDir = fileManager.temporaryDirectory
            .appendingPathComponent("snipzl_ext_dl_\(UUID().uuidString)", isDirectory: true)
        defer { try? fileManager.removeItem(at: stagingDir) }

        try fileManager.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let stagedExecURL = stagingDir.appendingPathComponent(entry.executableName)
        try payloadData.write(to: stagedExecURL, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stagedExecURL.path)

        do {
            try Self.verifyCodeSignature(at: stagedExecURL, expectedTeamID: expectedTeamID)
        } catch {
            states[entry.id] = .failed(message: error.localizedDescription)
            throw error
        }

        // Terminate any warm helper process from a previous version before replacing files
        if let oldExec = try? executableURL(for: entry.id) {
            ExtensionHelperSessionPool.shared.invalidate(executableURL: oldExec)
        }

        // 4. Atomically install into isolated versioned directory
        let modDir = moduleDirectory(for: entry.id)
        let versionDir = modDir.appendingPathComponent(entry.version, isDirectory: true)
        try fileManager.createDirectory(at: versionDir, withIntermediateDirectories: true)

        let finalExecURL = versionDir.appendingPathComponent(entry.executableName)
        if fileManager.fileExists(atPath: finalExecURL.path) {
            try fileManager.removeItem(at: finalExecURL)
        }
        try fileManager.moveItem(at: stagedExecURL, to: finalExecURL)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: finalExecURL.path)

        // Remove stale old version directories so updates don't waste disk space
        if let siblings = try? fileManager.contentsOfDirectory(at: modDir, includingPropertiesForKeys: nil) {
            for item in siblings {
                if item.lastPathComponent != entry.version && item.lastPathComponent != "metadata.json" {
                    try? fileManager.removeItem(at: item)
                }
            }
        }

        let metadata = InstalledExtensionMetadata(
            id: entry.id,
            version: entry.version,
            sha256: actualHash,
            executableName: entry.executableName,
            sizeBytes: Int64(payloadData.count),
            installedAt: Date()
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let metaData = try encoder.encode(metadata)
        try metaData.write(to: metadataFileURL(for: entry.id), options: .atomic)

        states[entry.id] = .installed(metadata)
        return metadata
    }

    /// Cancels the current transfer while retaining bytes for the next attempt.
    public func cancelDownload(for id: ExtensionID) {
        activeDownloadTasks[id]?.cancel()
    }

    public func downloadAndInstall(
        _ id: ExtensionID,
        manifestURLString: String,
        forceRefreshManifest: Bool = false,
        minimumExtensionVersion: String? = nil
    ) async throws -> InstalledExtensionMetadata {
        if let existingTask = activeDownloadTasks[id] {
            let metadata = try await existingTask.value
            try Self.checkMinimumVersion(metadata.version, minimum: minimumExtensionVersion)
            return metadata
        }

        let previousState = state(for: id)
        states[id] = .downloading(ExtensionDownloadProgress(fraction: 0.0))

        let task = Task<InstalledExtensionMetadata, Error> { @MainActor [weak self] in
            guard let self else { throw ExtensionManagerError.downloadCancelled }
            defer { self.activeDownloadTasks.removeValue(forKey: id) }

            do {
                try Task.checkCancellation()
                let manifest: ExtensionManifest
                if !forceRefreshManifest, self.manifestSource == URL(string: manifestURLString),
                   let cached = self.availableManifest {
                    manifest = cached
                } else {
                    manifest = try await self.fetchManifest(from: manifestURLString)
                }
                guard let entry = manifest.modules.first(where: { $0.id == id }) else {
                    throw ExtensionManagerError.moduleNotInManifest(id)
                }

                try Self.checkMinimumVersion(entry.version, minimum: minimumExtensionVersion)
                let data = try await self.streamDownload(entry: entry)
                try Task.checkCancellation()
                return try self.installPayload(data, for: entry)
            } catch {
                if Task.isCancelled {
                    self.states[id] = previousState
                    throw ExtensionManagerError.downloadCancelled
                }
                self.states[id] = previousState.isInstalled ? previousState : .failed(message: error.localizedDescription)
                throw error
            }
        }

        activeDownloadTasks[id] = task
        return try await task.value
    }

    private static func checkMinimumVersion(_ version: String, minimum: String?) throws {
        if let minimum, compareVersions(version, minimum) == .orderedAscending {
            throw ExtensionManagerError.downloadFailed("当前来源仅提供扩展 \(version)，请使用包含 \(minimum) 或更高版本的清单")
        }
    }

    private func streamDownload(entry: ExtensionManifestEntry) async throws -> Data {
        if entry.downloadURL.isFileURL {
            return try Data(contentsOf: entry.downloadURL)
        }
        guard entry.sizeBytes > 0 else {
            throw ExtensionManagerError.downloadFailed("清单中的扩展大小无效")
        }

        let directory = partialDownloadDirectory(for: entry.id)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        // The digest is also checked by the installer before any payload can run.
        let cacheKey = Self.sha256Hex(of: Data(entry.sha256.lowercased().utf8))
        let partial = directory.appendingPathComponent(cacheKey)
        for item in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where item.lastPathComponent != cacheKey {
            try fileManager.removeItem(at: item)
        }

        var offset = (try? partial.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        if offset >= entry.sizeBytes {
            if offset == entry.sizeBytes,
               let data = try? Data(contentsOf: partial),
               Self.sha256Hex(of: data) == entry.sha256.lowercased() {
                try fileManager.removeItem(at: partial)
                return data
            }
            try fileManager.removeItem(at: partial)
            offset = 0
        }

        var request = URLRequest(url: entry.downloadURL, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }

        let transfer = ExtensionDownloadTransfer()
        let session = URLSession(configuration: .ephemeral, delegate: transfer, delegateQueue: nil)
        let task = session.dataTask(with: request)
        task.resume()
        defer { session.invalidateAndCancel() }

        var events = transfer.events.makeAsyncIterator()
        guard case .response(let http) = try await events.next() else {
            try Task.checkCancellation()
            throw ExtensionManagerError.downloadFailed("下载源没有返回 HTTP 响应")
        }
        switch http.statusCode {
        case 200:
            try Data().write(to: partial, options: .atomic)
            offset = 0
        case 206 where offset > 0:
            let expectedRange = "bytes \(offset)-\(entry.sizeBytes - 1)/\(entry.sizeBytes)"
            guard http.value(forHTTPHeaderField: "Content-Range") == expectedRange else {
                try fileManager.removeItem(at: partial)
                throw ExtensionManagerError.downloadFailed("服务器返回了无效的续传范围，请重试")
            }
        case 416 where offset > 0:
            try fileManager.removeItem(at: partial)
            throw ExtensionManagerError.downloadFailed("服务器无法续传当前片段，请重试")
        default:
            throw ExtensionManagerError.downloadFailed("HTTP \(http.statusCode)")
        }
        try Task.checkCancellation()

        let file = try FileHandle(forWritingTo: partial)
        defer { try? file.close() }
        try file.seek(toOffset: UInt64(offset))
        let start = Date()
        reportProgress(entry, written: offset, offset: offset, start: start)
        var lastReport = Date.distantPast
        var written = offset
        while let event = try await events.next() {
            try Task.checkCancellation()
            guard case .data(let data) = event else {
                throw ExtensionManagerError.downloadFailed("下载源返回了意外的 HTTP 响应")
            }
            guard written + Int64(data.count) <= entry.sizeBytes else {
                try fileManager.removeItem(at: partial)
                throw ExtensionManagerError.downloadFailed("扩展文件超出清单标记的大小")
            }
            try file.write(contentsOf: data)
            written += Int64(data.count)
            let now = Date()
            if now.timeIntervalSince(lastReport) >= 0.08 {
                reportProgress(entry, written: written, offset: offset, start: start)
                lastReport = now
            }
        }
        try Task.checkCancellation()
        guard written == entry.sizeBytes else {
            throw ExtensionManagerError.downloadFailed("下载未完成，请重试")
        }
        reportProgress(entry, written: written, offset: offset, start: start)
        let data = try Data(contentsOf: partial)
        try fileManager.removeItem(at: partial)
        return data
    }

    private func reportProgress(_ entry: ExtensionManifestEntry, written: Int64, offset: Int64, start: Date) {
        states[entry.id] = .downloading(ExtensionDownloadProgress(
            fraction: Double(written) / Double(entry.sizeBytes),
            downloadedBytes: written,
            totalBytes: entry.sizeBytes,
            bytesPerSecond: Double(written - offset) / max(0.05, Date().timeIntervalSince(start))
        ))
    }

    private func partialDownloadDirectory(for id: ExtensionID) -> URL {
        baseDirectory.appendingPathComponent(".downloads", isDirectory: true)
            .appendingPathComponent(id.rawValue, isDirectory: true)
    }

    /// Completely removes an installed extension module from disk to reclaim storage.
    public func uninstall(_ id: ExtensionID) throws {
        guard activeDownloadTasks[id] == nil else {
            throw ExtensionManagerError.downloadFailed("请先取消正在进行的下载")
        }
        if let oldExec = try? executableURL(for: id) {
            ExtensionHelperSessionPool.shared.invalidate(executableURL: oldExec)
        }
        let dir = moduleDirectory(for: id)
        if fileManager.fileExists(atPath: dir.path) {
            try fileManager.removeItem(at: dir)
        }
        let partials = partialDownloadDirectory(for: id)
        if fileManager.fileExists(atPath: partials.path) {
            try fileManager.removeItem(at: partials)
        }
        states[id] = .notInstalled
    }

    /// Computes total disk bytes used by all installed on-demand extensions.
    public func totalInstalledSizeBytes() -> Int64 {
        states.values.reduce(into: Int64(0)) { partial, state in
            if case .installed(let meta) = state {
                partial += meta.sizeBytes
            }
        }
    }
}

/// Delivers received chunks even when the server closes the connection mid-response.
private final class ExtensionDownloadTransfer: NSObject, URLSessionDataDelegate {
    enum Event: Sendable {
        case response(HTTPURLResponse)
        case data(Data)
    }

    let events: AsyncThrowingStream<Event, any Error>
    private let continuation: AsyncThrowingStream<Event, any Error>.Continuation

    override init() {
        (events, continuation) = AsyncThrowingStream.makeStream()
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let response = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        continuation.yield(.response(response))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        continuation.yield(.data(data))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        continuation.finish(throwing: error)
    }
}
