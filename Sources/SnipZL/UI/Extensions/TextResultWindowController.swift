import AppKit
import SnipZLCore
import SwiftUI
import UniformTypeIdentifiers

/// Coordinates on-demand extension installation (native download progress card) + out-of-process OCR & Offline Translation workflows.
@MainActor
final class ExtensionWorkflowCoordinator {
    private static let minimumExtensionVersion = "0.2.1"
    private let settings: AppSettings
    private let extensionManager: ExtensionManager
    var onRequestRecapture: ((Bool) -> Void)?

    private var activeWindowController: TextResultWindowController?
    private var activeDownloadController: ExtensionDownloadWindowController?

    init(settings: AppSettings, extensionManager: ExtensionManager) {
        self.settings = settings
        self.extensionManager = extensionManager
    }

    static func manifestSource(configuredURL: String) throws -> String {
        let configured = configuredURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty { return configured }

        let manifest = Bundle.main.bundleURL.deletingLastPathComponent()
            .appendingPathComponent("extensions/extensions-manifest.json")
        guard FileManager.default.fileExists(atPath: manifest.path) else {
            throw ExtensionManagerError.downloadFailed("找不到随附的扩展。请将发布包中的 extensions 文件夹放在 SnipZL.app 旁边，或在设置中填写扩展清单地址。")
        }
        return manifest.absoluteString
    }

    func fetchManifest() async throws -> (manifest: ExtensionManifest, sourceURL: String) {
        let source = try Self.manifestSource(configuredURL: settings.extensionManifestURL)
        return (try await extensionManager.fetchManifest(from: source), source)
    }

    func downloadExtension(
        _ extID: ExtensionID,
        forceRefreshManifest: Bool = false
    ) async throws -> InstalledExtensionMetadata {
        let source = try Self.manifestSource(configuredURL: settings.extensionManifestURL)
        return try await extensionManager.downloadAndInstall(
            extID,
            manifestURLString: source,
            forceRefreshManifest: forceRefreshManifest,
            minimumExtensionVersion: Self.minimumExtensionVersion
        )
    }

    func needsInstallation(_ id: ExtensionID) -> Bool {
        guard let installed = extensionManager.state(for: id).installedMetadata else { return true }
        return ExtensionManager.compareVersions(installed.version, Self.minimumExtensionVersion) == .orderedAscending
    }

    /// Ensures required extension(s) are installed via a native on-demand download card with live progress, speed, cancel, and retry.
    func ensureExtensionsInstalled(_ required: [ExtensionID]) async -> Bool {
        let missing = required.filter { needsInstallation($0) }
        guard !missing.isEmpty else { return true }

        return await withCheckedContinuation { continuation in
            activeDownloadController?.close()
            let controller = ExtensionDownloadWindowController(
                missingExtensions: missing,
                settings: settings,
                extensionManager: extensionManager,
                coordinator: self,
                onFinished: { [weak self] succeeded in
                    self?.activeDownloadController = nil
                    if succeeded {
                        let names = missing.map(\.displayName).joined(separator: "、")
                        EphemeralToastHUD.show("扩展已下载校验并就绪：\(names)")
                    }
                    continuation.resume(returning: succeeded)
                }
            )
            activeDownloadController = controller
            NSApp.activate(ignoringOtherApps: true)
            controller.showWindow(nil)
        }
    }

    func requiredExtensions(autoTranslate: Bool) -> [ExtensionID] {
        autoTranslate && settings.translationProvider == .offline ? [.ocr, .translate] : [.ocr]
    }

    func runOCR(on cgImage: CGImage, autoTranslate: Bool) {
        let required = requiredExtensions(autoTranslate: autoTranslate)

        Task { @MainActor [weak self] in
            guard let self else { return }
            guard await self.ensureExtensionsInstalled(required) else { return }
            self.presentResultWindow(initialImage: cgImage, autoTranslate: autoTranslate)
        }
    }

