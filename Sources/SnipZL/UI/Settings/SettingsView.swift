import AppKit
import AVFoundation
import SnipZLCore
import SwiftUI
import UniformTypeIdentifiers
import Translation

struct SettingsView: View {
    @ObservedObject var navState: SettingsNavigationState
    @ObservedObject var settings: AppSettings
    @ObservedObject var hotkeyManager: GlobalHotkeyManager
    @ObservedObject var extensionManager: ExtensionManager

    var body: some View {
        TabView(selection: $navState.selectedTab) {
            GeneralSettingsTab(settings: settings)
                .tabItem { Label(SettingsTab.general.title, systemImage: SettingsTab.general.symbolName) }
                .tag(SettingsTab.general)

            ShortcutsSettingsTab(hotkeyManager: hotkeyManager, extensionManager: extensionManager)
                .tabItem { Label(SettingsTab.shortcuts.title, systemImage: SettingsTab.shortcuts.symbolName) }
                .tag(SettingsTab.shortcuts)

            CaptureSettingsTab(settings: settings)
                .tabItem { Label(SettingsTab.capture.title, systemImage: SettingsTab.capture.symbolName) }
                .tag(SettingsTab.capture)

            RecordingSettingsTab(settings: settings)
                .tabItem { Label(SettingsTab.recording.title, systemImage: SettingsTab.recording.symbolName) }
                .tag(SettingsTab.recording)

            ExtensionsSettingsTab(settings: settings, extensionManager: extensionManager)
                .tabItem { Label(SettingsTab.extensions.title, systemImage: SettingsTab.extensions.symbolName) }
                .tag(SettingsTab.extensions)

            PermissionsAboutTab()
                .tabItem { Label(SettingsTab.permissions.title, systemImage: SettingsTab.permissions.symbolName) }
                .tag(SettingsTab.permissions)
        }
        .padding(16)
        .frame(width: 700, height: 540)
    }
}

// MARK: - General

private struct GeneralSettingsTab: View {
    @ObservedObject var settings: AppSettings
    @State private var launchAtLogin = LaunchAtLoginManager.isEnabled
    @State private var launchError: String?

