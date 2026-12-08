import AppKit
import AVFoundation
import AVKit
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
    @Published var isExporting: Bool = false
    @Published var statusMessage: String?
    @Published var hasSaved: Bool = false

    private var timeObserver: Any?

    init(sourceURL: URL, isTemporaryRecording: Bool) {
        self.sourceURL = sourceURL
        self.isTemporaryRecording = isTemporaryRecording
        self.player = AVPlayer(url: sourceURL)
        installTimeObserver()
        loadAsset()
    }

    var trimmedDuration: Double {
        max(0, endTime - startTime)
    }

    var isFullRange: Bool {
        startTime <= 0.05 && abs(endTime - duration) <= 0.05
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
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.black)

            // Filmstrip Timeline + Trim Handles
            VStack(spacing: 10) {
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
                        model.setStart(model.currentTime)
                    }
                    .controlSize(.small)
                    .keyboardShortcut("i", modifiers: [])

                    Button("设为终点 (O)") {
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

                    if let status = model.statusMessage {
                        Text(status)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                // Export Action Bar
                HStack(spacing: 10) {
                    Button("丢弃关闭", role: .destructive) {
                        onDiscard()
                    }
                    .disabled(model.isExporting)

                    Spacer()

                    if model.isExporting {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在无损导出…")
                            .font(.caption)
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

                    Button("保存 MP4") {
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
        .frame(minWidth: 720, minHeight: 520)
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
            let handleW: CGFloat = 12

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
                    .fill(Color.yellow)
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
                                let sec = Double(value.location.x / totalW) * dur
                                model.setStart(sec)
                            }
                    )

                // Right handle drag target
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.yellow)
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
                                let sec = Double(value.location.x / totalW) * dur
                                model.setEnd(sec)
                            }
                    )
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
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
    private var lastExportedURL: URL?

    init(
        videoURL: URL,
        isTemporaryRecording: Bool,
        settings: AppSettings,
        onClose: @escaping () -> Void
    ) {
        self.model = VideoTrimmerModel(sourceURL: videoURL, isTemporaryRecording: isTemporaryRecording)
        self.settings = settings
        self.onClose = onClose

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 780, height: 560),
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
            onDiscard: { [weak self] in self?.confirmDiscardAndClose() }
        )
        window.contentViewController = NSHostingController(rootView: view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func exportVideo(saveAs: Bool, copyToPasteboard: Bool) {
        guard !model.isExporting else { return }

        let defaultDir = URL(fileURLWithPath: settings.saveDirectoryPath, isDirectory: true)
        let defaultName = settings.makeFileName(type: "recording", fileExtension: "mp4")

        let destinationURL: URL
        if saveAs {
            let panel = NSSavePanel()
            panel.directoryURL = defaultDir
            panel.nameFieldStringValue = defaultName
            panel.allowedContentTypes = [.mpeg4Movie]
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            destinationURL = chosen
        } else {
            try? FileManager.default.createDirectory(at: defaultDir, withIntermediateDirectories: true)
            destinationURL = uniqueURL(in: defaultDir, fileName: defaultName)
        }

        model.isExporting = true
        model.statusMessage = nil

        let src = model.sourceURL
        let start = model.startTime
        let end = model.endTime
        let fullRange = model.isFullRange

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.model.isExporting = false }
            do {
                let finalURL: URL
                if fullRange {
                    // Instant zero-reencode file copy when full duration is kept
                    if FileManager.default.fileExists(atPath: destinationURL.path) {
                        try? FileManager.default.removeItem(at: destinationURL)
                    }
                    try FileManager.default.copyItem(at: src, to: destinationURL)
                    finalURL = destinationURL
                } else {
                    finalURL = try await VideoTrimExporter.trimVideo(
                        sourceURL: src,
                        startSeconds: start,
                        endSeconds: end,
                        outputURL: destinationURL,
                        preferPassthrough: true
                    )
                }

                self.model.hasSaved = true
                self.lastExportedURL = finalURL

                if copyToPasteboard {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.writeObjects([finalURL as NSURL])
                    EphemeralToastHUD.show("已保存并复制视频文件 \(finalURL.lastPathComponent)")
                } else {
                    EphemeralToastHUD.show("已导出视频 \(finalURL.lastPathComponent)")
                }
                self.close()
            } catch {
                self.model.statusMessage = error.localizedDescription
            }
        }
    }

    private func confirmDiscardAndClose() {
        if model.isTemporaryRecording && !model.hasSaved {
            let alert = NSAlert()
            alert.messageText = "丢弃未保存的录屏？"
            alert.informativeText = "关闭后将删除本次临时录屏文件并释放空间。"
            alert.alertStyle = .warning
            alert.addButton(withTitle: "丢弃并关闭")
            alert.addButton(withTitle: "取消")
            if alert.runModal() != .alertFirstButtonReturn {
                return
            }
        }
        close()
    }

    func windowWillClose(_ notification: Notification) {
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