    private func presentResultWindow(initialImage: CGImage, autoTranslate: Bool) {
        activeWindowController?.close()
        activeWindowController = nil

        let controller = TextResultWindowController(
            initialImage: initialImage,
            autoTranslate: autoTranslate,
            settings: settings,
            extensionManager: extensionManager,
            coordinator: self,
            onRecapture: { [weak self] wantsTranslate in
                self?.activeWindowController?.close()
                self?.activeWindowController = nil
                self?.onRequestRecapture?(wantsTranslate)
            },
            onClose: { [weak self] in
                self?.activeWindowController = nil
            }
        )
        activeWindowController = controller
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
    }

    func teardown() {
        activeDownloadController?.close()
        activeDownloadController = nil
        activeWindowController?.close()
        activeWindowController = nil
        ExtensionHelperSessionPool.shared.shutdownAll()
    }
}

// MARK: - Native On-Demand Download Card (PRD §4.5.3)

@MainActor
private final class ExtensionDownloadCardModel: ObservableObject {
    let missingExtensions: [ExtensionID]
    @Published var manifestEntries: [ExtensionID: ExtensionManifestEntry] = [:]
    @Published var sourceDisplayURL: String
    @Published var isLoadingManifest = false
    @Published var isDownloading = false
    @Published var activeModuleID: ExtensionID?
    @Published var errorMessage: String?

    private let settings: AppSettings
    private let extensionManager: ExtensionManager
    private unowned let coordinator: ExtensionWorkflowCoordinator
    private var runTask: Task<Void, Never>?

    init(
        missingExtensions: [ExtensionID],
        settings: AppSettings,
        extensionManager: ExtensionManager,
        coordinator: ExtensionWorkflowCoordinator
    ) {
        self.missingExtensions = missingExtensions
        self.settings = settings
        self.extensionManager = extensionManager
        self.coordinator = coordinator
        self.sourceDisplayURL = settings.extensionManifestURL.isEmpty ? "随附扩展" : settings.extensionManifestURL
    }

    func loadManifestMetadata() {
        isLoadingManifest = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isLoadingManifest = false }
            do {
                let (manifest, source) = try await self.coordinator.fetchManifest()
                self.sourceDisplayURL = source
                var map: [ExtensionID: ExtensionManifestEntry] = [:]
                for entry in manifest.modules {
                    map[entry.id] = entry
                }
                self.manifestEntries = map
            } catch {
                if !self.isDownloading { self.errorMessage = error.localizedDescription }
            }
        }
    }

    var totalEstimatedSizeText: String {
        let sum = missingExtensions.compactMap { manifestEntries[$0]?.sizeBytes }.reduce(0, +)
        if sum > 0 {
            return ByteCountFormatter.string(fromByteCount: sum, countStyle: .file)
        }
        return "约 0.5–1.5 MB"
    }

    func startDownload(onCompleted: @escaping () -> Void) {
        guard !isDownloading else { return }
        isDownloading = true
        errorMessage = nil

        runTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isDownloading = false
                self.activeModuleID = nil
            }
            for extID in self.missingExtensions {
                guard !Task.isCancelled else { return }
                if !self.coordinator.needsInstallation(extID) { continue }
                self.activeModuleID = extID
                do {
                    _ = try await self.coordinator.downloadExtension(extID, forceRefreshManifest: false)
                } catch ExtensionManagerError.downloadCancelled {
                    self.errorMessage = "下载已取消，可点击「重试下载」继续。"
                    return
                } catch {
                    self.errorMessage = "\(extID.displayName) 下载失败：\(error.localizedDescription)"
                    return
                }
            }
            onCompleted()
        }
    }

    func cancelActiveDownload() {
        runTask?.cancel()
        runTask = nil
        for extID in missingExtensions {
            extensionManager.cancelDownload(for: extID)
        }
    }
}