    var body: some View {
        Form {
            Section("启动与驻留") {
                Toggle("开机自动启动（SMAppService 独立运行，无守护进程）", isOn: $launchAtLogin)
                    .onChange(of: launchAtLogin) { _, newValue in
                        do {
                            try LaunchAtLoginManager.setEnabled(newValue)
                            launchError = nil
                        } catch {
                            launchError = error.localizedDescription
                            launchAtLogin = LaunchAtLoginManager.isEnabled
                        }
                    }

                if let launchError {
                    Text("提示：需通过独立打包的 SnipZL.app 启用开机自启（\(launchError)）")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Picker("菜单栏图标样式", selection: $settings.menuBarIconStyle) {
                    ForEach(MenuBarIconStyle.allCases) { style in
                        Label(style.displayName, systemImage: style.symbolName)
                            .tag(style)
                    }
                }

                LabeledContent("运行模式") {
                    Text("菜单栏常驻（不占 Dock，待机自动回收窗口资源）")
                        .foregroundStyle(.secondary)
                }
            }

            Section("交互反馈与通知") {
                Toggle("截屏 / 复制完成时播放轻提示音", isOn: $settings.playSoundFeedback)

                Picker("完成通知样式", selection: $settings.completionNoticeStyle) {
                    ForEach(CompletionNoticeStyle.allCases) { style in
                        Text(style.displayName).tag(style)
                    }
                }

                Toggle("截图过程中右键单击取消退出", isOn: $settings.rightClickCancelsCapture)
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Shortcuts + 4-Level Conflict Detection

private struct ShortcutsSettingsTab: View {
    @ObservedObject var hotkeyManager: GlobalHotkeyManager
    @ObservedObject var extensionManager: ExtensionManager

    @State private var pendingDuplicate: (action: HotkeyAction, combo: KeyCombo, issue: HotkeyConflictIssue)?
    @State private var pendingCommonConfirm: (action: HotkeyAction, combo: KeyCombo, issue: HotkeyConflictIssue)?
    @State private var feedbackMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("全局快捷键与四级冲突检测")
                        .font(.headline)
                    Text("自动检测应用内重复、macOS 系统已启用快捷键（CopySymbolicHotKeys）、通用编辑键及外部全局热键占用。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("重新检测") {
                    hotkeyManager.reverifyAndRegisterAll()
                    feedbackMessage = "已完成全部热键实时冲突复检。"
                }
                Button("恢复默认") {
                    hotkeyManager.resetDefaults()
                    feedbackMessage = "已恢复推荐默认快捷键。"
                }
            }

            if let feedbackMessage {
                Text(feedbackMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }

            List(HotkeyAction.allCases) { action in
                let status = hotkeyManager.status(for: action)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(action.displayName)
                                    .font(.body.weight(.medium))
                                if let ext = action.requiredExtension, !extensionManager.isInstalled(ext) {
                                    Text("按需扩展")
                                        .font(.caption2)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.secondary.opacity(0.15), in: Capsule())
                                }
                            }
                            Text(action.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        statusBadge(for: status)

                        ShortcutRecorderButton(combo: hotkeyManager.binding(for: action)) { newCombo in
                            handleRecord(newCombo, for: action)
                        }
                    }

                    if !status.issues.isEmpty {
                        ForEach(status.issues) { issue in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Label(issue.detail, systemImage: issue.level == .blocking ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(issue.level == .blocking ? .red : .orange)
                                Spacer()
                                if issue.source == .systemSymbolicHotKey {
                                    Button("系统设置…") {
                                        openSystemKeyboardShortcuts()
                                    }
                                    .controlSize(.mini)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .listStyle(.inset)
        }
        .alert(
            "检测到应用内快捷键冲突",
            isPresented: Binding(
                get: { pendingDuplicate != nil },
                set: { if !$0 { pendingDuplicate = nil } }
            ),
            presenting: pendingDuplicate
        ) { pending in
            Button("覆盖替换", role: .destructive) {
                let outcome = hotkeyManager.updateBinding(
                    pending.combo,
                    for: pending.action,
                    replaceInAppDuplicate: true
                )
                presentOutcome(outcome, combo: pending.combo, action: pending.action)
                pendingDuplicate = nil
            }
            Button("取消", role: .cancel) {
                pendingDuplicate = nil
            }
        } message: { pending in
            Text(pending.issue.detail)
        }
        .alert(
            "确认绑定高频通用快捷键？",
            isPresented: Binding(
                get: { pendingCommonConfirm != nil },
                set: { if !$0 { pendingCommonConfirm = nil } }
            ),
            presenting: pendingCommonConfirm
        ) { pending in
            Button("仍然强制绑定", role: .destructive) {
                let outcome = hotkeyManager.updateBinding(
                    pending.combo,
                    for: pending.action,
                    replaceInAppDuplicate: false
                )
                presentOutcome(outcome, combo: pending.combo, action: pending.action)
                pendingCommonConfirm = nil
            }
            Button("取消", role: .cancel) {
                pendingCommonConfirm = nil
            }
        } message: { pending in
            Text(pending.issue.detail)
        }
    }

    @ViewBuilder
    private func statusBadge(for status: HotkeyRegistrationStatus) -> some View {
        let color: Color = {
            switch status {
            case .unbound: return .secondary
            case .active(let w), .standbySessionScoped(let w):
                return w.isEmpty ? .green : .orange
            case .conflictFailed: return .red
            }
        }()

        let tooltip = status.issues.isEmpty
            ? status.summaryText
            : status.issues.map(\.detail).joined(separator: "\n")

        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(status.summaryText)
                .font(.caption)
                .foregroundStyle(color)
        }
        .frame(minWidth: 96, alignment: .trailing)
        .help(tooltip)
    }

    private func openSystemKeyboardShortcuts() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    private func handleRecord(_ combo: KeyCombo?, for action: HotkeyAction) {
        if let combo {
            let previewIssues = hotkeyManager.previewConflicts(for: combo, action: action)
            // L3 High-frequency common shortcut requires explicit user confirmation (PRD §4.2.3)
            let hasBlocking = previewIssues.contains(where: { $0.level == .blocking })
            if !hasBlocking,
               let commonWarn = previewIssues.first(where: { $0.source == .commonApplicationShortcut }) {
                pendingCommonConfirm = (action, combo, commonWarn)
                return
            }
        }

        let outcome = hotkeyManager.updateBinding(combo, for: action, replaceInAppDuplicate: false)
        switch outcome {
        case .applied(let warnings):
            if let combo {
                feedbackMessage = warnings.isEmpty
                    ? "已将「\(action.displayName)」设为 \(combo.displayString)。"
                    : "已绑定 \(combo.displayString)，但检测到 \(warnings.count) 项潜在冲突提示。"
            } else {
                feedbackMessage = "已清除「\(action.displayName)」的快捷键。"
            }
        case .blocked(let issues):
            if let dup = issues.first(where: { $0.source == .inAppDuplicate }), let combo {
                pendingDuplicate = (action, combo, dup)
            } else if let first = issues.first {
                feedbackMessage = "设置未生效：\(first.detail)"
            }
        }
    }

    private func presentOutcome(_ outcome: HotkeyUpdateOutcome, combo: KeyCombo, action: HotkeyAction) {
        switch outcome {
        case .applied(let warnings):
            feedbackMessage = warnings.isEmpty
                ? "已将「\(action.displayName)」设为 \(combo.displayString)。"
                : "已将「\(action.displayName)」设为 \(combo.displayString)（存在 \(warnings.count) 项潜在冲突提醒）。"
        case .blocked(let issues):
            feedbackMessage = issues.first?.detail ?? "热键注册失败"
        }
    }
}

// MARK: - Capture

private struct CaptureSettingsTab: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        Form {
            Section("文件输出") {
                LabeledContent("默认保存目录") {
                    HStack {
                        Text(settings.saveDirectoryPath)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Button("选择…") {
                            chooseSaveDirectory()
                        }
                    }
                }

                TextField("文件名模板", text: $settings.fileNameTemplate)
                LabeledContent("命名预览") {
                    Text(settings.makeFileName(type: "screenshot", fileExtension: settings.imageFormat.fileExtension))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }

                Picker("默认图片格式", selection: $settings.imageFormat) {
                    ForEach(ImageExportFormat.allCases) { format in
                        Text(format.displayName).tag(format)
                    }
                }

                if settings.imageFormat == .jpeg {
                    Slider(value: $settings.jpegQuality, in: 0.5...1.0, step: 0.05) {
                        Text("JPEG 压缩质量（\(Int(settings.jpegQuality * 100))%）")
                    }
                }
            }

            Section("截屏与手动滚动") {
                Toggle("窗口截图默认包含系统圆角阴影（截屏时按住 ⌥ 可临时切换）", isOn: $settings.includeWindowShadow)
                Toggle("框选时显示像素放大镜", isOn: $settings.showLoupe)
                Picker("放大镜色值格式", selection: $settings.loupeColorFormat) {
                    ForEach(LoupeColorFormat.allCases) { fmt in
                        Text(fmt.displayName).tag(fmt)
                    }
                }
                Picker("选区尺寸单位", selection: $settings.dimensionUnit) {
                    ForEach(DimensionUnit.allCases) { unit in
                        Text(unit.displayName).tag(unit)
                    }
                }
                Stepper("滚动截图最大高度：\(settings.maxScrollHeightPoints) pt", value: $settings.maxScrollHeightPoints, in: 5_000...50_000, step: 5_000)
            }
        }
        .formStyle(.grouped)
    }

    private func chooseSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            settings.saveDirectoryPath = url.path
        }
    }
}

// MARK: - Recording

private struct RecordingSettingsTab: View {
    @ObservedObject var settings: AppSettings
    @State private var microphones: [AVCaptureDevice] = []

