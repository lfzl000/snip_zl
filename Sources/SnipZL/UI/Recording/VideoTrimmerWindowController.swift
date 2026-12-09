import AppKit
import AVFoundation
import AVKit
import Carbon
import SnipZLCore
import SwiftUI
import UniformTypeIdentifiers

/// Native `AVPlayerLayer` host view without extra AVPlayerView chrome so trimming controls stay crisp and unified.
private struct CleanVideoPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerContainerView {
        let view = PlayerContainerView()
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ nsView: PlayerContainerView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }

    final class PlayerContainerView: NSView {
        let playerLayer = AVPlayerLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            layer?.addSublayer(playerLayer)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }
}

private enum TrimHandleSelection: Equatable {
    case none
    case start
    case end

    var hintLabel: String {
        switch self {
        case .none: return "←/→ 跳转播放头（点击起点/终点滑块后可微调 ±0.1s，⇧ ±1.0s）"
        case .start: return "已选中起点滑块：←/→ 微调 ±0.1s，⇧+←/→ 调整 ±1.0s"
        case .end: return "已选中终点滑块：←/→ 微调 ±0.1s，⇧+←/→ 调整 ±1.0s"
        }
    }
}

@MainActor
private final class VideoTrimmerModel: ObservableObject {
    let sourceURL: URL
    let isTemporaryRecording: Bool
    let player: AVPlayer

    @Published var duration: Double = 0
    @Published var width: Int = 0
    @Published var height: Int = 0
    @Published var startTime: Double = 0
    @Published var endTime: Double = 0
    @Published var currentTime: Double = 0
    @Published var isPlaying: Bool = false
    @Published var filmstrip: [NSImage] = []
    @Published var activeHandle: TrimHandleSelection = .none
    @Published var exportContainer: RecordingContainer
    @Published var preciseTrim = false
    @Published var isCropping = false
    @Published var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    @Published var gifScale = 1.0
    @Published var gifFPS = 15

    var activeCrop: CGRect? {
        crop == CGRect(x: 0, y: 0, width: 1, height: 1) ? nil : crop
    }
    @Published var isExporting: Bool = false
    @Published var exportProgress: Double = 0
    @Published var statusMessage: String?
    @Published var hasSaved: Bool = false
    @Published var lastExportedURL: URL?

    private var timeObserver: Any?

    init(sourceURL: URL, isTemporaryRecording: Bool, defaultContainer: RecordingContainer) {
        self.sourceURL = sourceURL
        self.isTemporaryRecording = isTemporaryRecording
        self.exportContainer = defaultContainer
        self.player = AVPlayer(url: sourceURL)
        installTimeObserver()
        loadAsset()
    }

    var trimmedDuration: Double {
        max(0, endTime - startTime)
    }

    var isFullRange: Bool {
        startTime == 0 && endTime == duration
    }

    private func loadAsset() {
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let meta = try? await VideoTrimExporter.loadMetadata(for: sourceURL) {
                duration = meta.durationSeconds
                width = meta.width
                height = meta.height
                startTime = 0
                endTime = meta.durationSeconds
            }
            let frames = await VideoTrimExporter.generateFilmstrip(for: sourceURL, frameCount: 10)
            filmstrip = frames.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        }
    }

    private func installTimeObserver() {
        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let sec = time.seconds.isFinite ? time.seconds : 0
                self.currentTime = sec
                if self.isPlaying && self.endTime > 0 && sec >= self.endTime - 0.03 {
                    self.seek(to: self.startTime)
                }
            }
        }
    }

    func togglePlayback() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if currentTime < startTime || currentTime >= endTime - 0.05 {
                seek(to: startTime)
            }
            player.play()
            isPlaying = true
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(duration, seconds))
        currentTime = clamped
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func setStart(_ seconds: Double) {
        let clamped = max(0, min(endTime - 0.1, seconds))
        startTime = clamped
        seek(to: clamped)
    }

    func setEnd(_ seconds: Double) {
        let clamped = min(duration, max(startTime + 0.1, seconds))
        endTime = clamped
        seek(to: clamped)
    }

    func nudgeByArrowKey(deltaSeconds: Double) {
        switch activeHandle {
        case .start:
            setStart(startTime + deltaSeconds)
        case .end:
            setEnd(endTime + deltaSeconds)
        case .none:
            seek(to: currentTime + deltaSeconds)
        }
    }

    func teardown() {
        player.pause()
        isPlaying = false
        if let observer = timeObserver {
            player.removeTimeObserver(observer)
            timeObserver = nil
        }
        player.replaceCurrentItem(with: nil)
        filmstrip.removeAll()
    }
}