private struct ExtensionDownloadCardView: View {
    @ObservedObject var model: ExtensionDownloadCardModel
    @ObservedObject var extensionManager: ExtensionManager
    let onSucceeded: () -> Void
    let onCancelClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("安装或更新扩展资源")
                        .font(.headline)
                    Text("下载校验完成后将自动继续本次操作，无需重新截图")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.missingExtensions) { extID in
                    let state = extensionManager.state(for: extID)
                    let entry = model.manifestEntries[extID]
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(extID.displayName)
                                .font(.subheadline.weight(.semibold))
                            if let entry {
                                Text("v\(entry.version) · \(ByteCountFormatter.string(fromByteCount: entry.sizeBytes, countStyle: .file))")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(state.statusLabel)
                                .font(.caption2)
                                .foregroundStyle(state.isInstalled ? .green : .secondary)
                        }
                        Text(extID.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        if case .downloading(let progress) = state {
                            VStack(alignment: .leading, spacing: 2) {
                                ProgressView(value: progress.fraction)
                                HStack {
                                    Text("\(ByteCountFormatter.string(fromByteCount: progress.downloadedBytes, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: max(progress.totalBytes, progress.downloadedBytes), countStyle: .file))")
                                    Spacer()
                                    Text(progress.formattedSpeed)
                                }
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            }
                        } else if case .verifying = state {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("正在校验 SHA-256 与代码签名…")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(10)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("• 总计下载大小：\(model.totalEstimatedSizeText)（翻译离线语言包将在首次使用对应语种时按需下载）")
                Text("• 存放位置：~/Library/Application Support/SnipZL/Extensions/（独立于主包，不占待机内存）")
                Text("• 下载来源：\(model.sourceDisplayURL)")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)

            if let error = model.errorMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            Divider()

            HStack {
                Button(model.isDownloading ? "取消下载" : "稍后") {
                    if model.isDownloading {
                        model.cancelActiveDownload()
                    } else {
                        onCancelClose()
                    }
                }
                Spacer()
                Button(model.errorMessage != nil ? "重试" : "安装并继续") {
                    model.startDownload(onCompleted: onSucceeded)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isDownloading)
            }
        }
        .padding(16)
        .frame(width: 480)
        .onAppear {
            model.loadManifestMetadata()
        }
    }
}

@MainActor
private final class ExtensionDownloadWindowController: NSWindowController, NSWindowDelegate {
    private let model: ExtensionDownloadCardModel
    private let onFinished: (Bool) -> Void
    private var didFinish = false

    init(
        missingExtensions: [ExtensionID],
        settings: AppSettings,
        extensionManager: ExtensionManager,
        coordinator: ExtensionWorkflowCoordinator,
        onFinished: @escaping (Bool) -> Void
    ) {
        self.model = ExtensionDownloadCardModel(
            missingExtensions: missingExtensions,
            settings: settings,
            extensionManager: extensionManager,
            coordinator: coordinator
        )
        self.onFinished = onFinished

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: true
        )
        window.title = "按需扩展下载 — SnipZL"
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self

        let view = ExtensionDownloadCardView(
            model: model,
            extensionManager: extensionManager,
            onSucceeded: { [weak self] in
                self?.finish(succeeded: true)
            },
            onCancelClose: { [weak self] in
                self?.finish(succeeded: false)
            }
        )
        window.contentViewController = NSHostingController(rootView: view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func finish(succeeded: Bool) {
        guard !didFinish else { return }
        didFinish = true
        close()
        onFinished(succeeded)
    }

    func windowWillClose(_ notification: Notification) {
        model.cancelActiveDownload()
        window?.contentViewController = nil
        if !didFinish {
            didFinish = true
            onFinished(false)
        }
    }
}

// MARK: - Result ViewModel & SwiftUI Window

@MainActor
private final class TextResultViewModel: ObservableObject {
    @Published var isBusyOCR = false
    @Published var isBusyTranslate = false
    @Published var isRepairingExtension = false
    @Published var rawOCRText = ""
    @Published var mergedOCRText = ""
    @Published var editableSourceText = ""
    @Published var ocrBlocks: [OCRTextBlock] = []
    @Published var qrCodes: [String] = []
    @Published var selectedBlockID: Int?
    @Published var previewImage: NSImage?
    @Published var showOriginalOverlayView = false
    @Published var noTextDetected = false

