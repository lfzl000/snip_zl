import AppKit
import AVFoundation
import Carbon
import SnipZLCore

/// Click-through red border drawn OUTSIDE the active recording area (excluded from ScreenCaptureKit output).
private final class RecordingBorderView: NSView {
    var isPaused = false { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        let color: NSColor = isPaused ? .systemOrange : .systemRed
        ctx.setStrokeColor(color.withAlphaComponent(0.92).cgColor)
        ctx.setLineWidth(3.0)
        ctx.setLineDash(phase: 0, lengths: [7, 4])
        ctx.stroke(bounds.insetBy(dx: 1.5, dy: 1.5))
    }
}

/// Pure AppKit floating recording control pill: guarantees instant 1-click response on Pause/Stop/Discard
/// even while other applications remain focused (zero SwiftUI nonactivatingPanel click-swallowing).
@MainActor
private final class RecordingFloatingHUDView: NSView {
    private let onTogglePause: () -> Void
    private let onStop: () -> Void
    private let onDiscard: () -> Void

    private let glass = NSVisualEffectView()
    private let statusDot = NSView()
    private let timeLabel = NSTextField(labelWithString: "00:00")
    private let audioLabel = NSTextField(labelWithString: "")
    private let pauseBtn = NSButton()
    private let stopBtn = NSButton()
    private let discardBtn = NSButton()

    init(
        audioSummary: String,
        onTogglePause: @escaping () -> Void,
        onStop: @escaping () -> Void,
        onDiscard: @escaping () -> Void
    ) {
        self.onTogglePause = onTogglePause
        self.onStop = onStop
        self.onDiscard = onDiscard
        super.init(frame: .zero)
        wantsLayer = true
        buildUI(audioSummary: audioSummary)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func buildUI(audioSummary: String) {
        glass.material = .hudWindow
        glass.blendingMode = .behindWindow
        glass.state = .active
        glass.appearance = NSAppearance(named: .darkAqua)
        glass.wantsLayer = true
        glass.layer?.cornerRadius = 20
        glass.layer?.masksToBounds = true
        glass.layer?.borderColor = NSColor(white: 1, alpha: 0.18).cgColor
        glass.layer?.borderWidth = 0.8
        addSubview(glass)

        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 4.5
        statusDot.layer?.backgroundColor = NSColor.systemRed.cgColor
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 9),
            statusDot.heightAnchor.constraint(equalToConstant: 9)
        ])

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold)
        timeLabel.textColor = .white

        audioLabel.stringValue = audioSummary
        audioLabel.font = .systemFont(ofSize: 11)
        audioLabel.textColor = NSColor(white: 1, alpha: 0.72)

        let div = NSView()
        div.wantsLayer = true
        div.layer?.backgroundColor = NSColor(white: 1, alpha: 0.2).cgColor
        div.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            div.widthAnchor.constraint(equalToConstant: 1),
            div.heightAnchor.constraint(equalToConstant: 18)
        ])

        pauseBtn.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: "暂停")
        pauseBtn.imagePosition = .imageOnly
        pauseBtn.isBordered = false
        pauseBtn.contentTintColor = .white
        pauseBtn.wantsLayer = true
        pauseBtn.layer?.cornerRadius = 6
        pauseBtn.layer?.backgroundColor = NSColor(white: 1, alpha: 0.12).cgColor
        pauseBtn.toolTip = "暂停 / 继续 (⌥⇧R)"
        pauseBtn.target = self
        pauseBtn.action = #selector(handlePause)
        pauseBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            pauseBtn.widthAnchor.constraint(equalToConstant: 28),
            pauseBtn.heightAnchor.constraint(equalToConstant: 26)
        ])

        stopBtn.title = " 停止"
        stopBtn.image = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: "停止")
        stopBtn.imagePosition = .imageLeading
        stopBtn.isBordered = false
        stopBtn.font = .systemFont(ofSize: 12, weight: .semibold)
        stopBtn.contentTintColor = .white
        stopBtn.wantsLayer = true
        stopBtn.layer?.cornerRadius = 6
        stopBtn.layer?.backgroundColor = NSColor.systemRed.cgColor
        stopBtn.toolTip = "停止录屏 (⌥R)"
        stopBtn.target = self
        stopBtn.action = #selector(handleStop)
        stopBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stopBtn.widthAnchor.constraint(equalToConstant: 64),
            stopBtn.heightAnchor.constraint(equalToConstant: 26)
        ])

        discardBtn.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "丢弃")
        discardBtn.imagePosition = .imageOnly
        discardBtn.isBordered = false
        discardBtn.contentTintColor = NSColor(white: 1, alpha: 0.85)
        discardBtn.wantsLayer = true
        discardBtn.layer?.cornerRadius = 6
        discardBtn.layer?.backgroundColor = NSColor(white: 1, alpha: 0.10).cgColor
        discardBtn.toolTip = "取消并丢弃录屏"
        discardBtn.target = self
        discardBtn.action = #selector(handleDiscard)
        discardBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            discardBtn.widthAnchor.constraint(equalToConstant: 28),
            discardBtn.heightAnchor.constraint(equalToConstant: 26)
        ])

        let stack = NSStackView(views: [
            statusDot, timeLabel, audioLabel, div, pauseBtn, stopBtn, discardBtn
        ])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 14, bottom: 7, right: 12)

        glass.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            stack.topAnchor.constraint(equalTo: glass.topAnchor),
            stack.bottomAnchor.constraint(equalTo: glass.bottomAnchor)
        ])

        glass.layoutSubtreeIfNeeded()
        let size = stack.fittingSize
        glass.frame = NSRect(origin: .zero, size: size)
        frame = NSRect(origin: .zero, size: size)
    }

    func update(elapsedSeconds: Int, isPaused: Bool) {
        timeLabel.stringValue = String(format: "%02d:%02d", elapsedSeconds / 60, elapsedSeconds % 60)
        statusDot.layer?.backgroundColor = (isPaused ? NSColor.systemOrange : NSColor.systemRed).cgColor
        pauseBtn.image = NSImage(
            systemSymbolName: isPaused ? "play.fill" : "pause.fill",
            accessibilityDescription: isPaused ? "继续" : "暂停"
        )
    }

    @objc private func handlePause() { onTogglePause() }
    @objc private func handleStop() { onStop() }
    @objc private func handleDiscard() { onDiscard() }
}