private struct VideoTrimmerView: View {
    @ObservedObject var model: VideoTrimmerModel
    let onSave: (Bool) -> Void
    let onCopyFile: () -> Void
    let onExportGIF: () -> Void
    let onRevealInFinder: (URL) -> Void
    let onDiscard: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Top bar info
            HStack {
                Text(model.sourceURL.lastPathComponent)
                    .font(.headline)
                    .lineLimit(1)
                if model.width > 0 {
                    Text("\(model.width) × \(model.height)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text("区间：\(VideoTrimExporter.formatTimecode(model.startTime)) — \(VideoTrimExporter.formatTimecode(model.endTime))  (净时长 \(VideoTrimExporter.formatTimecode(model.trimmedDuration)))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            // Video preview area
            CleanVideoPlayerView(player: model.player)
                .overlay {
                    if model.isCropping || model.activeCrop != nil {
                        VideoCropOverlay(crop: $model.crop, videoSize: CGSize(width: model.width, height: model.height),
                                         editable: model.isCropping && !model.isExporting)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)

            // Filmstrip Timeline + Trim Handles
            VStack(spacing: 8) {
                FilmstripTimelineView(model: model)
                    .frame(height: 58)

                // Transport & Fine Nudge controls
                HStack(spacing: 10) {
                    Button {
                        model.togglePlayback()
                    } label: {
                        Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                            .frame(width: 24)
                    }
                    .keyboardShortcut(.space, modifiers: [])

                    Text(VideoTrimExporter.formatTimecode(model.currentTime))
                        .font(.caption.monospacedDigit())
                        .frame(width: 56, alignment: .leading)

                    Divider().frame(height: 16)

                    Button("设为起点 (I)") {
                        model.activeHandle = .start
                        model.setStart(model.currentTime)
                    }
                    .controlSize(.small)
                    .keyboardShortcut("i", modifiers: [])

                    Button("设为终点 (O)") {
                        model.activeHandle = .end
                        model.setEnd(model.currentTime)
                    }
                    .controlSize(.small)
                    .keyboardShortcut("o", modifiers: [])

                    Button("重置全长") {
                        model.startTime = 0
                        model.endTime = model.duration
                    }
                    .controlSize(.small)

                    Spacer()

                    Text(model.activeHandle.hintLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if let exportedURL = model.lastExportedURL {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text("已导出：\(exportedURL.lastPathComponent)")
                            .font(.caption)
                        Spacer()
                        Button("在 Finder 中显示") {
                            onRevealInFinder(exportedURL)
                        }
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))
                } else if let status = model.statusMessage {
                    HStack {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                }

                Divider()

                Toggle("按帧精确裁剪", isOn: $model.preciseTrim)
                    .help("重新编码以按时间轴切点裁剪。关闭时优先无损导出。")
                    .disabled(model.isExporting || model.isFullRange)

                HStack {
                    Toggle("裁切画面", isOn: $model.isCropping)
                        .disabled(model.isExporting || model.width <= 0)
                    if model.activeCrop != nil {
                        Button("重置裁切") { model.crop = CGRect(x: 0, y: 0, width: 1, height: 1) }
                            .disabled(model.isExporting)
                    }
                    Spacer()
                    Picker("GIF 缩放", selection: $model.gifScale) {
                        Text("100%").tag(1.0)
                        Text("75%").tag(0.75)
                        Text("50%").tag(0.5)
                    }.fixedSize()
                    Picker("帧率", selection: $model.gifFPS) {
                        ForEach([10, 15, 20], id: \.self) { Text("\($0) fps").tag($0) }
                    }.fixedSize()
                    Button("导出 GIF…", action: onExportGIF)
                        .disabled(model.isExporting || model.trimmedDuration <= 0)
                }

                // Export Action Bar
                HStack(spacing: 10) {
                    Button(model.hasSaved ? "完成关闭" : "丢弃关闭", role: model.hasSaved ? nil : .destructive) {
                        onDiscard()
                    }
                    .disabled(model.isExporting)

                    Picker("格式", selection: $model.exportContainer) {
                        Text("MP4").tag(RecordingContainer.mp4)
                        Text("MOV").tag(RecordingContainer.mov)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 104)
                    .disabled(model.isExporting)

                    Spacer()

                    if model.isExporting {
                        ProgressView(value: model.exportProgress)
                            .frame(width: 90)
                        Text("\(Int((model.exportProgress * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Button("复制视频文件") {
                        onCopyFile()
                    }
                    .disabled(model.isExporting)
                    .keyboardShortcut("c", modifiers: .command)

                    Button("另存为…") {
                        onSave(true)
                    }
                    .disabled(model.isExporting)
                    .keyboardShortcut("s", modifiers: [.command, .shift])

                    Button("保存 \(model.exportContainer.fileExtension.uppercased())") {
                        onSave(false)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isExporting)
                    .keyboardShortcut("s", modifiers: .command)
                }
            }
            .padding(14)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 740, minHeight: 540)
    }
}

private struct VideoCropOverlay: View {
    @Binding var crop: CGRect
    let videoSize: CGSize
    let editable: Bool
    @State private var dragStart: CGRect?

    private let handles = [
        UnitPoint.topLeading, .top, .topTrailing, .leading, .trailing,
        .bottomLeading, .bottom, .bottomTrailing
    ]

    var body: some View {
        GeometryReader { geometry in
            if videoSize.width > 0, videoSize.height > 0 {
                let factor = min(geometry.size.width / videoSize.width, geometry.size.height / videoSize.height)
                let width = videoSize.width * factor
                let height = videoSize.height * factor
                if width > 0, height > 0 {
                    let box = CGRect(x: crop.minX * width, y: crop.minY * height,
                                     width: crop.width * width, height: crop.height * height)
                    ZStack(alignment: .topLeading) {
                        Path { path in
                            path.addRect(CGRect(x: 0, y: 0, width: width, height: height))
                            path.addRect(box)
                        }
                        .fill(.black.opacity(0.55), style: FillStyle(eoFill: true))
                        .allowsHitTesting(false)

                        Rectangle().strokeBorder(Color.accentColor, lineWidth: 2)
                            .frame(width: box.width, height: box.height)
                            .offset(x: box.minX, y: box.minY)
                            .allowsHitTesting(false)

                        if editable {
                            ForEach(Array(handles.enumerated()), id: \.offset) { _, handle in
                                Circle().fill(.white).overlay(Circle().stroke(Color.accentColor, lineWidth: 2))
                                    .frame(width: 12, height: 12)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                                    .position(x: box.minX + box.width * handle.x, y: box.minY + box.height * handle.y)
                                    .gesture(DragGesture(coordinateSpace: .named("video-frame"))
                                        .onChanged { value in
                                            if dragStart == nil { dragStart = crop }
                                            guard let start = dragStart else { return }
                                            let dx = value.translation.width / width
                                            let dy = value.translation.height / height
                                            let minX = handle.x == 0 ? min(start.maxX - 0.04, max(0, start.minX + dx)) : start.minX
                                            let maxX = handle.x == 1 ? max(start.minX + 0.04, min(1, start.maxX + dx)) : start.maxX
                                            let minY = handle.y == 0 ? min(start.maxY - 0.04, max(0, start.minY + dy)) : start.minY
                                            let maxY = handle.y == 1 ? max(start.minY + 0.04, min(1, start.maxY + dy)) : start.maxY
                                            crop = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
                                        }
                                        .onEnded { _ in dragStart = nil })
                            }
                        }
                    }
                    .frame(width: width, height: height)
                    .coordinateSpace(name: "video-frame")
                    .position(x: geometry.size.width / 2, y: geometry.size.height / 2)
                }
            }
        }
        .allowsHitTesting(editable)
    }
}

private struct FilmstripTimelineView: View {
    @ObservedObject var model: VideoTrimmerModel

    var body: some View {
        GeometryReader { geo in
            let totalW = max(1, geo.size.width)
            let dur = max(0.01, model.duration)
            let startX = CGFloat(model.startTime / dur) * totalW
            let endX = CGFloat(model.endTime / dur) * totalW
            let playX = CGFloat(model.currentTime / dur) * totalW
            let handleW: CGFloat = 14

            ZStack(alignment: .leading) {
                // Keyframe thumbnails strip
                HStack(spacing: 0) {
                    if model.filmstrip.isEmpty {
                        Color.secondary.opacity(0.2)
                    } else {
                        ForEach(Array(model.filmstrip.enumerated()), id: \.offset) { _, img in
                            Image(nsImage: img)
                                .resizable()
                                .scaledToFill()
                                .frame(width: totalW / CGFloat(model.filmstrip.count), height: geo.size.height)
                                .clipped()
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 6))

                // Dimmed excluded left segment
                Rectangle()
                    .fill(Color.black.opacity(0.62))
                    .frame(width: max(0, startX), height: geo.size.height)

                // Dimmed excluded right segment
                Rectangle()
                    .fill(Color.black.opacity(0.62))
                    .frame(width: max(0, totalW - endX), height: geo.size.height)
                    .offset(x: endX)

                // Active yellow trim bracket frame
                RoundedRectangle(cornerRadius: 4)
                    .stroke(Color.yellow, lineWidth: 3)
                    .frame(width: max(handleW * 2, endX - startX), height: geo.size.height)
                    .offset(x: startX)

                // Playhead scrub bar
                Rectangle()
                    .fill(Color.white)
                    .frame(width: 2, height: geo.size.height + 4)
                    .shadow(radius: 1)
                    .offset(x: max(0, min(totalW - 2, playX)))
                    .allowsHitTesting(false)

                // Left handle drag target
                RoundedRectangle(cornerRadius: 4)
                    .fill(model.activeHandle == .start ? Color.orange : Color.yellow)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(model.activeHandle == .start ? Color.white : Color.clear, lineWidth: 1.5)
                    )
                    .overlay(
                        Image(systemName: "chevron.compact.left")
                            .font(.caption.bold())
                            .foregroundStyle(.black)
                    )
                    .frame(width: handleW, height: geo.size.height)
                    .offset(x: max(0, startX))
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                model.activeHandle = .start
                                let sec = Double(value.location.x / totalW) * dur
                                model.setStart(sec)
                            }
                    )

                // Right handle drag target
                RoundedRectangle(cornerRadius: 4)
                    .fill(model.activeHandle == .end ? Color.orange : Color.yellow)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4)
                            .stroke(model.activeHandle == .end ? Color.white : Color.clear, lineWidth: 1.5)
                    )
                    .overlay(
                        Image(systemName: "chevron.compact.right")
                            .font(.caption.bold())
                            .foregroundStyle(.black)
                    )
                    .frame(width: handleW, height: geo.size.height)
                    .offset(x: max(handleW, min(totalW - handleW, endX - handleW)))
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                model.activeHandle = .end
                                let sec = Double(value.location.x / totalW) * dur
                                model.setEnd(sec)
                            }
                    )
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        model.activeHandle = .none
                        let sec = Double(value.location.x / totalW) * dur
                        model.seek(to: sec)
                    }
            )
        }
    }
}