    @Published var useMergedParagraphs = true
    @Published var showTranslationSection = false
    @Published var showBilingualView = true
    @Published var translatedText = ""
    @Published var translationImage: CGImage?
    @Published var showTranslationImage = false
    @Published var isRenderingTranslationImage = false
    @Published var translationEngineLabel = TranslationProvider.offline.displayName
    private var retryImageTranslation = false
    /// `"auto"` means auto-detect via NaturalLanguage.
    @Published var sourceLanguageSelection: String = "auto"
    @Published var detectedSourceLanguage: String?
    @Published var targetLanguageID: String
    @Published var errorMessage: String?
    @Published var failedExtensionID: ExtensionID?
    @Published var needsLanguagePackDownload = false

    private var sourceCGImage: CGImage?
    private var activeTranslationHelper: URL?
    private var translationWindowClosed = false
    private let settings: AppSettings
    private let extensionManager: ExtensionManager
    private unowned let coordinator: ExtensionWorkflowCoordinator

    init(
        initialImage: CGImage,
        settings: AppSettings,
        extensionManager: ExtensionManager,
        coordinator: ExtensionWorkflowCoordinator,
        autoTranslate: Bool
    ) {
        self.sourceCGImage = initialImage
        self.previewImage = NSImage(
            cgImage: initialImage,
            size: NSSize(width: initialImage.width, height: initialImage.height)
        )
        self.settings = settings
        self.extensionManager = extensionManager
        self.coordinator = coordinator
        self.targetLanguageID = settings.translateTargetLanguage
        self.showTranslationSection = autoTranslate
    }

    func releaseImageResources() {
        translationWindowClosed = true
        if let activeTranslationHelper {
            ExtensionHelperSessionPool.shared.invalidate(executableURL: activeTranslationHelper)
        }
        sourceCGImage = nil
        previewImage = nil
        translationImage = nil
        ocrBlocks.removeAll()
    }