/// Complete Ephemeral Screen Recording lifecycle coordinator:
/// Selection overlay -> Countdown -> ScreenCaptureKit hardware recording -> Video Trimmer / Save -> Zero-leak teardown.
@MainActor
final class RecordingSessionController {
    private let settings: AppSettings
    private let sessionManager: SessionManager
    private let hotkeyManager: GlobalHotkeyManager
    private let onElapsedSecondsChanged: (Int) -> Void
    private let onFinished: () -> Void

    private var selectionPanels: [(panel: RecordSelectionOverlayPanel, view: RecordSelectionOverlayView)] = []
    private var selectionEscMonitor: Any?

    private var countdownPanel: NSPanel?
    private var countdownTask: Task<Void, Never>?
    private var countdownEscMonitor: Any?

    private var borderPanel: NSPanel?
    private var borderView: RecordingBorderView?
    private var hudPanel: NSPanel?
    private var hudView: RecordingFloatingHUDView?
    private var elapsedSeconds: Int = 0
    private var isPaused: Bool = false
    private var timerTask: Task<Void, Never>?

    private var recorderEngine: ScreenRecorderEngine?
    private var trimmerController: VideoTrimmerWindowController?
    private var isFinishing = false

    init(
        settings: AppSettings,
        sessionManager: SessionManager,
        hotkeyManager: GlobalHotkeyManager,
        onElapsedSecondsChanged: @escaping (Int) -> Void = { _ in },
        onFinished: @escaping () -> Void
    ) {
        self.settings = settings
        self.sessionManager = sessionManager
        self.hotkeyManager = hotkeyManager
        self.onElapsedSecondsChanged = onElapsedSecondsChanged
        self.onFinished = onFinished
    }

    func beginSelection() {
        let microphones = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified
        ).devices

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let globalWindows = discoverOrderedWindows(excludingPID: ownPID)
        let mouseLoc = NSEvent.mouseLocation
        var activeEntry: (panel: RecordSelectionOverlayPanel, view: RecordSelectionOverlayView)?

