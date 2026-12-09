import AppKit
import AVFoundation
import Carbon
import SnipZLCore

/// Live (non-frozen) translucent panel for selecting a screen recording region, window, or full display.
@MainActor
final class RecordSelectionOverlayPanel: NSPanel {
    init(screen: NSScreen) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        self.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1)
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        self.isOpaque = false
        self.hasShadow = false
        self.backgroundColor = .clear
        self.acceptsMouseMovedEvents = true
        self.ignoresMouseEvents = false
        self.hidesOnDeactivate = false
        self.isMovable = false
        self.isReleasedWhenClosed = false
        self.setFrame(screen.frame, display: false)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Compact 5-bar real-time microphone level meter rendered inside the recording prep bar.
@MainActor
private final class MicLevelMeterView: NSView {
    var level: Float = 0 {
        didSet {
            let clamped = max(0, min(1, level))
            if abs(clamped - displayedLevel) > 0.02 || clamped == 0 {
                displayedLevel = clamped
                needsDisplay = true
            }
        }
    }

    private var displayedLevel: Float = 0

    override var intrinsicContentSize: NSSize { NSSize(width: 24, height: 16) }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let barCount = 5
        let spacing: CGFloat = 2
        let barW = (bounds.width - CGFloat(barCount - 1) * spacing) / CGFloat(barCount)

        for i in 0..<barCount {
            let threshold = Float(i + 1) / Float(barCount + 1)
            let isLit = displayedLevel >= threshold * 0.85
            let barH = bounds.height * (0.35 + 0.65 * CGFloat(i + 1) / CGFloat(barCount))
            let x = CGFloat(i) * (barW + spacing)
            let y = (bounds.height - barH) / 2
            let rect = CGRect(x: x, y: y, width: barW, height: barH)

            let color: NSColor
            if !isLit {
                color = NSColor(white: 1, alpha: 0.22)
            } else if i >= 4 {
                color = .systemRed
            } else if i >= 3 {
                color = .systemYellow
            } else {
                color = .systemGreen
            }
            ctx.setFillColor(color.cgColor)
            ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 1, cornerHeight: 1, transform: nil))
            ctx.fillPath()
        }
    }
}

/// Ephemeral microphone input level monitor active ONLY while selecting a recording region with mic enabled.
/// Immediately torn down before ScreenCaptureKit starts or on cancel so idle overhead is strictly 0.
private final class EphemeralMicLevelMonitor: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.snipzl.mic.level", qos: .utility)
    private var session: AVCaptureSession?
    private var activeDeviceID: String?
    private let onLevel: @MainActor (Float) -> Void

    init(onLevel: @escaping @MainActor (Float) -> Void) {
        self.onLevel = onLevel
        super.init()
    }

    func update(enabled: Bool, deviceID: String?) {
        queue.async { [weak self] in
            guard let self else { return }
            guard enabled, AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                self.stopOnQueue()
                return
            }

            let targetID = deviceID ?? ""
            if self.session?.isRunning == true && self.activeDeviceID == targetID {
                return
            }

            self.stopOnQueue()

            let device: AVCaptureDevice?
            if !targetID.isEmpty, let specific = AVCaptureDevice(uniqueID: targetID) {
                device = specific
            } else {
                device = AVCaptureDevice.default(for: .audio)
            }
            guard let device, let input = try? AVCaptureDeviceInput(device: device) else {
                return
            }

            let captureSession = AVCaptureSession()
            let output = AVCaptureAudioDataOutput()
            output.setSampleBufferDelegate(self, queue: self.queue)

            guard captureSession.canAddInput(input), captureSession.canAddOutput(output) else {
                return
            }
            captureSession.beginConfiguration()
            captureSession.addInput(input)
            captureSession.addOutput(output)
            captureSession.commitConfiguration()
            captureSession.startRunning()

            self.session = captureSession
            self.activeDeviceID = targetID
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    private func stopOnQueue() {
        if let session {
            session.stopRunning()
            self.session = nil
        }
        activeDeviceID = nil
        let callback = onLevel
        Task { @MainActor in callback(0) }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let channel = connection.audioChannels.first else { return }
        let dB = channel.averagePowerLevel // typically -60...0 dB
        let normalized = max(0, min(1, (dB + 50.0) / 45.0))
        let callback = onLevel
        Task { @MainActor in callback(normalized) }
    }
}

/// Pure AppKit recording preparation toolbar (zero SwiftUI hosting click/flip quirks).
@MainActor
private final class RecordingPrepToolbarView: NSView {
    struct Callbacks {
        let onToggleSystemAudio: () -> Void
        let onToggleWindowAppAudioOnly: () -> Void
        let onToggleMicrophone: () -> Void
        let onSelectMicrophoneID: (String?) -> Void
        let onSelectAspectRatio: (RecordingAspectRatio) -> Void
        let onSetDimensions: (Int, Int) -> Bool
        let onSelectFrameRate: (RecordingFrameRate) -> Void
        let onToggleShowsCursor: () -> Void
        let onSelectCountdown: (Int) -> Void
        let onSelectFullScreen: () -> Void
        let onRestoreLastRegion: () -> Void
        let onCancel: () -> Void
        let onStartRecording: () -> Void
    }