    func executeOCR(thenTranslate: Bool) {
        guard let cgImage = sourceCGImage else { return }
        isBusyOCR = true
        errorMessage = nil
        failedExtensionID = nil
        noTextDetected = false

        guard let pngData = AnnotationRenderer.encode(image: cgImage, format: .png) else {
            isBusyOCR = false
            errorMessage = "无法编码截图数据"
            return
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("snipzl_ocr_\(UUID().uuidString).png")
        let languages = settings.ocrRecognitionLanguages

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                try? FileManager.default.removeItem(at: tempURL)
                self.isBusyOCR = false
            }

            do {
                try pngData.write(to: tempURL, options: .atomic)
                let execURL = try self.extensionManager.executableURL(for: .ocr)
                let response = try await ExtensionIPCClient.runRequest(
                    executableURL: execURL,
                    request: OCRRequest(imagePath: tempURL.path, languages: languages),
                    responseType: OCRResponse.self,
                    // A cold Vision model compilation can outlast the regular IPC deadline.
                    timeoutSeconds: 45
                )

                guard response.ok else {
                    self.failedExtensionID = .ocr
                    self.errorMessage = response.error ?? "文字识别失败"
                    return
                }

                self.rawOCRText = response.rawText
                self.mergedOCRText = response.mergedText
                self.ocrBlocks = response.blocks
                self.qrCodes = response.qrCodes
                self.editableSourceText = self.useMergedParagraphs ? response.mergedText : response.rawText

                if self.editableSourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    guard response.qrCodes.isEmpty else { return }
                    self.noTextDetected = true
                    self.errorMessage = "未在选区内检测到文字，可重新框选包含文字的区域。"
                    return
                }

                if thenTranslate {
                    self.showTranslationSection = true
                    await self.executeTranslation()
                }
            } catch {
                self.failedExtensionID = .ocr
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func toggleParagraphMerge(_ merge: Bool) {
        useMergedParagraphs = merge
        editableSourceText = merge ? mergedOCRText : rawOCRText
    }

    func swapLanguages() {
        let effectiveSource = (sourceLanguageSelection == "auto")
            ? (detectedSourceLanguage ?? "en-US")
            : sourceLanguageSelection
        let previousTarget = targetLanguageID
        sourceLanguageSelection = previousTarget
        targetLanguageID = effectiveSource
        settings.translateTargetLanguage = targetLanguageID
        Task { await executeTranslation() }
    }

    func executeTranslation(allowLanguagePackDownload: Bool = false, overlay: Bool = false) async {
        guard !isBusyTranslate, !isRenderingTranslationImage, !translationWindowClosed else { return }
        let original = overlay ? ocrBlocks.map(\.text).joined(separator: "\n") : editableSourceText
        let text = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            errorMessage = "待翻译文本为空"
            return
        }

        showTranslationSection = true
        if !overlay {
            showTranslationImage = false
            translationImage = nil
        }
        retryImageTranslation = overlay
        errorMessage = nil
        failedExtensionID = nil
        needsLanguagePackDownload = false
        let target = targetLanguageID
        let source = sourceLanguageSelection == "auto" ? nil : sourceLanguageSelection
        let provider = settings.translationProvider
        settings.translateTargetLanguage = target

        isBusyTranslate = !overlay
        isRenderingTranslationImage = overlay
        defer {
            isBusyTranslate = false
            isRenderingTranslationImage = false
            activeTranslationHelper = nil
        }

        let segments = overlay ? ocrBlocks.map(\.text) : nil
        do {
            let translations: [String]
            if provider == .offline {
                guard await coordinator.ensureExtensionsInstalled([.translate]), !translationWindowClosed else { return }
                let execURL = try extensionManager.executableURL(for: .translate)
                activeTranslationHelper = execURL
                let response = try await ExtensionIPCClient.runRequest(
                    executableURL: execURL,
                    request: TranslateRequest(
                        text: text, sourceLanguage: source, targetLanguage: target,
                        allowLanguagePackDownload: allowLanguagePackDownload, segments: segments
                    ),
                    responseType: TranslateResponse.self,
                    timeoutSeconds: allowLanguagePackDownload ? 900 : (overlay ? 45 : 12)
                )
                guard !translationWindowClosed else { return }
                detectedSourceLanguage = response.detectedSourceLanguage
                targetLanguageID = response.resolvedTargetLanguage
                guard response.ok else {
                    needsLanguagePackDownload = response.needsLanguagePackDownload
                    if !response.needsLanguagePackDownload { failedExtensionID = .translate }
                    errorMessage = response.error ?? "离线翻译失败。"
                    return
                }
                translations = overlay ? (response.translatedSegments ?? []) : [response.translatedText]
            } else {
                let endpoint = try OnlineTranslation.endpoint(
                    provider: provider, override: settings.translationEndpoints[provider.rawValue] ?? ""
                )
                translations = try await OnlineTranslation.translate(
                    segments ?? [text], source: source, target: target, provider: provider, endpoint: endpoint,
                    model: settings.onlineTranslationModel
                )
            }
            guard !translationWindowClosed else { return }
            if overlay {
                guard let sourceCGImage,
                      let image = TranslatedImageRenderer.render(
                        source: sourceCGImage, blocks: ocrBlocks, translations: translations
                      ) else {
                    errorMessage = "无法合成译图。请确认扩展已更新。"
                    return
                }
                translationImage = image
                showTranslationImage = true
            } else {
                translationEngineLabel = provider.displayName
                translatedText = translations.first ?? ""
            }
        } catch {
            if provider == .offline { failedExtensionID = .translate }
            errorMessage = error.localizedDescription
        }
    }

    func triggerSystemLanguagePackDownload() {
        guard needsLanguagePackDownload else { return }
        let overlay = retryImageTranslation
        Task { await executeTranslation(allowLanguagePackDownload: true, overlay: overlay) }
    }

