import AppKit
import SnipZLCore
import SwiftUI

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
        .frame(width: 680, height: 500)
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

                LabeledContent("运行模式") {
                    Text("菜单栏常驻（不占 Dock，待机自动回收窗口资源）")
                        .foregroundStyle(.secondary)
                }
            }

            Section("交互反馈") {
                Toggle("截屏 / 复制完成时播放轻提示音", isOn: $settings.playSoundFeedback)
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
                            Label(issue.detail, systemImage: issue.level == .blocking ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(issue.level == .blocking ? .red : .orange)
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

        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(status.summaryText)
                .font(.caption)
                .foregroundStyle(color)
        }
        .frame(minWidth: 96, alignment: .trailing)
    }

    private func handleRecord(_ combo: KeyCombo?, for action: HotkeyAction) {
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
        case .applied:
            feedbackMessage = "已覆盖原绑定，将「\(action.displayName)」设为 \(combo.displayString)。"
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
                Toggle("窗口截图默认包含系统阴影", isOn: $settings.includeWindowShadow)
                Toggle("框选时显示像素放大镜", isOn: $settings.showLoupe)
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

                Picker("录前倒计时", selection: $settings.recordingCountdown) {
                    Text("无倒计时").tag(0)
                    Text("3 秒").tag(3)
                    Text("5 秒").tag(5)
                }

                Toggle("录制时显示鼠标指针", isOn: $settings.recordingShowsCursor)
            }

            Section("音频默认配置（零虚拟声卡驱动）") {
                Toggle("录制系统 / 媒体声音（ScreenCaptureKit 原生）", isOn: $settings.recordingAudio.captureSystemAudio)
                Toggle("录制麦克风声音（macOS 15 原生同步）", isOn: $settings.recordingAudio.captureMicrophone)

                LabeledContent("当前默认模式") {
                    Text(settings.recordingAudio.modeSummary)
                        .foregroundStyle(.secondary)
                }
            }

            Section("录屏完成后") {
                Picker("默认动作", selection: $settings.postRecordingAction) {
                    ForEach(PostRecordingAction.allCases) { action in
                        Text(action.displayName).tag(action)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - On-Demand Downloadable Extensions

private struct ExtensionsSettingsTab: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var extensionManager: ExtensionManager
    @State private var busyID: ExtensionID?
    @State private var noticeText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("二次按需下载扩展与资源")
                    .font(.headline)
                Text("非核心功能独立存放于 \(extensionManager.baseDirectory.path)，采用独立短命子进程运行，闲置 15 秒自动退出释放全部内存。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            if let noticeText {
                Text(noticeText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            List(ExtensionID.allCases) { extID in
                let state = extensionManager.state(for: extID)
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(extID.displayName)
                                .font(.body.weight(.semibold))
                            Text(state.statusLabel)
                                .font(.caption)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    (state.isInstalled ? Color.green : Color.secondary).opacity(0.15),
                                    in: Capsule()
                                )
                        }
                        Text(extID.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Spacer()

                    if state.isInstalled {
                        Button("卸载", role: .destructive) {
                            do {
                                try extensionManager.uninstall(extID)
                                noticeText = "已卸载「\(extID.displayName)」并释放本地磁盘空间。"
                            } catch {
                                noticeText = "卸载失败：\(error.localizedDescription)"
                            }
                        }
                    } else {
                        Button(busyID == extID ? "下载中…" : "下载安装") {
                            downloadExtension(extID)
                        }
                        .disabled(busyID != nil)
                    }
                }
                .padding(.vertical, 4)
            }
            .listStyle(.inset)

            Form {
                Section("扩展偏好与下载源") {
                    TextField("清单地址 (Manifest URL)", text: $settings.extensionManifestURL)
                    Toggle("OCR 复制文本后自动关闭悬浮窗", isOn: $settings.ocrAutoCloseAfterCopy)
                    TextField("默认翻译目标语言代码", text: $settings.translateTargetLanguage)
                }
            }
            .formStyle(.grouped)
            .frame(height: 155)
        }
    }

    private func downloadExtension(_ id: ExtensionID) {
        busyID = id
        noticeText = nil
        Task {
            defer { busyID = nil }
            do {
                let meta: InstalledExtensionMetadata
                do {
                    meta = try await extensionManager.downloadAndInstall(
                        id,
                        manifestURLString: settings.extensionManifestURL
                    )
                } catch {
                    if let localFallback = ExtensionWorkflowCoordinator.localDevManifestURLString() {
                        meta = try await extensionManager.downloadAndInstall(
                            id,
                            manifestURLString: localFallback
                        )
                    } else {
                        throw error
                    }
                }
                let kb = max(1, meta.sizeBytes / 1024)
                noticeText = "已安装 \(id.displayName) v\(meta.version)（\(kb) KB，SHA-256 校验通过）。"
            } catch {
                noticeText = "「\(id.displayName)」下载失败：\(error.localizedDescription)（本地调试可先运行 ./scripts/package-extensions.sh 生成离线清单）"
            }
        }
    }
}

// MARK: - Permissions & About

private struct PermissionsAboutTab: View {
    @State private var permissions = PermissionManager.currentSnapshot()
    @State private var memorySample = MemoryFootprintMonitor.currentSample()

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

            Section("轻量化运行自检") {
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

                LabeledContent("版本与运行基线") {
                    Text("SnipZL v0.1.0 (Phase 1 骨架) · macOS 15.0+ 原生零重依赖")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            permissions = PermissionManager.currentSnapshot()
            memorySample = MemoryFootprintMonitor.currentSample()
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