    private let callbacks: Callbacks
    private let microphones: [AVCaptureDevice]
    private let glass = NSVisualEffectView()

    private let dimLabel = NSTextField(labelWithString: "")
    private let widthField = NSTextField()
    private let heightField = NSTextField()
    private var dimensionFields: NSStackView!
    private let aspectPopup = NSPopUpButton()
    private let sysAudioBtn = NSButton()
    private let appAudioOnlyBtn = NSButton()
    private let micBtn = NSButton()
    private let micLevelMeter = MicLevelMeterView()
    private let micPopup = NSPopUpButton()
    private let fpsPopup = NSPopUpButton()
    private let cursorBtn = NSButton()
    private let countdownPopup = NSPopUpButton()
    private let lastRegionBtn = NSButton()
    private let fullScreenBtn = NSButton()
    private let cancelBtn = NSButton()
    private let startBtn = NSButton()

    override var isFlipped: Bool { true }

    init(microphones: [AVCaptureDevice], callbacks: Callbacks) {
        self.microphones = microphones
        self.callbacks = callbacks
        super.init(frame: .zero)
        wantsLayer = true
        buildUI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateMicLevel(_ level: Float) {
        micLevelMeter.level = level
    }

    private func buildUI() {
        glass.material = .hudWindow
        glass.blendingMode = .withinWindow
        glass.state = .active
        glass.appearance = NSAppearance(named: .darkAqua)
        glass.wantsLayer = true
        glass.layer?.cornerRadius = 10
        glass.layer?.masksToBounds = true
        glass.layer?.borderColor = NSColor(white: 1, alpha: 0.18).cgColor
        glass.layer?.borderWidth = 0.8
        addSubview(glass)

        dimLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        dimLabel.textColor = NSColor(white: 0.94, alpha: 1)

        aspectPopup.controlSize = .small
        aspectPopup.font = .systemFont(ofSize: 11)
        for ratio in RecordingAspectRatio.allCases {
            aspectPopup.addItem(withTitle: ratio.displayName)
            aspectPopup.lastItem?.representedObject = ratio.rawValue
        }
        aspectPopup.target = self
        aspectPopup.action = #selector(handleAspectChanged)
        aspectPopup.toolTip = "选区画面比例"

        configureToggleButton(sysAudioBtn, action: #selector(handleSysAudio))
        configureToggleButton(appAudioOnlyBtn, action: #selector(handleWindowAppAudioOnly), minWidth: 84)
        appAudioOnlyBtn.title = " 仅该应用"
        appAudioOnlyBtn.image = NSImage(systemSymbolName: "app.badge.checkmark", accessibilityDescription: nil)
        appAudioOnlyBtn.toolTip = "窗口录制时仅采集该应用自身的声音"

        configureToggleButton(micBtn, action: #selector(handleMic))

        micLevelMeter.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            micLevelMeter.widthAnchor.constraint(equalToConstant: 24),
            micLevelMeter.heightAnchor.constraint(equalToConstant: 16)
        ])

        micPopup.controlSize = .small
        micPopup.font = .systemFont(ofSize: 11)
        micPopup.addItem(withTitle: "默认麦")
        micPopup.lastItem?.representedObject = ""
        for dev in microphones {
            micPopup.addItem(withTitle: dev.localizedName)
            micPopup.lastItem?.representedObject = dev.uniqueID
        }
        micPopup.target = self
        micPopup.action = #selector(handleMicChanged)
        micPopup.translatesAutoresizingMaskIntoConstraints = false
        micPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 108).isActive = true

        fpsPopup.controlSize = .small
        fpsPopup.font = .systemFont(ofSize: 11)
        for fps in RecordingFrameRate.allCases {
            fpsPopup.addItem(withTitle: fps.displayName)
            fpsPopup.lastItem?.representedObject = fps.rawValue
        }
        fpsPopup.target = self
        fpsPopup.action = #selector(handleFPSChanged)

        configureToggleButton(cursorBtn, action: #selector(handleToggleCursor), minWidth: 30)
        cursorBtn.imagePosition = .imageOnly
        cursorBtn.toolTip = "录制鼠标光标"

        countdownPopup.controlSize = .small
        countdownPopup.font = .systemFont(ofSize: 11)
        for (title, sec) in [("无倒计", 0), ("3秒", 3), ("5秒", 5)] {
            countdownPopup.addItem(withTitle: title)
            countdownPopup.lastItem?.representedObject = sec
        }
        countdownPopup.target = self
        countdownPopup.action = #selector(handleCountdownChanged)
        countdownPopup.toolTip = "录前倒计时"

        configureActionButton(lastRegionBtn, title: "上次区域", bgColor: NSColor(white: 1, alpha: 0.12), action: #selector(handleLastRegion))
        configureActionButton(fullScreenBtn, title: "全屏", bgColor: NSColor(white: 1, alpha: 0.12), action: #selector(handleFullScreen))
        configureActionButton(cancelBtn, title: "取消", bgColor: NSColor(white: 1, alpha: 0.12), action: #selector(handleCancel))
        configureActionButton(startBtn, title: "● 开始录制", bgColor: NSColor.systemRed, action: #selector(handleStart))
        startBtn.font = .systemFont(ofSize: 12, weight: .semibold)

        for (field, label) in [(widthField, "宽度"), (heightField, "高度")] {
            field.controlSize = .small
            field.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            field.alignment = .right
            field.toolTip = "\(label)（偶数像素），按回车应用"
            field.setAccessibilityLabel("\(label)（像素）")
            field.widthAnchor.constraint(equalToConstant: 44).isActive = true
            field.target = self
            field.action = #selector(applyDimensions)
        }
        let applyButton = NSButton(title: "应用", target: self, action: #selector(applyDimensions))
        applyButton.controlSize = .small
        dimensionFields = NSStackView(views: [
            widthField, NSTextField(labelWithString: "×"), heightField,
            NSTextField(labelWithString: "px"), applyButton
        ])
        dimensionFields.spacing = 4
        widthField.nextKeyView = heightField
        heightField.nextKeyView = widthField

        // Two compact rows keep the floating bar narrow enough for 13-inch screens without clipping
        let row1 = NSStackView(views: [
            dimLabel,
            dimensionFields,
            aspectPopup,
            makeDivider(),
            fpsPopup,
            cursorBtn,
            countdownPopup,
            lastRegionBtn,
            fullScreenBtn
        ])
        row1.orientation = .horizontal
        row1.alignment = .centerY
        row1.spacing = 6

        let row2 = NSStackView(views: [
            sysAudioBtn,
            appAudioOnlyBtn,
            micBtn,
            micLevelMeter,
            micPopup,
            makeDivider(),
            cancelBtn,
            startBtn
        ])
        row2.orientation = .horizontal
        row2.alignment = .centerY
        row2.spacing = 6

        let outer = NSStackView(views: [row1, row2])
        outer.orientation = .vertical
        outer.alignment = .leading
        outer.spacing = 6
        outer.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10)

        glass.addSubview(outer)
        outer.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            outer.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            outer.topAnchor.constraint(equalTo: glass.topAnchor),
            outer.bottomAnchor.constraint(equalTo: glass.bottomAnchor)
        ])
    }

    func update(
        pixelWidth: Int,
        pixelHeight: Int,
        aspectRatio: RecordingAspectRatio,
        isWindowTarget: Bool,
        hasSavedRegionOnDisplay: Bool,
        settings: AppSettings
    ) {
        dimLabel.stringValue = "\(pixelWidth) × \(pixelHeight) px"
        dimLabel.isHidden = !isWindowTarget
        dimensionFields.isHidden = isWindowTarget
        if widthField.currentEditor() == nil { widthField.stringValue = String(pixelWidth) }
        if heightField.currentEditor() == nil { heightField.stringValue = String(pixelHeight) }

        if let idx = aspectPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == aspectRatio.rawValue }) {
            aspectPopup.selectItem(at: idx)
        }

        let sysOn = settings.recordingAudio.captureSystemAudio
        sysAudioBtn.title = sysOn ? " 媒体声" : " 静音"
        sysAudioBtn.image = NSImage(systemSymbolName: sysOn ? "speaker.wave.2.fill" : "speaker.slash", accessibilityDescription: nil)
        sysAudioBtn.layer?.backgroundColor = (sysOn ? NSColor.controlAccentColor : NSColor(white: 1, alpha: 0.10)).cgColor

        appAudioOnlyBtn.isHidden = !(isWindowTarget && sysOn)
        let appOnly = settings.recordingAudio.captureWindowAppAudioOnly
        appAudioOnlyBtn.layer?.backgroundColor = (appOnly ? NSColor.systemIndigo : NSColor(white: 1, alpha: 0.10)).cgColor

        let micOn = settings.recordingAudio.captureMicrophone
        micBtn.title = micOn ? " 麦克风" : " 无麦"
        micBtn.image = NSImage(systemSymbolName: micOn ? "mic.fill" : "mic.slash", accessibilityDescription: nil)
        micBtn.layer?.backgroundColor = (micOn ? NSColor.controlAccentColor : NSColor(white: 1, alpha: 0.10)).cgColor

        micLevelMeter.isHidden = !micOn
        micPopup.isHidden = !(micOn && !microphones.isEmpty)
        let selectedMicID = settings.recordingAudio.microphoneDeviceID ?? ""
        if let idx = micPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == selectedMicID }) {
            micPopup.selectItem(at: idx)
        }

        if let idx = fpsPopup.itemArray.firstIndex(where: { ($0.representedObject as? Int) == settings.recordingFrameRate.rawValue }) {
            fpsPopup.selectItem(at: idx)
        }

        let cursorOn = settings.recordingShowsCursor
        cursorBtn.image = NSImage(
            systemSymbolName: cursorOn ? "cursorarrow.click.2" : "cursorarrow",
            accessibilityDescription: "光标"
        )
        cursorBtn.layer?.backgroundColor = (cursorOn ? NSColor.controlAccentColor : NSColor(white: 1, alpha: 0.10)).cgColor
        cursorBtn.toolTip = cursorOn ? "录制鼠标光标：开" : "录制鼠标光标：关"

        if let idx = countdownPopup.itemArray.firstIndex(where: { ($0.representedObject as? Int) == settings.recordingCountdown }) {
            countdownPopup.selectItem(at: idx)
        }

        lastRegionBtn.isHidden = !hasSavedRegionOnDisplay

        glass.layoutSubtreeIfNeeded()
        let size = glass.subviews.first?.fittingSize ?? CGSize(width: 480, height: 74)
        glass.frame = NSRect(origin: .zero, size: size)
        frame.size = size
    }