    var body: some View {
        Form {
            Section("视频参数（macOS 15+ 原生硬件编码）") {
                Picker("默认帧率", selection: $settings.recordingFrameRate) {
                    ForEach(RecordingFrameRate.allCases) { fps in
                        Text(fps.displayName).tag(fps)
                    }
                }

                Picker("视频编码格式", selection: $settings.recordingCodec) {
                    ForEach(RecordingCodec.allCases) { codec in
                        Text(codec.displayName).tag(codec)
                    }
                }

                Picker("默认输出封装格式", selection: $settings.recordingContainer) {
                    ForEach(RecordingContainer.allCases) { container in
                        Text(container.displayName).tag(container)
                    }
                }

                Picker("录前倒计时", selection: $settings.recordingCountdown) {
                    Text("无倒计时").tag(0)
                    Text("3 秒").tag(3)
                    Text("5 秒").tag(5)
                }

                Toggle("录制时显示鼠标指针", isOn: $settings.recordingShowsCursor)
            }

            Section("音频默认配置（零虚拟声卡驱动）") {
                Toggle("录制系统 / 媒体声音（ScreenCaptureKit 原生）", isOn: $settings.recordingAudio.captureSystemAudio)
                Toggle("窗口录制时仅采集该应用声音", isOn: $settings.recordingAudio.captureWindowAppAudioOnly)
                    .disabled(!settings.recordingAudio.captureSystemAudio)
                Toggle("录制麦克风声音（macOS 15 原生同步）", isOn: $settings.recordingAudio.captureMicrophone)
                Toggle("将麦克风与系统声音保存为独立音轨", isOn: $settings.recordingAudio.separateAudioTracks)
                    .help("同时启用麦克风与系统声音时生效。")

                Picker("默认麦克风设备", selection: Binding(
                    get: { settings.recordingAudio.microphoneDeviceID ?? "" },
                    set: { settings.recordingAudio.microphoneDeviceID = $0.isEmpty ? nil : $0 }
                )) {
                    Text("跟随系统默认麦克风").tag("")
                    ForEach(microphones, id: \.uniqueID) { dev in
                        Text(dev.localizedName).tag(dev.uniqueID)
                    }
                }

                LabeledContent("当前默认模式") {
                    Text(settings.recordingAudio.modeSummary)
                        .foregroundStyle(.secondary)
                }
            }

            Section("录屏完成后与选区记忆") {
                Picker("默认动作", selection: $settings.postRecordingAction) {
                    ForEach(PostRecordingAction.allCases) { action in
                        Text(action.displayName).tag(action)
                    }
                }

                if let saved = settings.lastRecordingRegion {
                    LabeledContent("已记住上次区域") {
                        HStack(spacing: 8) {
                            Text("\(Int(saved.width)) × \(Int(saved.height)) pt")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Button("清除") {
                                settings.lastRecordingRegion = nil
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            microphones = AVCaptureDevice.DiscoverySession(
                deviceTypes: [.microphone],
                mediaType: .audio,
                position: .unspecified
            ).devices
        }
    }
}

// MARK: - On-Demand Downloadable Extensions + Offline Language Packs

private struct LanguagePackRowItem: Identifiable {
    let id: String
    let sourceID: String
    let targetID: String
    let label: String
    var statusText: String
    var isInstalled: Bool
    var isDownloadable: Bool
}

private struct ExtensionsSettingsTab: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var extensionManager: ExtensionManager
    @State private var isCheckingUpdates = false
    @State private var noticeText: String?
    @State private var languagePacks: [LanguagePackRowItem] = []
    @State private var downloadPackConfig: TranslationSession.Configuration?
    @State private var onlineAPIKey = ""
    @State private var onlineKeyStatus: String?

    private static let monitoredPairs: [(String, String, String)] = [
        ("en-US", "zh-Hans", "英语 ↔ 简体中文"),
        ("ja-JP", "zh-Hans", "日语 ↔ 简体中文"),
        ("ko-KR", "zh-Hans", "韩语 ↔ 简体中文"),
        ("fr-FR", "zh-Hans", "法语 ↔ 简体中文"),
        ("de-DE", "zh-Hans", "德语 ↔ 简体中文")
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("二次按需下载扩展与资源")
                            .font(.headline)
                        Text("独立存放于 \(extensionManager.baseDirectory.path)（已占 \(ByteCountFormatter.string(fromByteCount: extensionManager.totalInstalledSizeBytes(), countStyle: .file))），闲置 15 秒自动退出。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Spacer()
                    Button(isCheckingUpdates ? "检查中…" : "检查更新") {
                        checkExtensionUpdates()
                    }
                    .disabled(isCheckingUpdates)
                }

                if let noticeText {
                    Text(noticeText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                }

                // Extension modules list
                VStack(spacing: 8) {
                    ForEach(ExtensionID.allCases) { extID in
                        extensionRow(for: extID)
                    }
                }

                // macOS 15+ System Offline Translation Language Packs (PRD §4.5.3 & §4.11.1)
                GroupBox("macOS 系统离线翻译语言包状态") {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("离线翻译语言包由 macOS 系统托管，按需下载后完全断网可用。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("刷新状态") {
                                Task { await refreshLanguagePacks() }
                            }
                            .controlSize(.mini)
                        }

                        ForEach(languagePacks) { item in
                            HStack {
                                Text(item.label)
                                    .font(.caption.weight(.medium))
                                Spacer()
                                Text(item.statusText)
                                    .font(.caption)
                                    .foregroundStyle(item.isInstalled ? .green : .secondary)
                                if item.isDownloadable && !item.isInstalled {
                                    Button("按需下载") {
                                        downloadPackConfig = TranslationSession.Configuration(
                                            source: Locale.Language(identifier: item.sourceID),
                                            target: Locale.Language(identifier: item.targetID)
                                        )
                                    }
                                    .controlSize(.mini)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .padding(6)
                }

                // Extension preferences
                Form {
                    Section("OCR 与翻译偏好设置") {
                        HStack {
                            TextField("扩展清单地址（留空使用随附扩展）", text: $settings.extensionManifestURL)
                            Button("选择清单…", action: chooseManifest)
                        }

                        Toggle("OCR 复制文本后自动关闭悬浮窗", isOn: $settings.ocrAutoCloseAfterCopy)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("OCR 优先识别语言")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 10) {
                                ForEach(SupportedLanguageOption.ocrPresets) { lang in
                                    Toggle(lang.displayName, isOn: Binding(
                                        get: { settings.ocrRecognitionLanguages.contains(lang.id) },
                                        set: { isOn in
                                            var list = settings.ocrRecognitionLanguages
                                            if isOn {
                                                if !list.contains(lang.id) { list.append(lang.id) }
                                            } else if list.count > 1 {
                                                list.removeAll { $0 == lang.id }
                                            }
                                            settings.ocrRecognitionLanguages = list
                                        }
                                    ))
                                    .toggleStyle(.checkbox)
                                    .controlSize(.small)
                                }
                            }
                        }

                        Picker("默认翻译目标语言", selection: $settings.translateTargetLanguage) {
                            ForEach(SupportedLanguageOption.translationLanguages) { lang in
                                Text(lang.displayName).tag(lang.id)
                            }
                        }
                    }
                }
                .formStyle(.grouped)
                .frame(height: 210)
                GroupBox("翻译引擎") {
                    VStack(alignment: .leading, spacing: 8) {
                        Picker("引擎", selection: $settings.translationProvider) {
                            ForEach(TranslationProvider.allCases) { provider in
                                Text(provider.displayName).tag(provider)
                            }
                        }
                        .onChange(of: settings.translationProvider) { _, _ in
                            onlineAPIKey = ""
                            onlineKeyStatus = nil
                        }

                        if settings.translationProvider != .offline {
                            let provider = settings.translationProvider
                            TextField("接口地址", text: Binding(
                                get: { settings.translationEndpoints[provider.rawValue] ?? provider.defaultEndpoint },
                                set: { settings.translationEndpoints[provider.rawValue] = $0 }
                            ))
                            if provider == .openAI {
                                if let endpoint = try? OnlineTranslation.endpoint(
                                    provider: provider, override: settings.translationEndpoints[provider.rawValue] ?? ""
                                ) {
                                    Text("请求地址 \(OnlineTranslation.requestEndpoint(for: endpoint, provider: provider).absoluteString)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                }
                                TextField("模型", text: $settings.onlineTranslationModel)
                            }
                            HStack {
                                SecureField("API 密钥", text: $onlineAPIKey)
                                Button("存入钥匙串") { updateOnlineKey(onlineAPIKey) }
                                    .disabled(onlineAPIKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                Button("移除密钥") { updateOnlineKey(nil) }
                            }
                            Text("在线翻译会将待翻译的文字发送到上述接口。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let onlineKeyStatus {
                                Text(onlineKeyStatus).font(.caption)
                            }
                        }
                    }
                    .padding(6)
                }

            }
        }
        .onAppear {
            Task { await refreshLanguagePacks() }
        }
        .translationTask(downloadPackConfig) { session in
            nonisolated(unsafe) let safeSession = session
            do {
                try await safeSession.prepareTranslation()
                noticeText = "系统离线翻译语言包下载完成。"
            } catch {
                noticeText = "语言包下载未完成：\(error.localizedDescription)"
            }
            downloadPackConfig = nil
            await refreshLanguagePacks()
        }
    }

    @ViewBuilder
    private func extensionRow(for extID: ExtensionID) -> some View {
        let state = extensionManager.state(for: extID)
        let updateEntry = extensionManager.availableUpdate(for: extID)
        let isEnabled = settings.isExtensionEnabled(extID)

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(extID.displayName)
                            .font(.body.weight(.semibold))
                        Text(state.statusLabel)
                            .font(.caption2)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                (state.isInstalled ? Color.green : Color.secondary).opacity(0.15),
                                in: Capsule()
                            )
                        if let meta = state.installedMetadata {
                            Text(ByteCountFormatter.string(fromByteCount: meta.sizeBytes, countStyle: .file))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        if let updateEntry {
                            Text("新版本 v\(updateEntry.version)")
                                .font(.caption2.weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.orange.opacity(0.18), in: Capsule())
                                .foregroundStyle(.orange)
                        }
                    }
                    Text(extID.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                HStack(spacing: 8) {
                    Toggle("启用入口", isOn: Binding(
                        get: { isEnabled },
                        set: { settings.setExtensionEnabled(extID, enabled: $0) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                    .help(isEnabled ? "已启用菜单栏与工具栏入口（点击暂停入口）" : "入口已禁用（点击恢复）")

                    if extensionManager.isDownloading(extID) {
                        Button("取消") {
                            extensionManager.cancelDownload(for: extID)
                        }
                        .controlSize(.small)
                    } else if let _ = updateEntry {
                        Button("更新") {
                            downloadExtension(extID, forceRefresh: false)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    if state.isInstalled {
                        Button("卸载", role: .destructive) {
                            do {
                                try extensionManager.uninstall(extID)
                                noticeText = "已卸载「\(extID.displayName)」并释放本地磁盘空间。"
                            } catch {
                                noticeText = "卸载失败：\(error.localizedDescription)"
                            }
                        }
                        .controlSize(.small)
                        .disabled(extensionManager.isDownloading(extID))
                    } else if !extensionManager.isDownloading(extID) {
                        Button("下载安装") {
                            downloadExtension(extID, forceRefresh: false)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            }

            if case .downloading(let progress) = state {
                HStack(spacing: 8) {
                    ProgressView(value: progress.fraction)
                    Text(progress.formattedSpeed)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 64, alignment: .trailing)
                }
            }
        }
        .padding(10)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private func updateOnlineKey(_ key: String?) {
        do {
            let provider = settings.translationProvider
            let url = try OnlineTranslation.endpoint(provider: provider, override: settings.translationEndpoints[provider.rawValue] ?? "")
            try OnlineTranslation.storeKey(key?.trimmingCharacters(in: .whitespacesAndNewlines), provider: provider, endpoint: url)
            onlineAPIKey = ""
            onlineKeyStatus = key == nil ? "已移除当前接口的密钥。" : "已保存当前接口的密钥。"
        } catch {
            onlineKeyStatus = error.localizedDescription
        }
    }

    private func chooseManifest() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.prompt = "选择清单"
        if panel.runModal() == .OK, let url = panel.url {
            settings.extensionManifestURL = url.absoluteString
        }
    }

    private func checkExtensionUpdates() {
        isCheckingUpdates = true
        noticeText = nil
        Task {
            defer { isCheckingUpdates = false }
            do {
                let source = try ExtensionWorkflowCoordinator.manifestSource(configuredURL: settings.extensionManifestURL)
                let updates = try await extensionManager.checkForUpdates(manifestURLString: source)
                if updates.isEmpty {
                    noticeText = "已检查扩展清单，当前已安装扩展均为最新版本。"
                } else {
                    let names = updates.map { "\($0.id.displayName) v\($0.version)" }.joined(separator: "、")
                    noticeText = "发现可用更新：\(names)。"
                }
            } catch {
                noticeText = "检查更新失败：\(error.localizedDescription)"
            }
        }
    }

    private func downloadExtension(_ id: ExtensionID, forceRefresh: Bool) {
        noticeText = nil
        Task {
            do {
                let source = try ExtensionWorkflowCoordinator.manifestSource(configuredURL: settings.extensionManifestURL)
                let meta = try await extensionManager.downloadAndInstall(
                    id,
                    manifestURLString: source,
                    forceRefreshManifest: forceRefresh
                )
                let sizeText = ByteCountFormatter.string(fromByteCount: meta.sizeBytes, countStyle: .file)
                noticeText = "已安装 \(id.displayName) v\(meta.version)（\(sizeText)，SHA-256 与签名校验通过）。"
            } catch ExtensionManagerError.downloadCancelled {
                noticeText = "已取消下载「\(id.displayName)」。"
            } catch {
                noticeText = "「\(id.displayName)」下载失败：\(error.localizedDescription)"
            }
        }
    }

    private func refreshLanguagePacks() async {
        let availability = LanguageAvailability()
        var rows: [LanguagePackRowItem] = []
        for (src, dst, label) in Self.monitoredPairs {
            let status = await availability.status(
                from: Locale.Language(identifier: src),
                to: Locale.Language(identifier: dst)
            )
            switch status {
            case .installed:
                rows.append(LanguagePackRowItem(id: "\(src)-\(dst)", sourceID: src, targetID: dst, label: label, statusText: "已安装（离线可用）", isInstalled: true, isDownloadable: false))
            case .supported:
                rows.append(LanguagePackRowItem(id: "\(src)-\(dst)", sourceID: src, targetID: dst, label: label, statusText: "未下载（可按需获取）", isInstalled: false, isDownloadable: true))
            case .unsupported:
                rows.append(LanguagePackRowItem(id: "\(src)-\(dst)", sourceID: src, targetID: dst, label: label, statusText: "系统不支持", isInstalled: false, isDownloadable: false))
            @unknown default:
                rows.append(LanguagePackRowItem(id: "\(src)-\(dst)", sourceID: src, targetID: dst, label: label, statusText: "未知状态", isInstalled: false, isDownloadable: false))
            }
        }
        languagePacks = rows
    }
}

// MARK: - Permissions & About

private struct PermissionsAboutTab: View {
    @State private var permissions = PermissionManager.currentSnapshot()
    @State private var memorySample = MemoryFootprintMonitor.currentSample()
    @State private var cacheSummary = TempCacheManager.inspect()
    @State private var cacheNotice: String?

    private var appVersionText: String {
        let shortVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let buildVer = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "SnipZL v\(shortVer) (Build \(buildVer)) · macOS 15.0+ 原生零重依赖"
    }

    var body: some View {
        Form {
            Section("极简系统权限（零辅助功能权限）") {
                permissionRow(
                    kind: .screenRecording,
                    status: permissions.screenRecording,
                    onRequest: {
                        PermissionManager.requestScreenRecordingAccess()
                        permissions = PermissionManager.currentSnapshot()
                    }
                )

                permissionRow(
                    kind: .microphone,
                    status: permissions.microphone,
                    onRequest: {
                        Task {
                            _ = await PermissionManager.requestMicrophoneAccess()
                            permissions = PermissionManager.currentSnapshot()
                        }
                    }
                )

                HStack {
                    Label("辅助功能权限", systemImage: "hand.raised.slash")
                    Spacer()
                    Text("无需申请")
                        .font(.caption)
                        .foregroundStyle(.green)
                }

                Button("刷新权限状态") {
                    permissions = PermissionManager.currentSnapshot()
                }
            }

            Section("轻量化运行自检与临时缓存") {
                LabeledContent("主进程当前物理内存") {
                    HStack(spacing: 8) {
                        if let sample = memorySample {
                            let withinBudget = sample.physicalFootprintMB <= MemoryFootprintMonitor.idleBudgetMB
                            Text("\(sample.formattedPhysicalFootprint)（目标待机 ≤ \(Int(MemoryFootprintMonitor.idleBudgetMB)) MB）")
                                .foregroundStyle(withinBudget ? .green : .orange)
                                .font(.body.monospacedDigit())
                        } else {
                            Text("无法采样")
                        }
                        Button("采样") {
                            memorySample = MemoryFootprintMonitor.currentSample()
                        }
                    }
                }

                LabeledContent("临时缓存占用") {
                    HStack(spacing: 8) {
                        Text("\(cacheSummary.formattedSize)（\(cacheSummary.fileCount) 个临时文件）")
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Button("一键清理") {
                            let freed = TempCacheManager.clearAll()
                            cacheSummary = TempCacheManager.inspect()
                            cacheNotice = freed > 0
                                ? "已释放 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file)) 临时缓存。"
                                : "当前无残留临时缓存。"
                        }
                        .disabled(cacheSummary.fileCount == 0)
                    }
                }

                if let cacheNotice {
                    Text(cacheNotice)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                LabeledContent("版本与运行基线") {
                    Text(appVersionText)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            permissions = PermissionManager.currentSnapshot()
            memorySample = MemoryFootprintMonitor.currentSample()
            cacheSummary = TempCacheManager.inspect()
        }
    }

    @ViewBuilder
    private func permissionRow(
        kind: SystemPermissionKind,
        status: PermissionAuthorizationStatus,
        onRequest: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.displayName)
                Text(kind.usageSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(status.displayName)
                .font(.caption)
                .foregroundStyle(status.isAuthorized ? .green : .orange)
            if !status.isAuthorized {
                Button("授权") {
                    onRequest()
                }
            }
            if let url = kind.systemSettingsURL {
                Button("系统设置") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }
}
