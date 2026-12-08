import AppKit
import SnipZLCore
import SwiftUI
import Translation

/// Coordinates on-demand extension installation + out-of-process OCR & Offline Translation workflows.
@MainActor
final class ExtensionWorkflowCoordinator {
    private let settings: AppSettings
    private let extensionManager: ExtensionManager
    private var activeWindowController: TextResultWindowController?

    init(settings: AppSettings, extensionManager: ExtensionManager) {
        self.settings = settings
        self.extensionManager = extensionManager
    }

    /// Resolves local dev manifest fallback if running from `build/SnipZL.app` before GitHub Releases are published.
    static func localDevManifestURLString() -> String? {
        let bundleDir = Bundle.main.bundleURL.deletingLastPathComponent()
        let sibling = bundleDir.appendingPathComponent("extensions/extensions-manifest.json")
        if FileManager.default.fileExists(atPath: sibling.path) {
            return sibling.absoluteString
        }
        let cwdManifest = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("build/extensions/extensions-manifest.json")
        if FileManager.default.fileExists(atPath: cwdManifest.path) {
            return cwdManifest.absoluteString
        }
        return nil
    }

    /// Ensures required extension(s) are installed via on-demand secondary download before running the task.
    func ensureExtensionsInstalled(_ required: [ExtensionID]) async -> Bool {
        let missing = required.filter { !extensionManager.isInstalled($0) }
        guard !missing.isEmpty else { return true }

        let names = missing.map(\.displayName).joined(separator: "、")
        let alert = NSAlert()
        alert.messageText = "需要下载按需扩展资源"
        alert.informativeText = """
        即将使用的功能依赖以下按需扩展：\(names)

        • 扩展存放于 ~/Library/Application Support/SnipZL/Extensions/（不增大主程序体积）
        • 下载后执行 SHA-256 校验，并以独立短命子进程运行，闲置 15 秒自动退出释放内存
        • 可随时在「偏好设置 → 扩展与资源」一键卸载
        """
        alert.alertStyle = .informational
        alert.addButton(withTitle: "立即下载并启用")
        alert.addButton(withTitle: "取消")

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else {
            return false
        }

        for extID in missing {
            do {
                _ = try await downloadWithFallback(extID)
            } catch {
                let errAlert = NSAlert()
                errAlert.messageText = "扩展「\(extID.displayName)」下载失败"
                errAlert.informativeText = """
                \(error.localizedDescription)

                如在本地开发测试阶段尚未发布 GitHub Releases，请先运行 ./scripts/package-extensions.sh 生成本地扩展资源包后再试。
                """
                errAlert.alertStyle = .warning
                NSApp.activate(ignoringOtherApps: true)
                errAlert.runModal()
                return false
            }
        }

        EphemeralToastHUD.show("扩展已下载校验并就绪：\(names)")
        return true
    }

    func downloadWithFallback(_ extID: ExtensionID) async throws -> InstalledExtensionMetadata {
        do {
            return try await extensionManager.downloadAndInstall(
                extID,
                manifestURLString: settings.extensionManifestURL
            )
        } catch {
            if let localManifest = Self.localDevManifestURLString() {
                return try await extensionManager.downloadAndInstall(
                    extID,
                    manifestURLString: localManifest
                )
            }
            throw error
        }
    }

    func runOCR(on cgImage: CGImage, autoTranslate: Bool) {
        let required: [ExtensionID] = autoTranslate ? [.ocr, .translate] : [.ocr]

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
            onClose: { [weak self] in
                self?.activeWindowController = nil
            }
        )
        activeWindowController = controller
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
    }

    func teardown() {
        activeWindowController?.close()
        activeWindowController = nil
    }
}

// MARK: - Result ViewModel & SwiftUI Window

private struct LanguageOption: Identifiable, Hashable {
    let id: String
    let label: String

    static let targets: [LanguageOption] = [
        LanguageOption(id: "zh-Hans", label: "简体中文"),
        LanguageOption(id: "en-US", label: "English"),
        LanguageOption(id: "ja-JP", label: "日本語"),
        LanguageOption(id: "ko-KR", label: "한국어"),
        LanguageOption(id: "fr-FR", label: "Français"),
        LanguageOption(id: "de-DE", label: "Deutsch"),
        LanguageOption(id: "es-ES", label: "Español")
    ]
}

@MainActor
private final class TextResultViewModel: ObservableObject {
    @Published var isBusyOCR = false
    @Published var isBusyTranslate = false
    @Published var rawOCRText = ""
    @Published var mergedOCRText = ""
    @Published var editableSourceText = ""
    @Published var useMergedParagraphs = true
    @Published var showTranslationSection = false
    @Published var showBilingualView = true
    @Published var translatedText = ""
    @Published var detectedSourceLanguage: String?
    @Published var targetLanguageID: String
    @Published var errorMessage: String?
    @Published var pendingLanguagePackDownload: (source: String, target: String)?
    @Published var translationDownloadConfig: TranslationSession.Configuration?

    private let settings: AppSettings
    private let extensionManager: ExtensionManager
    private unowned let coordinator: ExtensionWorkflowCoordinator

    init(
        settings: AppSettings,
        extensionManager: ExtensionManager,
        coordinator: ExtensionWorkflowCoordinator,
        autoTranslate: Bool
    ) {
        self.settings = settings
        self.extensionManager = extensionManager
        self.coordinator = coordinator
        self.targetLanguageID = settings.translateTargetLanguage
        self.showTranslationSection = autoTranslate
    }