        for screen in NSScreen.screens {
            guard let displayID = screen.displayID else { continue }
            let boundsCG = CGDisplayBounds(displayID)
            let localBounds = CGRect(origin: .zero, size: boundsCG.size)
            let localWindows = globalWindows.compactMap { win -> WindowCandidate? in
                let shifted = win.frame.offsetBy(dx: -boundsCG.origin.x, dy: -boundsCG.origin.y)
                let clipped = shifted.intersection(localBounds)
                guard !clipped.isNull, clipped.width >= 32, clipped.height >= 32 else { return nil }
                return WindowCandidate(id: win.id, ownerName: win.ownerName, title: win.title, frame: clipped, layer: win.layer)
            }

            let panel = RecordSelectionOverlayPanel(screen: screen)
            let view = RecordSelectionOverlayView(
                displayID: displayID,
                screen: screen,
                localWindows: localWindows,
                settings: settings,
                microphones: microphones,
                onActivateDisplay: { [weak self] activeID in
                    self?.clearOtherSelectionOverlays(except: activeID)
                },
                onStartRecording: { [weak self] selection in
                    self?.startCountdownThenRecord(selection: selection)
                },
                onCancel: { [weak self] in
                    self?.finishAll()
                }
            )
            panel.contentView = view
            selectionPanels.append((panel, view))

            if screen.frame.contains(mouseLoc) {
                activeEntry = (panel, view)
            }
        }

