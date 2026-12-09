import Foundation

/// Non-core capabilities delivered as on-demand downloadable extensions / resource modules.
public enum ExtensionID: String, Codable, Sendable, CaseIterable, Identifiable {
    case ocr = "com.snipzl.ext.ocr"
    case translate = "com.snipzl.ext.translate"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .ocr: return "文字提取（OCR）"
        case .translate: return "文本翻译"
        }
    }

    public var summary: String {
        switch self {
        case .ocr:
            return "独立进程运行本地 Vision 文字识别，支持中/英/日/韩自动检测与智能合并断行，任务结束后自动退出释放内存。"
        case .translate:
            return "独立进程调用 macOS 15 原生离线翻译引擎（语言包按需下载），支持与 OCR 联动对照翻译与一键复制。"
        }
    }

    public var dependencies: [ExtensionID] {
        switch self {
        case .ocr: return []
        case .translate: return [.ocr]
        }
    }
}

/// Remote manifest entry for an on-demand downloadable extension package.
public struct ExtensionManifestEntry: Codable, Sendable, Equatable {
    public let id: ExtensionID
    public let version: String
    public let minAppVersion: String
    public let downloadURL: URL
    public let sizeBytes: Int64
    public let sha256: String
    public let executableName: String

    public init(
        id: ExtensionID,
        version: String,
        minAppVersion: String,
        downloadURL: URL,
        sizeBytes: Int64,
        sha256: String,
        executableName: String
    ) {
        self.id = id
        self.version = version
        self.minAppVersion = minAppVersion
        self.downloadURL = downloadURL
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.executableName = executableName
    }
}

public struct ExtensionManifest: Codable, Sendable, Equatable {
    public let schemaVersion: Int
    public let publishedAt: String
    public let modules: [ExtensionManifestEntry]

    public init(schemaVersion: Int = 1, publishedAt: String, modules: [ExtensionManifestEntry]) {
        self.schemaVersion = schemaVersion
        self.publishedAt = publishedAt
        self.modules = modules
    }
}

/// Installation record persisted alongside each installed extension module.
public struct InstalledExtensionMetadata: Codable, Sendable, Equatable {
    public let id: ExtensionID
    public let version: String
    public let sha256: String
    public let executableName: String
    public let sizeBytes: Int64
    public let installedAt: Date

    public init(
        id: ExtensionID,
        version: String,
        sha256: String,
        executableName: String,
        sizeBytes: Int64,
        installedAt: Date = Date()
    ) {
        self.id = id
        self.version = version
        self.sha256 = sha256
        self.executableName = executableName
        self.sizeBytes = sizeBytes
        self.installedAt = installedAt
    }
}

/// Supported language choice descriptor for OCR & Translation preferences.
public struct SupportedLanguageOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let displayName: String

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }

    public static let ocrPresets: [SupportedLanguageOption] = [
        SupportedLanguageOption(id: "zh-Hans", displayName: "简体中文"),
        SupportedLanguageOption(id: "zh-Hant", displayName: "繁體中文"),
        SupportedLanguageOption(id: "en-US", displayName: "English"),
        SupportedLanguageOption(id: "ja-JP", displayName: "日本語"),
        SupportedLanguageOption(id: "ko-KR", displayName: "한국어")
    ]

    public static let translationLanguages: [SupportedLanguageOption] = [
        SupportedLanguageOption(id: "zh-Hans", displayName: "简体中文"),
        SupportedLanguageOption(id: "zh-Hant", displayName: "繁體中文"),
        SupportedLanguageOption(id: "en-US", displayName: "English"),
        SupportedLanguageOption(id: "ja-JP", displayName: "日本語"),
        SupportedLanguageOption(id: "ko-KR", displayName: "한국어"),
        SupportedLanguageOption(id: "fr-FR", displayName: "Français"),
        SupportedLanguageOption(id: "de-DE", displayName: "Deutsch"),
        SupportedLanguageOption(id: "es-ES", displayName: "Español")
    ]
}

/// Real-time download progress snapshot for on-demand extensions.
public struct ExtensionDownloadProgress: Sendable, Equatable {
    public let fraction: Double
    public let downloadedBytes: Int64
    public let totalBytes: Int64
    public let bytesPerSecond: Double

    public init(
        fraction: Double,
        downloadedBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        bytesPerSecond: Double = 0
    ) {
        self.fraction = max(0, min(1, fraction))
        self.downloadedBytes = downloadedBytes
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
    }

    public var formattedSpeed: String {
        guard bytesPerSecond > 1 else { return "--" }
        if bytesPerSecond >= 1024 * 1024 {
            return String(format: "%.1f MB/s", bytesPerSecond / (1024 * 1024))
        }
        return String(format: "%.0f KB/s", bytesPerSecond / 1024)
    }
}

/// UI-facing installation status for each downloadable extension.
public enum ExtensionInstallState: Sendable, Equatable {
    case notInstalled
    case downloading(ExtensionDownloadProgress)
    case verifying
    case installed(InstalledExtensionMetadata)
    case failed(message: String)

    public var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }

    public var installedMetadata: InstalledExtensionMetadata? {
        if case .installed(let meta) = self { return meta }
        return nil
    }

    public var statusLabel: String {
        switch self {
        case .notInstalled:
            return "未安装（按需下载）"
        case .downloading(let progress):
            return String(format: "下载中 %.0f%%（%@）", progress.fraction * 100, progress.formattedSpeed)
        case .verifying:
            return "正在校验哈希与签名…"
        case .installed(let meta):
            return "已安装 v\(meta.version)"
        case .failed(let message):
            return "安装失败：\(message)"
        }
    }
}