    private func configureToggleButton(_ btn: NSButton, action: Selector, minWidth: CGFloat = 68) {
        btn.isBordered = false
        btn.imagePosition = .imageLeading
        btn.font = .systemFont(ofSize: 11.5, weight: .medium)
        btn.contentTintColor = .white
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 6
        btn.target = self
        btn.action = action
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.heightAnchor.constraint(equalToConstant: 25).isActive = true
        btn.widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth).isActive = true
    }

    private func configureActionButton(_ btn: NSButton, title: String, bgColor: NSColor, action: Selector) {
        btn.title = title
        btn.isBordered = false
        btn.font = .systemFont(ofSize: 11.5, weight: .medium)
        btn.contentTintColor = .white
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 6
        btn.layer?.backgroundColor = bgColor.cgColor
        btn.target = self
        btn.action = action
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.heightAnchor.constraint(equalToConstant: 25).isActive = true
        btn.widthAnchor.constraint(greaterThanOrEqualToConstant: title.count > 3 ? 76 : 42).isActive = true
    }

    private func makeDivider() -> NSView {
        let div = NSView()
        div.wantsLayer = true
        div.layer?.backgroundColor = NSColor(white: 1, alpha: 0.20).cgColor
        div.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            div.widthAnchor.constraint(equalToConstant: 1),
            div.heightAnchor.constraint(equalToConstant: 16)
        ])
        return div
    }

    @objc private func handleSysAudio() { callbacks.onToggleSystemAudio() }
    @objc private func handleWindowAppAudioOnly() { callbacks.onToggleWindowAppAudioOnly() }
    @objc private func applyDimensions() {
        let widthText = widthField.currentEditor()?.string ?? widthField.stringValue
        let heightText = heightField.currentEditor()?.string ?? heightField.stringValue
        guard let width = Int(widthText.trimmingCharacters(in: .whitespaces)),
              let height = Int(heightText.trimmingCharacters(in: .whitespaces)),
              callbacks.onSetDimensions(width, height) else {
            NSSound.beep()
            return
        }
        widthField.stringValue = String(width)
        heightField.stringValue = String(height)
    }

    @objc private func handleMic() { callbacks.onToggleMicrophone() }
    @objc private func handleMicChanged() {
        let id = micPopup.selectedItem?.representedObject as? String
        callbacks.onSelectMicrophoneID((id?.isEmpty ?? true) ? nil : id)
    }
    @objc private func handleAspectChanged() {
        if let raw = aspectPopup.selectedItem?.representedObject as? String,
           let ratio = RecordingAspectRatio(rawValue: raw) {
            callbacks.onSelectAspectRatio(ratio)
        }
    }
    @objc private func handleFPSChanged() {
        if let raw = fpsPopup.selectedItem?.representedObject as? Int,
           let fps = RecordingFrameRate(rawValue: raw) {
            callbacks.onSelectFrameRate(fps)
        }
    }
    @objc private func handleToggleCursor() { callbacks.onToggleShowsCursor() }
    @objc private func handleCountdownChanged() {
        if let sec = countdownPopup.selectedItem?.representedObject as? Int {
            callbacks.onSelectCountdown(sec)
        }
    }
    @objc private func handleLastRegion() { callbacks.onRestoreLastRegion() }
    @objc private func handleFullScreen() { callbacks.onSelectFullScreen() }
    @objc private func handleCancel() { callbacks.onCancel() }
    @objc private func handleStart() { callbacks.onStartRecording() }
}