    func executeOCR(on cgImage: CGImage, thenTranslate: Bool) {
        isBusyOCR = true
        errorMessage = nil

        // Persist image to ephemeral temp file for out-of-process OCR Helper, deleted right after recognition
        guard let pngData = AnnotationRenderer.encode(image: cgImage, format: .png) else {
            isBusyOCR = false
            errorMessage = "无法编码截图数据"
            return
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("snipzl_ocr_\(UUID().uuidString).png")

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
                    request: OCRRequest(imagePath: tempURL.path),
                    responseType: OCRResponse.self
                )

                guard response.ok else {
                    self.errorMessage = response.error ?? "文字识别失败"
                    return
                }

                self.rawOCRText = response.rawText
                self.mergedOCRText = response.mergedText
                self.editableSourceText = self.useMergedParagraphs ? response.mergedText : response.rawText

                if self.editableSourceText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.errorMessage = "未在选区内识别到文字"
                    return
                }

                if thenTranslate {
                    self.showTranslationSection = true
                    await self.executeTranslation()
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func toggleParagraphMerge(_ merge: Bool) {
        useMergedParagraphs = merge
        editableSourceText = merge ? mergedOCRText : rawOCRText
    }

    func executeTranslation() async {
        let text = editableSourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            errorMessage = "待翻译文本为空"
            return
        }

        showTranslationSection = true
        errorMessage = nil
        pendingLanguagePackDownload = nil
        settings.translateTargetLanguage = targetLanguageID

        guard await coordinator.ensureExtensionsInstalled([.translate]) else {
            return
        }

        isBusyTranslate = true
        defer { isBusyTranslate = false }

        do {
            let execURL = try extensionManager.executableURL(for: .translate)
            let response = try await ExtensionIPCClient.runRequest(
                executableURL: execURL,
                request: TranslateRequest(text: text, sourceLanguage: nil, targetLanguage: targetLanguageID),
                responseType: TranslateResponse.self
            )

            detectedSourceLanguage = response.detectedSourceLanguage
            targetLanguageID = response.resolvedTargetLanguage

            if response.ok {
                translatedText = response.translatedText
            } else if response.needsLanguagePackDownload {
                let src = response.detectedSourceLanguage ?? "en-US"
                let dst = response.resolvedTargetLanguage
                pendingLanguagePackDownload = (source: src, target: dst)
                errorMessage = response.error
            } else {
                errorMessage = response.error ?? "离线翻译失败"
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func triggerSystemLanguagePackDownload() {
        guard let pair = pendingLanguagePackDownload else { return }
        translationDownloadConfig = TranslationSession.Configuration(
            source: Locale.Language(identifier: pair.source),
            target: Locale.Language(identifier: pair.target)
        )
    }
}

private struct TextResultView: View {
    @ObservedObject var vm: TextResultViewModel
    @Binding var isPinned: Bool
    let onCopyAndMaybeClose: (String) -> Void

    var body: some View {
        VStack(spacing: 10) {
            // Header toolbar
            HStack(spacing: 8) {
                Text(vm.showTranslationSection ? "文字提取与离线翻译" : "文字提取（OCR）")
                    .font(.headline)

                Spacer()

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
                HStack(spacing: 8) {
                    Text("源语言：\(vm.detectedSourceLanguage ?? "自动检测")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Image(systemName: "arrow.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("目标语言", selection: $vm.targetLanguageID) {
                        ForEach(LanguageOption.targets) { opt in
                            Text(opt.label).tag(opt.id)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 110)
                    .controlSize(.small)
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
                    .disabled(vm.isBusyTranslate)
                }
            }

            if let error = vm.errorMessage {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.caption)
                    Spacer()
                    if vm.pendingLanguagePackDownload != nil {
                        Button("下载系统离线语言包") {
                            vm.triggerSystemLanguagePackDownload()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
                .padding(8)
                .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }

            // Content area
            if vm.isBusyOCR {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("正在隔离进程中运行本地 Vision OCR 识别…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if vm.showTranslationSection {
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
                            Text("译文（macOS 原生离线翻译）")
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
            } else {
                TextEditor(text: $vm.editableSourceText)
                    .font(.system(.body))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()

            // Footer action buttons
            HStack(spacing: 8) {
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
        .frame(minWidth: 460, minHeight: 340)
        // Only invoked on demand when a macOS offline language pack needs downloading
        .translationTask(vm.translationDownloadConfig) { session in
            let sourceText = vm.editableSourceText
            nonisolated(unsafe) let safeSession = session
            do {
                try await safeSession.prepareTranslation()
                let response = try await safeSession.translate(sourceText)
                vm.translatedText = response.targetText
                vm.pendingLanguagePackDownload = nil
                vm.errorMessage = nil
                vm.translationDownloadConfig = nil
            } catch {
                vm.errorMessage = "语言包下载或翻译失败：\(error.localizedDescription)"
                vm.translationDownloadConfig = nil
            }
        }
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
        onClose: @escaping () -> Void
    ) {
        self.settings = settings
        self.onClose = onClose
        self.vm = TextResultViewModel(
            settings: settings,
            extensionManager: extensionManager,
            coordinator: coordinator,
            autoTranslate: autoTranslate
        )

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: autoTranslate ? 440 : 360),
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
            onCopyAndMaybeClose: { [weak self] text in
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
                EphemeralToastHUD.show("已复制到剪贴板")
                if self?.settings.ocrAutoCloseAfterCopy == true && self?.vm.showTranslationSection == false {
                    self?.close()
                }
            }
        )
        window.contentViewController = NSHostingController(rootView: rootView)
        vm.executeOCR(on: initialImage, thenTranslate: autoTranslate)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func windowWillClose(_ notification: Notification) {
        window?.contentViewController = nil
        onClose()
    }
}