        // Global Escape fallback ensures selection can ALWAYS be dismissed even if focus shifts elsewhere.
        selectionEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == UInt16(kVK_Escape) {
                Task { @MainActor in
                    self?.finishAll()
                }
            }
        }

        NSApp.activate(ignoringOtherApps: true)
        for entry in selectionPanels {
            entry.panel.orderFrontRegardless()
        }
        if let target = activeEntry ?? selectionPanels.first {
            target.panel.makeKeyAndOrderFront(nil)
            target.panel.makeFirstResponder(target.view)
            target.view.initializeIfMouseInside(restoreLastRegion: false)
        }
    }

    private func clearOtherSelectionOverlays(except displayID: CGDirectDisplayID) {
        for entry in selectionPanels where entry.view.displayID != displayID {
            entry.view.clearSelection()
        }
    }

    // MARK: - Countdown & Start Recording

    private func startCountdownThenRecord(selection: RecordSelectionOverlayView.SelectionResult) {
        teardownSelectionOverlays()

        let countdown = settings.recordingCountdown
        guard countdown > 0 else {
            launchRecordingEngine(selection: selection)
            return
        }

        let regionAppKit = appKitRect(fromLocalFlipped: selection.regionLocalFlipped, on: selection.screen)
        let boxSize: CGFloat = 120
        let boxFrame = NSRect(
            x: regionAppKit.midX - boxSize / 2,
            y: regionAppKit.midY - boxSize / 2,
            width: boxSize,
            height: boxSize
        )

        let panel = NSPanel(
            contentRect: boxFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true

        let label = NSTextField(labelWithString: "\(countdown)")
        label.font = .systemFont(ofSize: 56, weight: .bold)
        label.textColor = .white
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 26, width: boxSize, height: 68)

        let bg = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: boxSize, height: boxSize))
        bg.material = .hudWindow
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.appearance = NSAppearance(named: .darkAqua)
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 24
        bg.layer?.masksToBounds = true
        bg.addSubview(label)

        panel.contentView = bg
        panel.orderFrontRegardless()
        countdownPanel = panel

        countdownEscMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == UInt16(kVK_Escape) {
                Task { @MainActor in
                    self?.cancelCountdown()
                }
            }
        }

        countdownTask = Task { @MainActor [weak self] in
            for remaining in stride(from: countdown, through: 1, by: -1) {
                guard !Task.isCancelled else { return }
                label.stringValue = "\(remaining)"
                try? await Task.sleep(for: .seconds(1))
            }
            guard !Task.isCancelled else { return }
            self?.teardownCountdownUI()
            self?.launchRecordingEngine(selection: selection)
        }
    }

    private func cancelCountdown() {
        countdownTask?.cancel()
        teardownCountdownUI()
        finishAll()
    }

    private func launchRecordingEngine(selection: RecordSelectionOverlayView.SelectionResult) {
        let tempDir = TempCacheManager.recordingTempDirectory
        let ext = settings.recordingContainer.fileExtension
        let tempURL = tempDir.appendingPathComponent("snipzl_rec_\(Int(Date().timeIntervalSince1970)).\(ext)")

        let scale = selection.screen.backingScaleFactor
        let pixelSize = CGSize(
            width: selection.regionLocalFlipped.width * scale,
            height: selection.regionLocalFlipped.height * scale
        )

        let sourceRect: CGRect?
        switch selection.target {
        case .region(_, let rect): sourceRect = rect
        case .display, .window: sourceRect = nil
        }

        let config = RecordingConfig(
            target: selection.target,
            audio: settings.recordingAudio,
            frameRate: settings.recordingFrameRate,
            codec: settings.recordingCodec,
            container: settings.recordingContainer,
            showsCursor: settings.recordingShowsCursor,
            countdownSeconds: settings.recordingCountdown
        )

        let engine = ScreenRecorderEngine(
            config: config,
            outputURL: tempURL,
            pixelSize: pixelSize,
            sourceRectLocalFlipped: sourceRect
        )
        engine.onUnexpectedError = { [weak self] error in
            Task { @MainActor in
                self?.handleRecordingRuntimeError(error)
            }
        }
        engine.onLowDiskSpaceAutoStop = { [weak self] availableMB in
            Task { @MainActor in
                EphemeralToastHUD.show("磁盘空间不足（剩余 \(availableMB) MB），已自动停止并保存录屏", forceHUD: true)
                self?.stopRecording()
            }
        }
        engine.onAudioDeviceNotice = { notice in
            Task { @MainActor in
                EphemeralToastHUD.show(notice, forceHUD: true)
            }
        }
        recorderEngine = engine

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await engine.start()
                self.hotkeyManager.setRecordingActive(true)
                self.sessionManager.transition(to: .recording)
                self.presentRecordingUI(for: selection, audioSummary: config.audio.modeSummary)
                self.onElapsedSecondsChanged(0)
                self.startElapsedTimer()
            } catch {
                self.recorderEngine = nil
                self.showRecordingError(error)
                self.finishAll()
            }
        }
    }

    private func presentRecordingUI(for selection: RecordSelectionOverlayView.SelectionResult, audioSummary: String) {
        let regionAppKit = appKitRect(fromLocalFlipped: selection.regionLocalFlipped, on: selection.screen)

        if case .region = selection.target {
            let outerFrame = regionAppKit.insetBy(dx: -4, dy: -4)
            let bPanel = NSPanel(
                contentRect: outerFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            bPanel.level = .floating
            bPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            bPanel.isOpaque = false
            bPanel.backgroundColor = .clear
            bPanel.hasShadow = false
            bPanel.ignoresMouseEvents = true

            let bView = RecordingBorderView(frame: CGRect(origin: .zero, size: outerFrame.size))
            bPanel.contentView = bView
            bPanel.orderFrontRegardless()
            borderPanel = bPanel
            borderView = bView
        }

        elapsedSeconds = 0
        isPaused = false

        let floatingView = RecordingFloatingHUDView(
            audioSummary: audioSummary,
            onTogglePause: { [weak self] in self?.togglePause() },
            onStop: { [weak self] in self?.stopRecording() },
            onDiscard: { [weak self] in self?.cancelAndDiscardRecording() }
        )
        let size = floatingView.frame.size

        let screenFrame = selection.screen.frame
        let x = max(screenFrame.minX + 16, min(regionAppKit.midX - size.width / 2, screenFrame.maxX - size.width - 16))
        var y = regionAppKit.minY - size.height - 14
        if y < screenFrame.minY + 16 {
            y = min(screenFrame.maxY - size.height - 16, regionAppKit.maxY + 14)
        }

        let panel = NSPanel(
            contentRect: NSRect(x: x, y: y, width: size.width, height: size.height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        // Keep false so clicks on Pause/Stop/Discard NSButtons are NEVER swallowed as window drags!
        panel.isMovableByWindowBackground = false
        panel.contentView = floatingView
        panel.orderFrontRegardless()

        hudView = floatingView
        hudPanel = panel
    }

    private func startElapsedTimer() {
        timerTask?.cancel()
        timerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled else { return }
                if !self.isPaused {
                    self.elapsedSeconds += 1
                    self.hudView?.update(elapsedSeconds: self.elapsedSeconds, isPaused: false)
                    self.onElapsedSecondsChanged(self.elapsedSeconds)
                }
            }
        }
    }

    // MARK: - Controls

    func togglePause() {
        guard let engine = recorderEngine else { return }
        switch sessionManager.state {
        case .recording:
            engine.setPaused(true)
            isPaused = true
            hudView?.update(elapsedSeconds: elapsedSeconds, isPaused: true)
            borderView?.isPaused = true
            sessionManager.transition(to: .recordingPaused)
        case .recordingPaused:
            engine.setPaused(false)
            isPaused = false
            hudView?.update(elapsedSeconds: elapsedSeconds, isPaused: false)
            borderView?.isPaused = false
            sessionManager.transition(to: .recording)
        default:
            break
        }
    }

    func stopRecording() {
        guard let engine = recorderEngine else {
            finishAll()
            return
        }
        recorderEngine = nil
        hotkeyManager.setRecordingActive(false)
        teardownActiveRecordingUI()

        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let recordedURL = await engine.stop() else {
                EphemeralToastHUD.show("录屏过短或未产生有效画面")
                self.finishAll()
                return
            }

            switch self.settings.postRecordingAction {
            case .openTrimmer:
                self.openTrimmer(for: recordedURL, isTemporary: true)
            case .saveDirectly:
                self.saveRecordingDirectly(from: recordedURL)
            }
        }
    }

    func cancelAndDiscardRecording() {
        guard let engine = recorderEngine else {
            finishAll()
            return
        }
        recorderEngine = nil
        hotkeyManager.setRecordingActive(false)
        teardownActiveRecordingUI()

        Task { @MainActor [weak self] in
            await engine.cancelAndDiscard()
            EphemeralToastHUD.show("已取消并丢弃录屏")
            self?.finishAll()
        }
    }

    private func openTrimmer(for videoURL: URL, isTemporary: Bool) {
        sessionManager.transition(to: .videoTrimming)
        let controller = VideoTrimmerWindowController(
            videoURL: videoURL,
            isTemporaryRecording: isTemporary,
            settings: settings,
            onClose: { [weak self] in
                self?.trimmerController = nil
                self?.finishAll()
            }
        )
        trimmerController = controller
        NSApp.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
    }

    private func saveRecordingDirectly(from tempURL: URL) {
        let dir = URL(fileURLWithPath: settings.saveDirectoryPath, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let ext = tempURL.pathExtension.isEmpty ? settings.recordingContainer.fileExtension : tempURL.pathExtension
        let name = settings.makeFileName(type: "recording", fileExtension: ext)
        let dest = dir.appendingPathComponent(name)
        do {
            if FileManager.default.fileExists(atPath: dest.path) {
                try? FileManager.default.removeItem(at: dest)
            }
            try FileManager.default.moveItem(at: tempURL, to: dest)
            EphemeralToastHUD.show("录屏已保存至 \(dest.lastPathComponent)")
        } catch {
            showRecordingError(error)
        }
        finishAll()
    }

    private func handleRecordingRuntimeError(_ error: Error) {
        showRecordingError(error)
        stopRecording()
    }

    private func showRecordingError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "录屏出现问题"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    // MARK: - Helpers & Teardown

    private func appKitRect(fromLocalFlipped localRect: CGRect, on screen: NSScreen) -> CGRect {
        CGRect(
            x: screen.frame.minX + localRect.minX,
            y: screen.frame.maxY - localRect.maxY,
            width: localRect.width,
            height: localRect.height
        )
    }

    private func discoverOrderedWindows(excludingPID ownPID: pid_t) -> [WindowCandidate] {
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }
        var results: [WindowCandidate] = []
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                  let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  rect.width >= 40, rect.height >= 40 else {
                continue
            }
            let owner = info[kCGWindowOwnerName as String] as? String ?? ""
            let title = info[kCGWindowName as String] as? String ?? ""
            results.append(WindowCandidate(id: windowID, ownerName: owner, title: title, frame: rect, layer: layer))
        }
        return results
    }

    private func teardownSelectionOverlays() {
        if let monitor = selectionEscMonitor {
            NSEvent.removeMonitor(monitor)
            selectionEscMonitor = nil
        }
        for entry in selectionPanels {
            entry.view.teardown()
            entry.panel.contentView = nil
            entry.panel.orderOut(nil)
            entry.panel.close()
        }
        selectionPanels.removeAll()
        NSCursor.arrow.set()
    }

    private func teardownCountdownUI() {
        if let monitor = countdownEscMonitor {
            NSEvent.removeMonitor(monitor)
            countdownEscMonitor = nil
        }
        countdownPanel?.contentView = nil
        countdownPanel?.close()
        countdownPanel = nil
    }

    private func teardownActiveRecordingUI() {
        timerTask?.cancel()
        timerTask = nil

        borderPanel?.contentView = nil
        borderPanel?.close()
        borderPanel = nil
        borderView = nil

        hudPanel?.contentView = nil
        hudPanel?.close()
        hudPanel = nil
        hudView = nil
    }

    private func finishAll() {
        guard !isFinishing else { return }
        isFinishing = true
        teardown()
        onFinished()
    }

    func teardown() {
        countdownTask?.cancel()
        countdownTask = nil
        teardownSelectionOverlays()
        teardownCountdownUI()
        teardownActiveRecordingUI()
        hotkeyManager.setRecordingActive(false)

        if let engine = recorderEngine {
            recorderEngine = nil
            Task { await engine.cancelAndDiscard() }
        }
        trimmerController?.close()
        trimmerController = nil
    }
}