/// Live translucent recording region/window selection canvas (top-left flipped coordinates).
/// Crucially paints a 1% alpha hit-capture wash over the cutout so macOS NEVER passes clicks through to apps behind it!
@MainActor
final class RecordSelectionOverlayView: NSView {
    struct SelectionResult {
        let displayID: CGDirectDisplayID
        let screen: NSScreen
        let target: RecordingTarget
        let regionLocalFlipped: CGRect
    }

    private enum Handle: CaseIterable {
        case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
    }

    private enum DragMode {
        case none
        case pendingClickOrDrag(start: CGPoint, hoveredWindow: WindowCandidate?)
        case drawing(start: CGPoint)
        case moving(start: CGPoint, initialRect: CGRect)
        case resizing(handle: Handle, initialRect: CGRect)
    }

    let displayID: CGDirectDisplayID
    let screen: NSScreen
    private let localWindows: [WindowCandidate]
    private let settings: AppSettings
    private let microphones: [AVCaptureDevice]
    private let onActivateDisplay: (CGDirectDisplayID) -> Void
    private let onStartRecording: (SelectionResult) -> Void
    private let onCancel: () -> Void

    private var selectionRect: CGRect?
    private var selectedWindowID: CGWindowID?
    private var activeAspectRatio: RecordingAspectRatio = .free
    private var hoveredWindow: WindowCandidate?
    private var isMouseInside = false
    private var dragMode: DragMode = .none
    private var prepToolbar: RecordingPrepToolbarView!
    private var trackingArea: NSTrackingArea?
    private var micLevelMonitor: EphemeralMicLevelMonitor?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    init(
        displayID: CGDirectDisplayID,
        screen: NSScreen,
        localWindows: [WindowCandidate],
        settings: AppSettings,
        microphones: [AVCaptureDevice],
        onActivateDisplay: @escaping (CGDirectDisplayID) -> Void,
        onStartRecording: @escaping (SelectionResult) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.displayID = displayID
        self.screen = screen
        self.localWindows = localWindows
        self.settings = settings
        self.microphones = microphones
        self.onActivateDisplay = onActivateDisplay
        self.onStartRecording = onStartRecording
        self.onCancel = onCancel
        super.init(frame: CGRect(origin: .zero, size: screen.frame.size))
        wantsLayer = true
        setupPrepToolbar()
        micLevelMonitor = EphemeralMicLevelMonitor { [weak self] level in
            self?.prepToolbar.updateMicLevel(level)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var savedRegionOnThisDisplay: CGRect? {
        guard let saved = settings.lastRecordingRegion, saved.displayID == displayID else { return nil }
        let clipped = saved.cgRect.intersection(bounds)
        guard !clipped.isNull, clipped.width >= 40, clipped.height >= 40 else { return nil }
        return clipped
    }

    private func setupPrepToolbar() {
        prepToolbar = RecordingPrepToolbarView(
            microphones: microphones,
            callbacks: RecordingPrepToolbarView.Callbacks(
                onToggleSystemAudio: { [weak self] in
                    guard let self else { return }
                    self.settings.recordingAudio.captureSystemAudio.toggle()
                    self.refreshPrepBar()
                },
                onToggleWindowAppAudioOnly: { [weak self] in
                    guard let self else { return }
                    self.settings.recordingAudio.captureWindowAppAudioOnly.toggle()
                    self.refreshPrepBar()
                },
                onToggleMicrophone: { [weak self] in
                    self?.toggleMicrophoneWithPermissionCheck()
                },
                onSelectMicrophoneID: { [weak self] id in
                    guard let self else { return }
                    self.settings.recordingAudio.microphoneDeviceID = id
                    self.syncMicMonitor()
                },
                onSelectAspectRatio: { [weak self] ratio in
                    self?.applyAspectRatio(ratio)
                },
                onSetDimensions: { [weak self] width, height in
                    self?.applyDimensions(width: width, height: height) ?? false
                },
                onSelectFrameRate: { [weak self] fps in
                    self?.settings.recordingFrameRate = fps
                },
                onToggleShowsCursor: { [weak self] in
                    guard let self else { return }
                    self.settings.recordingShowsCursor.toggle()
                    self.refreshPrepBar()
                },
                onSelectCountdown: { [weak self] sec in
                    self?.settings.recordingCountdown = sec
                },
                onSelectFullScreen: { [weak self] in
                    guard let self else { return }
                    self.selectedWindowID = nil
                    self.activeAspectRatio = .free
                    self.selectionRect = self.bounds
                    self.refreshPrepBar()
                    self.needsDisplay = true
                },
                onRestoreLastRegion: { [weak self] in
                    self?.restoreSavedRegionIfAvailable()
                },
                onCancel: { [weak self] in
                    self?.onCancel()
                },
                onStartRecording: { [weak self] in
                    self?.confirmStartRecording()
                }
            )
        )
        prepToolbar.isHidden = true
        addSubview(prepToolbar)
    }

    private func syncMicMonitor() {
        let shouldMonitor = (selectionRect != nil) && settings.recordingAudio.captureMicrophone
        micLevelMonitor?.update(
            enabled: shouldMonitor,
            deviceID: settings.recordingAudio.microphoneDeviceID
        )
    }

    private func applyDimensions(width: Int, height: Int) -> Bool {
        guard let current = selectionRect, selectedWindowID == nil else { return false }
        let scale = screen.backingScaleFactor
        let size = CGSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale)
        guard width.isMultiple(of: 2), height.isMultiple(of: 2),
              size.width >= 24, size.height >= 24,
              size.width <= bounds.width, size.height <= bounds.height else { return false }

        let x = min(bounds.maxX - size.width, max(bounds.minX, current.minX))
        let y = min(bounds.maxY - size.height, max(bounds.minY, current.minY))
        selectionRect = CGRect(origin: CGPoint(x: x, y: y), size: size)
        activeAspectRatio = .free
        window?.makeFirstResponder(self)
        refreshPrepBar()
        needsDisplay = true
        return true
    }

    private func applyAspectRatio(_ ratio: RecordingAspectRatio) {
        activeAspectRatio = ratio
        if let targetRatio = ratio.widthToHeightRatio, let current = selectionRect {
            selectedWindowID = nil
            selectionRect = fitRect(current, toAspectRatio: targetRatio)
            refreshPrepBar()
            needsDisplay = true
        }
    }

    private func fitRect(_ rect: CGRect, toAspectRatio targetRatio: CGFloat) -> CGRect {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        var newW = rect.width
        var newH = newW / targetRatio
        if newH > bounds.height - 20 {
            newH = bounds.height - 20
            newW = newH * targetRatio
        }
        if newW > bounds.width - 20 {
            newW = bounds.width - 20
            newH = newW / targetRatio
        }
        newW = max(40, newW)
        newH = max(40, newH)
        var x = center.x - newW / 2
        var y = center.y - newH / 2
        x = max(0, min(x, bounds.width - newW))
        y = max(0, min(y, bounds.height - newH))
        return CGRect(x: x, y: y, width: newW, height: newH)
    }

    private func toggleMicrophoneWithPermissionCheck() {
        if settings.recordingAudio.captureMicrophone {
            settings.recordingAudio.captureMicrophone = false
            refreshPrepBar()
            syncMicMonitor()
            return
        }

        Task { @MainActor [weak self] in
            guard let self else { return }
            let status = PermissionManager.microphoneStatus()
            if status == .authorized {
                self.settings.recordingAudio.captureMicrophone = true
            } else if status == .notDetermined {
                let granted = await PermissionManager.requestMicrophoneAccess()
                self.settings.recordingAudio.captureMicrophone = granted
            } else {
                self.settings.recordingAudio.captureMicrophone = false
                if let url = SystemPermissionKind.microphone.systemSettingsURL {
                    NSWorkspace.shared.open(url)
                }
            }
            self.refreshPrepBar()
            self.syncMicMonitor()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea { removeTrackingArea(existing) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    func initializeIfMouseInside(restoreLastRegion: Bool = false) {
        if restoreLastRegion, let saved = savedRegionOnThisDisplay {
            selectedWindowID = nil
            selectionRect = saved
            refreshPrepBar()
            syncMicMonitor()
            needsDisplay = true
            return
        }
        guard let window, window.frame.contains(NSEvent.mouseLocation) else { return }
        let pt = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        isMouseInside = true
        hoveredWindow = localWindows.first(where: { $0.frame.contains(pt) })
        NSCursor.crosshair.set()
        needsDisplay = true
    }

    @discardableResult
    func restoreSavedRegionIfAvailable() -> Bool {
        guard let saved = savedRegionOnThisDisplay else { return false }
        onActivateDisplay(displayID)
        selectedWindowID = nil
        activeAspectRatio = .free
        selectionRect = saved
        refreshPrepBar()
        syncMicMonitor()
        needsDisplay = true
        return true
    }

    func clearSelection() {
        selectionRect = nil
        selectedWindowID = nil
        prepToolbar.isHidden = true
        micLevelMonitor?.stop()
        needsDisplay = true
    }

    func teardown() {
        prepToolbar.isHidden = true
        micLevelMonitor?.stop()
        micLevelMonitor = nil
        if let existing = trackingArea {
            removeTrackingArea(existing)
            trackingArea = nil
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        // CRITICAL: Paint near-invisible 1% alpha across the entire overlay so WindowServer NEVER makes
        // the live cutout click-through! Every mouseDown/mouseDragged anywhere on screen is captured reliably.
        ctx.setFillColor(NSColor(white: 0, alpha: 0.01).cgColor)
        ctx.fill(bounds)

        let cutout = selectionRect ?? (isMouseInside ? (hoveredWindow?.frame ?? bounds) : nil)

        ctx.saveGState()
        ctx.setFillColor(NSColor(white: 0, alpha: 0.36).cgColor)
        let maskPath = CGMutablePath()
        maskPath.addRect(bounds)
        if let cutout {
            maskPath.addRect(cutout)
        }
        ctx.addPath(maskPath)
        ctx.fillPath(using: .evenOdd)
        ctx.restoreGState()

        if let sel = selectionRect {
            ctx.saveGState()
            ctx.setStrokeColor(NSColor.systemRed.withAlphaComponent(0.95).cgColor)
            ctx.setLineWidth(2.0)
            ctx.setLineDash(phase: 0, lengths: [6, 4])
            ctx.stroke(sel)
            ctx.setLineDash(phase: 0, lengths: [])

            let r: CGFloat = 4.5
            for handle in Handle.allCases {
                let pt = point(for: handle, in: sel)
                let dot = CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2)
                ctx.setFillColor(NSColor.white.cgColor)
                ctx.fillEllipse(in: dot)
                ctx.setStrokeColor(NSColor.systemRed.cgColor)
                ctx.setLineWidth(1.5)
                ctx.strokeEllipse(in: dot)
            }
            ctx.restoreGState()
        } else if isMouseInside, let hover = cutout {
            ctx.saveGState()
            ctx.setStrokeColor(NSColor.systemRed.withAlphaComponent(0.90).cgColor)
            ctx.setLineWidth(2.5)
            ctx.stroke(hover.insetBy(dx: 1.25, dy: 1.25))
            ctx.restoreGState()

            let lastHint = savedRegionOnThisDisplay != nil ? " / L 恢复上次区域" : ""
            let tip = hoveredWindow != nil
                ? "录屏 · \(hoveredWindow!.ownerName) (\(Int(hover.width))×\(Int(hover.height))) — 拖拽框选 / 单击窗口\(lastHint) / Esc 取消"
                : "录屏 · 全屏 (\(Int(hover.width))×\(Int(hover.height))) — 拖拽框选 / 单击全屏\(lastHint) / Esc 取消"
            drawTipPill(tip, anchor: hover, in: ctx)
        }
    }

    private func drawTipPill(_ text: String, anchor: CGRect, in ctx: CGContext) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let attr = NSAttributedString(string: text, attributes: attrs)
        let sz = attr.size()
        let w = sz.width + 18
        let h = sz.height + 8
        let x = max(8, min(anchor.minX, bounds.width - w - 8))
        var y = anchor.minY - h - 8
        if y < 8 { y = anchor.minY + 12 }

        let rect = CGRect(x: x, y: y, width: w, height: h)
        ctx.saveGState()
        ctx.setFillColor(NSColor(white: 0.08, alpha: 0.88).cgColor)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil))
        ctx.fillPath()
        ctx.restoreGState()
        attr.draw(at: CGPoint(x: rect.minX + 9, y: rect.minY + 4))
    }

    private func refreshPrepBar() {
        guard let sel = selectionRect else {
            prepToolbar.isHidden = true
            return
        }

        let pxW = max(2, Int((sel.width * screen.backingScaleFactor).rounded()) & ~1)
        let pxH = max(2, Int((sel.height * screen.backingScaleFactor).rounded()) & ~1)
        prepToolbar.update(
            pixelWidth: pxW,
            pixelHeight: pxH,
            aspectRatio: activeAspectRatio,
            isWindowTarget: selectedWindowID != nil,
            hasSavedRegionOnDisplay: savedRegionOnThisDisplay != nil,
            settings: settings
        )

        let size = prepToolbar.frame.size
        let margin: CGFloat = 12
        var x = sel.midX - size.width / 2
        x = max(margin, min(x, bounds.width - size.width - margin))

        var y = sel.maxY + 10
        if y + size.height + margin > bounds.height {
            let above = sel.minY - size.height - 10
            y = above >= margin ? above : (bounds.height - size.height - 20)
        }
        prepToolbar.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        prepToolbar.isHidden = false
    }

    private func confirmStartRecording() {
        guard let sel = selectionRect else { return }
        micLevelMonitor?.stop()
        let isFullScreen = sel.equalTo(bounds)
        let target: RecordingTarget
        if let windowID = selectedWindowID {
            target = .window(windowID: windowID)
        } else if isFullScreen {
            target = .display(displayID: displayID)
        } else {
            target = .region(displayID: displayID, rect: sel)
            settings.lastRecordingRegion = SavedRecordingRegion(displayID: displayID, rect: sel)
        }
        onStartRecording(
            SelectionResult(
                displayID: displayID,
                screen: screen,
                target: target,
                regionLocalFlipped: sel
            )
        )
    }

    // MARK: - Mouse & Keyboard

    override func mouseEntered(with event: NSEvent) {
        isMouseInside = true
        window?.makeKey()
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        if selectionRect == nil {
            hoveredWindow = localWindows.first(where: { $0.frame.contains(pt) })
            NSCursor.crosshair.set()
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        isMouseInside = false
        if selectionRect == nil {
            hoveredWindow = nil
            needsDisplay = true
        }
    }

    override func mouseMoved(with event: NSEvent) {
        isMouseInside = true
        let pt = convert(event.locationInWindow, from: nil)
        if selectionRect == nil {
            hoveredWindow = localWindows.first(where: { $0.frame.contains(pt) })
            NSCursor.crosshair.set()
            needsDisplay = true
        } else if let sel = selectionRect {
            if !prepToolbar.isHidden, prepToolbar.frame.contains(pt) {
                NSCursor.arrow.set()
            } else if hitTestHandle(at: pt, in: sel) != nil {
                NSCursor.crosshair.set()
            } else if sel.contains(pt) {
                NSCursor.openHand.set()
            } else {
                NSCursor.crosshair.set()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if !prepToolbar.isHidden, prepToolbar.frame.contains(pt) {
            return
        }

        guard let sel = selectionRect else {
            onActivateDisplay(displayID)
            dragMode = .pendingClickOrDrag(start: pt, hoveredWindow: hoveredWindow)
            return
        }

        if let handle = hitTestHandle(at: pt, in: sel) {
            selectedWindowID = nil
            prepToolbar.isHidden = true
            dragMode = .resizing(handle: handle, initialRect: sel)
            return
        }

        if sel.contains(pt) {
            selectedWindowID = nil
            prepToolbar.isHidden = true
            dragMode = .moving(start: pt, initialRect: sel)
            return
        }

        // Clicking & dragging outside an existing selection starts a fresh freehand recording region!
        onActivateDisplay(displayID)
        selectedWindowID = nil
        selectionRect = nil
        prepToolbar.isHidden = true
        dragMode = .drawing(start: pt)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = CGPoint(
            x: max(0, min(bounds.width, convert(event.locationInWindow, from: nil).x)),
            y: max(0, min(bounds.height, convert(event.locationInWindow, from: nil).y))
        )

        switch dragMode {
        case .none:
            break
        case .pendingClickOrDrag(let start, _):
            if hypot(pt.x - start.x, pt.y - start.y) > 4 {
                selectedWindowID = nil
                dragMode = .drawing(start: start)
                selectionRect = makeConstrainedRect(from: start, to: pt)
                needsDisplay = true
            }
        case .drawing(let start):
            selectionRect = makeConstrainedRect(from: start, to: pt)
            needsDisplay = true
        case .moving(let start, let initial):
            var moved = initial.offsetBy(dx: pt.x - start.x, dy: pt.y - start.y)
            moved.origin.x = max(0, min(moved.origin.x, bounds.width - moved.width))
            moved.origin.y = max(0, min(moved.origin.y, bounds.height - moved.height))
            selectionRect = moved
            needsDisplay = true
        case .resizing(let handle, let initial):
            selectionRect = resized(initial, handle: handle, to: pt)
            needsDisplay = true
        }
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            dragMode = .none
            refreshPrepBar()
            syncMicMonitor()
            needsDisplay = true
        }

        switch dragMode {
        case .pendingClickOrDrag(_, let hoveredWin):
            if let hoveredWin {
                selectedWindowID = hoveredWin.id
                selectionRect = hoveredWin.frame
            } else {
                selectedWindowID = nil
                selectionRect = bounds
            }
        case .drawing:
            if let sel = selectionRect, sel.width < 24 || sel.height < 24 {
                selectionRect = nil
            }
        default:
            break
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        if selectionRect != nil {
            clearSelection()
        } else {
            onCancel()
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) {
            onCancel()
            return
        }
        if event.charactersIgnoringModifiers?.lowercased() == "l", selectionRect == nil {
            _ = restoreSavedRegionIfAvailable()
            return
        }
        if (event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter)),
           selectionRect != nil {
            confirmStartRecording()
        }
    }

    // MARK: - Handle Geometry

    private func makeConstrainedRect(from start: CGPoint, to pt: CGPoint) -> CGRect {
        var dx = pt.x - start.x
        var dy = pt.y - start.y
        if let ratio = activeAspectRatio.widthToHeightRatio {
            let absW = abs(dx)
            let absH = abs(dy)
            let targetH = max(absH, absW / ratio)
            let targetW = targetH * ratio
            dx = dx >= 0 ? targetW : -targetW
            dy = dy >= 0 ? targetH : -targetH
        }
        return CGRect(x: start.x, y: start.y, width: dx, height: dy).standardized.intersection(bounds)
    }

    private func point(for handle: Handle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .top: return CGPoint(x: rect.midX, y: rect.minY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .right: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .bottom: return CGPoint(x: rect.midX, y: rect.maxY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .left: return CGPoint(x: rect.minX, y: rect.midY)
        }
    }

    private func hitTestHandle(at pt: CGPoint, in rect: CGRect) -> Handle? {
        for h in Handle.allCases where hypot(pt.x - point(for: h, in: rect).x, pt.y - point(for: h, in: rect).y) <= 10 {
            return h
        }
        return nil
    }

    private func resized(_ rect: CGRect, handle: Handle, to pt: CGPoint) -> CGRect {
        var minX = rect.minX, maxX = rect.maxX, minY = rect.minY, maxY = rect.maxY
        switch handle {
        case .topLeft: minX = pt.x; minY = pt.y
        case .top: minY = pt.y
        case .topRight: maxX = pt.x; minY = pt.y
        case .right: maxX = pt.x
        case .bottomRight: maxX = pt.x; maxY = pt.y
        case .bottom: maxY = pt.y
        case .bottomLeft: minX = pt.x; maxY = pt.y
        case .left: minX = pt.x
        }
        var result = CGRect(
            x: min(minX, maxX),
            y: min(minY, maxY),
            width: max(32, abs(maxX - minX)),
            height: max(32, abs(maxY - minY))
        )
        if let ratio = activeAspectRatio.widthToHeightRatio {
            if handle == .top || handle == .bottom {
                result.size.width = result.height * ratio
            } else {
                result.size.height = result.width / ratio
            }
        }
        return result.intersection(bounds)
    }
}