    func exportTranslationImage() {
        guard let translationImage else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.directoryURL = URL(fileURLWithPath: settings.saveDirectoryPath, isDirectory: true)
        panel.nameFieldStringValue = settings.makeFileName(type: "translation", fileExtension: "png")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let png = AnnotationRenderer.encode(image: translationImage, format: .png) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try png.write(to: url, options: .atomic)
            EphemeralToastHUD.show("已保存译图")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func retryFailedOperation() {
        if failedExtensionID == .translate || showTranslationSection && !editableSourceText.isEmpty {
            let overlay = retryImageTranslation
            Task { await executeTranslation(overlay: overlay) }
        } else {
            executeOCR(thenTranslate: showTranslationSection)
        }
    }

    func repairAndReinstallFailedExtension() {
        guard let extID = failedExtensionID else { return }
        isRepairingExtension = true
        errorMessage = nil
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isRepairingExtension = false }
            do {
                _ = try await self.coordinator.downloadExtension(extID, forceRefreshManifest: true)
                self.failedExtensionID = nil
                EphemeralToastHUD.show("已修复重装扩展「\(extID.displayName)」")
                self.retryFailedOperation()
            } catch {
                self.errorMessage = "修复重装失败：\(error.localizedDescription)"
            }
        }
    }
}

/// Interactive original-image comparison view overlaying recognized Vision text boxes (PRD §4.6.3).
private struct OCRImageOverlayComparisonView: View {
    let image: NSImage
    let blocks: [OCRTextBlock]
    @Binding var selectedBlockID: Int?

