import CryptoKit
import Foundation

public enum ExtensionManagerError: LocalizedError, Sendable, Equatable {
    case invalidManifestURL
    case moduleNotInManifest(ExtensionID)
    case checksumMismatch(expected: String, actual: String)
    case downloadFailed(String)
    case missingExecutable(ExtensionID)

    public var errorDescription: String? {
        switch self {
        case .invalidManifestURL:
            return "扩展清单地址无效"
        case .moduleNotInManifest(let id):
            return "清单中未找到扩展模块：\(id.displayName)"
        case .checksumMismatch(let expected, let actual):
            return "SHA-256 校验失败（预期 \(expected.prefix(12))…，实际 \(actual.prefix(12))…）"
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
    private let fileManager: FileManager

    public init(
        baseDirectory: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.fileManager = fileManager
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

    /// Parses a remote manifest payload.
    public nonisolated static func decodeManifest(from data: Data) throws -> ExtensionManifest {
        try JSONDecoder().decode(ExtensionManifest.self, from: data)
    }

    /// Fetches the remote extension manifest JSON on demand.
    public func fetchManifest(from urlString: String) async throws -> ExtensionManifest {
        guard let url = URL(string: urlString) else {
            throw ExtensionManagerError.invalidManifestURL
        }
        let (data, response) = try await URLSession.shared.data(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw ExtensionManagerError.downloadFailed("HTTP \(http.statusCode)")
        }
        let manifest = try Self.decodeManifest(from: data)
        availableManifest = manifest
        return manifest
    }

    /// Installs a verified executable payload into the isolated per-module directory.
    /// Used both after remote download and directly in unit tests.
    public func installPayload(
        _ payloadData: Data,
        for entry: ExtensionManifestEntry
    ) throws -> InstalledExtensionMetadata {
        states[entry.id] = .verifying

        let actualHash = Self.sha256Hex(of: payloadData)
        let expectedHash = entry.sha256.lowercased()
        guard actualHash == expectedHash else {
            let err = ExtensionManagerError.checksumMismatch(expected: expectedHash, actual: actualHash)
            states[entry.id] = .failed(message: err.localizedDescription)
            throw err
        }

        let modDir = moduleDirectory(for: entry.id)
        let versionDir = modDir.appendingPathComponent(entry.version, isDirectory: true)
        try fileManager.createDirectory(at: versionDir, withIntermediateDirectories: true)

        let execURL = versionDir.appendingPathComponent(entry.executableName)
        try payloadData.write(to: execURL, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execURL.path)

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

    /// Downloads and installs a module described by the remote manifest.
    public func downloadAndInstall(_ id: ExtensionID, manifestURLString: String) async throws -> InstalledExtensionMetadata {
        states[id] = .downloading(progress: 0.05)

        do {
            let manifest: ExtensionManifest
            if let cached = availableManifest {
                manifest = cached
            } else {
                manifest = try await fetchManifest(from: manifestURLString)
            }

            guard let entry = manifest.modules.first(where: { $0.id == id }) else {
                throw ExtensionManagerError.moduleNotInManifest(id)
            }

            states[id] = .downloading(progress: 0.2)
            let (data, response) = try await URLSession.shared.data(from: entry.downloadURL)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw ExtensionManagerError.downloadFailed("HTTP \(http.statusCode)")
            }
            states[id] = .downloading(progress: 0.9)

            return try installPayload(data, for: entry)
        } catch {
            states[id] = .failed(message: error.localizedDescription)
            throw error
        }
    }

    /// Completely removes an installed extension module from disk to reclaim storage.
    public func uninstall(_ id: ExtensionID) throws {
        let dir = moduleDirectory(for: id)
        if fileManager.fileExists(atPath: dir.path) {
            try fileManager.removeItem(at: dir)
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