/// Ephemeral Video Trimmer window controller: frees AVPlayer & cleans up unsaved temporary recording on close.
@MainActor
final class VideoTrimmerWindowController: NSWindowController, NSWindowDelegate {
    private let model: VideoTrimmerModel
    private let settings: AppSettings
    private let onClose: () -> Void
    private var keyMonitor: Any?
    private var isForceClosing = false

    init(
        videoURL: URL,
        isTemporaryRecording: Bool,
        settings: AppSettings,
        onClose: @escaping () -> Void
    ) {
        self.model = VideoTrimmerModel(
            sourceURL: videoURL,
            isTemporaryRecording: isTemporaryRecording,
            defaultContainer: settings.recordingContainer
        )
        self.settings = settings
        self.onClose = onClose

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 580),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: true
        )
        window.title = "视频裁剪 — SnipZL"
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self

        let view = VideoTrimmerView(
            model: model,
            onSave: { [weak self] saveAs in self?.exportVideo(saveAs: saveAs, copyToPasteboard: false) },
            onCopyFile: { [weak self] in self?.exportVideo(saveAs: false, copyToPasteboard: true) },
            onExportGIF: { [weak self] in self?.exportGIF() },
            onRevealInFinder: { url in
                NSWorkspace.shared.activateFileViewerSelecting([url])
            },
            onDiscard: { [weak self] in self?.confirmDiscardAndClose() }
        )
        window.contentViewController = NSHostingController(rootView: view)
        installArrowKeyMonitor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func installArrowKeyMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let win = self.window, event.window === win else {
                return event
            }
            let code = Int(event.keyCode)
            guard code == kVK_LeftArrow || code == kVK_RightArrow else {
                return event
            }
            let step: Double = event.modifierFlags.contains(.shift) ? 1.0 : 0.1
            let delta = (code == kVK_RightArrow) ? step : -step
            self.model.nudgeByArrowKey(deltaSeconds: delta)
            return nil
        }
    }

    private func exportVideo(saveAs: Bool, copyToPasteboard: Bool) {
        guard !model.isExporting else { return }

        let container = model.exportContainer
        let ext = container.fileExtension
        let defaultDir = URL(fileURLWithPath: settings.saveDirectoryPath, isDirectory: true)
        let defaultName = settings.makeFileName(type: "recording", fileExtension: ext)

        let destinationURL: URL
        if saveAs {
            let panel = NSSavePanel()
            panel.directoryURL = defaultDir
            panel.nameFieldStringValue = defaultName
            panel.allowedContentTypes = container == .mov ? [.quickTimeMovie, .mpeg4Movie] : [.mpeg4Movie, .quickTimeMovie]
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            destinationURL = chosen
        } else {
            try? FileManager.default.createDirectory(at: defaultDir, withIntermediateDirectories: true)
            destinationURL = uniqueURL(in: defaultDir, fileName: defaultName)
        }

        let resolvedContainer: RecordingContainer = destinationURL.pathExtension.lowercased() == "mov" ? .mov : container

        guard destinationURL.resolvingSymlinksInPath().standardizedFileURL
                != model.sourceURL.resolvingSymlinksInPath().standardizedFileURL else {
            model.statusMessage = "请选择与源视频不同的保存位置。"
            return
        }

        model.isExporting = true
        model.exportProgress = 0
        model.statusMessage = nil

        let src = model.sourceURL
        let start = model.startTime
        let end = model.endTime
        let crop = model.activeCrop
        let fullRange = model.isFullRange && crop == nil
        let preferPassthrough = fullRange || !model.preciseTrim
        let sameContainer = src.pathExtension.lowercased() == destinationURL.pathExtension.lowercased()

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.model.isExporting = false }
            do {
                let finalURL: URL
                if fullRange && sameContainer {
                    // Instant zero-reencode file copy when full duration & same container are kept
                    if FileManager.default.fileExists(atPath: destinationURL.path) {
                        try? FileManager.default.removeItem(at: destinationURL)
                    }
                    try FileManager.default.copyItem(at: src, to: destinationURL)
                    self.model.exportProgress = 1.0
                    finalURL = destinationURL
                } else {
                    finalURL = try await VideoTrimExporter.trimVideo(
                        sourceURL: src,
                        startSeconds: start,
                        endSeconds: end,
                        outputURL: destinationURL,
                        container: resolvedContainer,
                        preferPassthrough: preferPassthrough,
                        crop: crop,
                        onProgress: { [weak self] frac in
                            Task { @MainActor in
                                self?.model.exportProgress = frac
                            }
                        }
                    )
                }

                self.model.hasSaved = true
                self.model.lastExportedURL = finalURL

                if copyToPasteboard {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.writeObjects([finalURL as NSURL])
                    EphemeralToastHUD.show("已保存并复制视频文件 \(finalURL.lastPathComponent)")
                } else {
                    EphemeralToastHUD.show("已导出视频 \(finalURL.lastPathComponent)")
                }
            } catch {
                self.model.statusMessage = error.localizedDescription
            }
        }
    }

    private func exportGIF() {
        guard !model.isExporting else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.gif]
        panel.directoryURL = URL(fileURLWithPath: settings.saveDirectoryPath, isDirectory: true)
        panel.nameFieldStringValue = settings.makeFileName(type: "recording", fileExtension: "gif")
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        model.isExporting = true
        model.exportProgress = 0
        model.statusMessage = nil
        let scale = model.gifScale
        let fps = model.gifFPS
        let start = model.startTime
        let end = model.endTime
        let crop = model.activeCrop
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { model.isExporting = false }
            do {
                let url = try await VideoTrimExporter.exportGIF(
                    sourceURL: model.sourceURL, startSeconds: start, endSeconds: end, outputURL: destination,
                    scale: scale, framesPerSecond: fps, crop: crop
                ) { [weak self] progress in
                    Task { @MainActor in self?.model.exportProgress = progress }
                }
                model.hasSaved = true
                model.lastExportedURL = url
                EphemeralToastHUD.show("已导出 GIF \(url.lastPathComponent)")
            } catch {
                model.statusMessage = error.localizedDescription
            }
        }
    }

    private func promptDiscardConfirmation() -> Bool {
        guard model.isTemporaryRecording && !model.hasSaved else {
            return true
        }
        let alert = NSAlert()
        alert.messageText = "丢弃未保存的录屏？"
        alert.informativeText = "关闭后将删除本次临时录屏文件并释放空间。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "丢弃并关闭")
        alert.addButton(withTitle: "取消")
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func confirmDiscardAndClose() {
        guard promptDiscardConfirmation() else { return }
        isForceClosing = true
        close()
    }

    /// Guards the red title-bar close button (`✕`) against accidental loss of unsaved recordings (PRD §4.10.3).
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isForceClosing { return true }
        if model.isExporting { return false }
        return promptDiscardConfirmation()
    }

    func windowWillClose(_ notification: Notification) {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        model.teardown()
        if model.isTemporaryRecording {
            try? FileManager.default.removeItem(at: model.sourceURL)
        }
        window?.contentViewController = nil
        onClose()
    }

    private func uniqueURL(in directory: URL, fileName: String) -> URL {
        let candidate = directory.appendingPathComponent(fileName)
        guard FileManager.default.fileExists(atPath: candidate.path) else { return candidate }
        let stem = candidate.deletingPathExtension().lastPathComponent
        let ext = candidate.pathExtension
        for i in 1...999 {
            let alt = directory.appendingPathComponent("\(stem)_\(i).\(ext)")
            if !FileManager.default.fileExists(atPath: alt.path) { return alt }
        }
        return candidate
    }
}