    var body: some View {
        VStack(spacing: 6) {
            GeometryReader { geo in
                let imgSize = image.size
                let aspect = imgSize.width / max(1, imgSize.height)
                let fitW = min(geo.size.width, geo.size.height * aspect)
                let fitH = fitW / max(0.01, aspect)

                ZStack(alignment: .topLeading) {
                    Image(nsImage: image)
                        .resizable()
                        .frame(width: fitW, height: fitH)

                    ForEach(blocks) { block in
                        let isSelected = selectedBlockID == block.id
                        Rectangle()
                            .fill(isSelected ? Color.accentColor.opacity(0.28) : Color.yellow.opacity(0.14))
                            .overlay(
                                Rectangle()
                                    .stroke(isSelected ? Color.accentColor : Color.orange.opacity(0.85), lineWidth: isSelected ? 2 : 1)
                            )
                            .frame(
                                width: max(4, block.width * fitW),
                                height: max(4, block.height * fitH)
                            )
                            .offset(
                                x: block.x * fitW,
                                y: block.y * fitH
                            )
                            .onTapGesture {
                                selectedBlockID = block.id
                            }
                            .help(block.text)
                    }
                }
                .frame(width: fitW, height: fitH)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 6))

            if let id = selectedBlockID, let block = blocks.first(where: { $0.id == id }) {
                HStack(spacing: 6) {
                    Text("框选核对：")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Text(block.text)
                        .font(.caption)
                        .textSelection(.enabled)
                        .lineLimit(2)
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
            } else {
                Text("已定位 \(blocks.count) 处文字区域，点击黄色文字框可逐行核对原图")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct TextResultView: View {
    @ObservedObject var vm: TextResultViewModel
    @Binding var isPinned: Bool
    let onRecapture: (Bool) -> Void
    let onCopyAndMaybeClose: (String) -> Void
    let onCloseWindow: () -> Void

    private func labelForLanguage(_ id: String?) -> String {
        guard let id else { return "自动检测" }
        if let found = SupportedLanguageOption.translationLanguages.first(where: { $0.id == id }) {
            return found.displayName
        }
        return id
    }

    var body: some View {
        VStack(spacing: 10) {
            // Header toolbar
            HStack(spacing: 8) {
                Text(vm.showTranslationSection ? "文字提取与离线翻译" : "文字提取（OCR）")
                    .font(.headline)

                Spacer()

                if vm.previewImage != nil {
                    Toggle("原图对照", isOn: $vm.showOriginalOverlayView)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)
                }

                if !vm.showTranslationSection {
                    Toggle("智能合并断行", isOn: Binding(
                        get: { vm.useMergedParagraphs },
                        set: { vm.toggleParagraphMerge($0) }
                    ))
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                }

                Button {
                    isPinned.toggle()
                } label: {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .foregroundStyle(isPinned ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help("窗口置顶")
            }

            if vm.showTranslationSection {
                HStack(spacing: 6) {
                    Picker("源语言", selection: $vm.sourceLanguageSelection) {
                        Text(vm.detectedSourceLanguage == nil ? "自动检测" : "自动（\(labelForLanguage(vm.detectedSourceLanguage))）")
                            .tag("auto")
                        ForEach(SupportedLanguageOption.translationLanguages) { opt in
                            Text(opt.displayName).tag(opt.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 122)
                    .controlSize(.small)
                    .disabled(vm.isBusyTranslate || vm.isRenderingTranslationImage || vm.isBusyOCR)
                    .onChange(of: vm.sourceLanguageSelection) { _, _ in
                        Task { await vm.executeTranslation() }
                    }

                    Button {
                        vm.swapLanguages()
                    } label: {
                        Image(systemName: "arrow.left.arrow.right")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("一键互换源语言与目标语言")
                    .disabled(vm.isBusyTranslate || vm.isRenderingTranslationImage || vm.isBusyOCR)

                    Picker("目标语言", selection: $vm.targetLanguageID) {
                        ForEach(SupportedLanguageOption.translationLanguages) { opt in
                            Text(opt.displayName).tag(opt.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 106)
                    .controlSize(.small)
                    .disabled(vm.isBusyTranslate || vm.isRenderingTranslationImage || vm.isBusyOCR)
                    .onChange(of: vm.targetLanguageID) { _, _ in
                        Task { await vm.executeTranslation() }
                    }

                    Spacer()

                    Toggle("双语对照", isOn: $vm.showBilingualView)
                        .toggleStyle(.checkbox)
                        .controlSize(.small)

                    Button("重新翻译") {
                        Task { await vm.executeTranslation() }
                    }
                    .controlSize(.small)
                    .disabled(vm.isBusyTranslate || vm.isRenderingTranslationImage || vm.isBusyOCR)
                }
            }

            if vm.showTranslationSection, !vm.ocrBlocks.isEmpty {
                HStack {
                    Button(vm.showTranslationImage ? "返回文字译文" : "原位译文预览") {
                        if vm.translationImage != nil {
                            vm.showTranslationImage.toggle()
                        } else {
                            Task { await vm.executeTranslation(overlay: true) }
                        }
                    }
                    .disabled(vm.isBusyOCR || vm.isBusyTranslate || vm.isRenderingTranslationImage)
                    if vm.isRenderingTranslationImage { ProgressView().controlSize(.small) }
                    Spacer()
                    if vm.translationImage != nil {
                        Button("导出译图…", action: vm.exportTranslationImage)
                    }
                }
            }

            if !vm.qrCodes.isEmpty {
                DisclosureGroup("二维码（\(vm.qrCodes.count)）") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(vm.qrCodes, id: \.self) { code in
                                HStack {
                                    Text(code).textSelection(.enabled)
                                    Spacer()
                                    Button("复制") { onCopyAndMaybeClose(code) }
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 140)
                }
            }

            if let error = vm.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption)
                    Spacer()

                    if vm.noTextDetected {
                        Button("重新框选") {
                            onRecapture(vm.showTranslationSection)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        Button("关闭") {
                            onCloseWindow()
                        }
                        .controlSize(.small)
                    } else if vm.needsLanguagePackDownload {
                        Button("下载系统离线语言包") {
                            vm.triggerSystemLanguagePackDownload()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    } else if vm.failedExtensionID != nil {
                        Button("重试") {
                            vm.retryFailedOperation()
                        }
                        .controlSize(.small)
                        .disabled(vm.isRepairingExtension)

                        Button(vm.isRepairingExtension ? "修复中…" : "一键修复重装") {
                            vm.repairAndReinstallFailedExtension()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(vm.isRepairingExtension)
                    }
                }
                .padding(8)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            // Content area (supports side-by-side original image + recognized bounding boxes)
            if vm.showTranslationImage, let image = vm.translationImage {
                GeometryReader { geometry in
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .accessibilityLabel("原位译文预览")
                }
            } else if vm.isBusyOCR {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("正在隔离进程中运行本地 Vision OCR 识别…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    if vm.showOriginalOverlayView, let preview = vm.previewImage {
                        OCRImageOverlayComparisonView(
                            image: preview,
                            blocks: vm.ocrBlocks,
                            selectedBlockID: $vm.selectedBlockID
                        )
                        .frame(minWidth: 220, maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.trailing, 6)
                    }

                    if vm.showTranslationSection {
                        VSplitView {
                            if vm.showBilingualView {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("原文（可编辑）")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    TextEditor(text: $vm.editableSourceText)
                                        .font(.system(.body))
                                        .frame(minHeight: 90)
                                }
                                .padding(.bottom, 4)
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("译文（\(vm.translationEngineLabel)）")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    if vm.isBusyTranslate {
                                        ProgressView().controlSize(.mini)
                                    }
                                }
                                TextEditor(text: $vm.translatedText)
                                    .font(.system(.body))
                                    .frame(minHeight: 110)
                            }
                            .padding(.top, 4)
                        }
                        .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        TextEditor(text: $vm.editableSourceText)
                            .font(.system(.body))
                            .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }

            Divider()

            // Footer action buttons
            HStack(spacing: 8) {
                Button("重新框选") {
                    onRecapture(vm.showTranslationSection)
                }
                .controlSize(.regular)

                if !vm.showTranslationSection {
                    Button {
                        Task { await vm.executeTranslation() }
                    } label: {
                        Label("翻译", systemImage: "translate")
                    }
                    .disabled(vm.editableSourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    Spacer()

                    Button("复制全部") {
                        onCopyAndMaybeClose(vm.editableSourceText)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("c", modifiers: .command)
                    .disabled(vm.editableSourceText.isEmpty)
                } else {
                    Button("复制双语") {
                        let combined = "\(vm.editableSourceText)\n\n\(vm.translatedText)"
                        onCopyAndMaybeClose(combined)
                    }
                    .disabled(vm.translatedText.isEmpty)

                    Spacer()

                    Button("复制译文") {
                        onCopyAndMaybeClose(vm.translatedText)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut("c", modifiers: .command)
                    .disabled(vm.translatedText.isEmpty)
                }
            }
        }
        .padding(14)
        .frame(minWidth: vm.showOriginalOverlayView ? 700 : 500, minHeight: 380)

    }
}

/// Ephemeral floating window for OCR & Translation results. Destroyed completely on close.
@MainActor
final class TextResultWindowController: NSWindowController, NSWindowDelegate {
    private let vm: TextResultViewModel
    private let settings: AppSettings
    private let onClose: () -> Void
    private var isPinned: Bool = false {
        didSet {
            window?.level = isPinned ? .floating : .normal
        }
    }

    init(
        initialImage: CGImage,
        autoTranslate: Bool,
        settings: AppSettings,
        extensionManager: ExtensionManager,
        coordinator: ExtensionWorkflowCoordinator,
        onRecapture: @escaping (Bool) -> Void,
        onClose: @escaping () -> Void
    ) {
        self.settings = settings
        self.onClose = onClose
        self.vm = TextResultViewModel(
            initialImage: initialImage,
            settings: settings,
            extensionManager: extensionManager,
            coordinator: coordinator,
            autoTranslate: autoTranslate
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: autoTranslate ? 460 : 380),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: true
        )
        window.title = autoTranslate ? "截图翻译 — SnipZL" : "文字提取（OCR）— SnipZL"
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self

        let pinBinding = Binding<Bool>(
            get: { [weak self] in self?.isPinned ?? false },
            set: { [weak self] newValue in self?.isPinned = newValue }
        )

        let rootView = TextResultView(
            vm: vm,
            isPinned: pinBinding,
            onRecapture: onRecapture,
            onCopyAndMaybeClose: { [weak self] text in
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
                EphemeralToastHUD.show("已复制到剪贴板")
                if self?.settings.ocrAutoCloseAfterCopy == true && self?.vm.showTranslationSection == false {
                    self?.close()
                }
            },
            onCloseWindow: { [weak self] in
                self?.close()
            }
        )
        window.contentViewController = NSHostingController(rootView: rootView)
        vm.executeOCR(thenTranslate: autoTranslate)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowWillClose(_ notification: Notification) {
        vm.releaseImageResources()
        window?.contentViewController = nil
        onClose()
    }
}
