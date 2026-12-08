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

/// Pure AppKit recording preparation toolbar (zero SwiftUI hosting click/flip quirks).
@MainActor
private final class RecordingPrepToolbarView: NSView {
    struct Callbacks {
        let onToggleSystemAudio: () -> Void
        let onToggleMicrophone: () -> Void
        let onSelectMicrophoneID: (String?) -> Void
        let onSelectFrameRate: (RecordingFrameRate) -> Void
        let onSelectFullScreen: () -> Void
        let onCancel: () -> Void
        let onStartRecording: () -> Void
    }

    private let callbacks: Callbacks
    private let microphones: [AVCaptureDevice]
    private let glass = NSVisualEffectView()

    private let dimLabel = NSTextField(labelWithString: "")
    private let sysAudioBtn = NSButton()
    private let micBtn = NSButton()
    private let micPopup = NSPopUpButton()
    private let fpsPopup = NSPopUpButton()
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

        dimLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        dimLabel.textColor = NSColor(white: 0.94, alpha: 1)

        configureToggleButton(sysAudioBtn, action: #selector(handleSysAudio))
        configureToggleButton(micBtn, action: #selector(handleMic))

        micPopup.controlSize = .small
        micPopup.font = .systemFont(ofSize: 11.5)
        micPopup.addItem(withTitle: "默认麦克风")
        micPopup.lastItem?.representedObject = ""
        for dev in microphones {
            micPopup.addItem(withTitle: dev.localizedName)
            micPopup.lastItem?.representedObject = dev.uniqueID
        }
        micPopup.target = self
        micPopup.action = #selector(handleMicChanged)
        micPopup.translatesAutoresizingMaskIntoConstraints = false
        micPopup.widthAnchor.constraint(lessThanOrEqualToConstant: 120).isActive = true

        fpsPopup.controlSize = .small
        fpsPopup.font = .systemFont(ofSize: 11.5)
        for fps in RecordingFrameRate.allCases {
            fpsPopup.addItem(withTitle: fps.displayName)
            fpsPopup.lastItem?.representedObject = fps.rawValue
        }
        fpsPopup.target = self
        fpsPopup.action = #selector(handleFPSChanged)

        configureActionButton(fullScreenBtn, title: "全屏", bgColor: NSColor(white: 1, alpha: 0.12), action: #selector(handleFullScreen))
        configureActionButton(cancelBtn, title: "取消", bgColor: NSColor(white: 1, alpha: 0.12), action: #selector(handleCancel))
        configureActionButton(startBtn, title: "● 开始录制", bgColor: NSColor.systemRed, action: #selector(handleStart))
        startBtn.font = .systemFont(ofSize: 12, weight: .semibold)

        let stack = NSStackView(views: [
            dimLabel,
            makeDivider(),
            sysAudioBtn,
            micBtn,
            micPopup,
            makeDivider(),
            fpsPopup,
            fullScreenBtn,
            cancelBtn,
            startBtn
        ])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 7, left: 10, bottom: 7, right: 10)

        glass.addSubview(stack)
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            stack.topAnchor.constraint(equalTo: glass.topAnchor),
            stack.bottomAnchor.constraint(equalTo: glass.bottomAnchor)
        ])
    }

    func update(dimensionText: String, settings: AppSettings) {
        dimLabel.stringValue = dimensionText

        let sysOn = settings.recordingAudio.captureSystemAudio
        sysAudioBtn.title = sysOn ? " 媒体声" : " 静音"
        sysAudioBtn.image = NSImage(systemSymbolName: sysOn ? "speaker.wave.2.fill" : "speaker.slash", accessibilityDescription: nil)
        sysAudioBtn.layer?.backgroundColor = (sysOn ? NSColor.controlAccentColor : NSColor(white: 1, alpha: 0.10)).cgColor

        let micOn = settings.recordingAudio.captureMicrophone
        micBtn.title = micOn ? " 麦克风" : " 无麦"
        micBtn.image = NSImage(systemSymbolName: micOn ? "mic.fill" : "mic.slash", accessibilityDescription: nil)
        micBtn.layer?.backgroundColor = (micOn ? NSColor.controlAccentColor : NSColor(white: 1, alpha: 0.10)).cgColor

        micPopup.isHidden = !(micOn && !microphones.isEmpty)
        let selectedMicID = settings.recordingAudio.microphoneDeviceID ?? ""
        if let idx = micPopup.itemArray.firstIndex(where: { ($0.representedObject as? String) == selectedMicID }) {
            micPopup.selectItem(at: idx)
        }

        if let idx = fpsPopup.itemArray.firstIndex(where: { ($0.representedObject as? Int) == settings.recordingFrameRate.rawValue }) {
            fpsPopup.selectItem(at: idx)
        }

        glass.layoutSubtreeIfNeeded()
        let size = glass.subviews.first?.fittingSize ?? CGSize(width: 520, height: 38)
        glass.frame = NSRect(origin: .zero, size: size)
        frame.size = size
    }

    private func configureToggleButton(_ btn: NSButton, action: Selector) {
        btn.isBordered = false
        btn.imagePosition = .imageLeading
        btn.font = .systemFont(ofSize: 11.5, weight: .medium)
        btn.contentTintColor = .white
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 6
        btn.target = self
        btn.action = action
        btn.translatesAutoresizingMaskIntoConstraints = false
        btn.heightAnchor.constraint(equalToConstant: 26).isActive = true
        btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 72).isActive = true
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
        btn.heightAnchor.constraint(equalToConstant: 26).isActive = true
        btn.widthAnchor.constraint(greaterThanOrEqualToConstant: title.count > 3 ? 82 : 44).isActive = true
    }

    private func makeDivider() -> NSView {
        let div = NSView()
        div.wantsLayer = true
        div.layer?.backgroundColor = NSColor(white: 1, alpha: 0.20).cgColor
        div.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            div.widthAnchor.constraint(equalToConstant: 1),
            div.heightAnchor.constraint(equalToConstant: 18)
        ])
        return div
    }

    @objc private func handleSysAudio() { callbacks.onToggleSystemAudio() }
    @objc private func handleMic() { callbacks.onToggleMicrophone() }
    @objc private func handleMicChanged() {
        let id = micPopup.selectedItem?.representedObject as? String
        callbacks.onSelectMicrophoneID((id?.isEmpty ?? true) ? nil : id)
    }
    @objc private func handleFPSChanged() {
        if let raw = fpsPopup.selectedItem?.representedObject as? Int,
           let fps = RecordingFrameRate(rawValue: raw) {
            callbacks.onSelectFrameRate(fps)
        }
    }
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
    private var hoveredWindow: WindowCandidate?
    private var isMouseInside = false
    private var dragMode: DragMode = .none
    private var prepToolbar: RecordingPrepToolbarView!
    private var trackingArea: NSTrackingArea?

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
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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
                onToggleMicrophone: { [weak self] in
                    self?.toggleMicrophoneWithPermissionCheck()
                },
                onSelectMicrophoneID: { [weak self] id in
                    self?.settings.recordingAudio.microphoneDeviceID = id
                },
                onSelectFrameRate: { [weak self] fps in
                    self?.settings.recordingFrameRate = fps
                },
                onSelectFullScreen: { [weak self] in
                    guard let self else { return }
                    self.selectedWindowID = nil
                    self.selectionRect = self.bounds
                    self.refreshPrepBar()
                    self.needsDisplay = true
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

    private func toggleMicrophoneWithPermissionCheck() {
        if settings.recordingAudio.captureMicrophone {
            settings.recordingAudio.captureMicrophone = false
            refreshPrepBar()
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

    func initializeIfMouseInside() {
        guard let window, window.frame.contains(NSEvent.mouseLocation) else { return }
        let pt = convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        isMouseInside = true
        hoveredWindow = localWindows.first(where: { $0.frame.contains(pt) })
        NSCursor.crosshair.set()
        needsDisplay = true
    }

    func clearSelection() {
        selectionRect = nil
        selectedWindowID = nil
        prepToolbar.isHidden = true
        needsDisplay = true
    }

    func teardown() {
        prepToolbar.isHidden = true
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

            let tip = hoveredWindow != nil
                ? "录屏 · \(hoveredWindow!.ownerName) (\(Int(hover.width))×\(Int(hover.height))) — 按住拖拽自由框选 / 单击选中窗口 / Esc 取消"
                : "录屏 · 全屏 (\(Int(hover.width))×\(Int(hover.height))) — 按住拖拽自由框选 / 单击选中全屏 / Esc 取消"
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
        prepToolbar.update(dimensionText: "\(pxW) × \(pxH) px", settings: settings)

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
        let isFullScreen = abs(sel.width - bounds.width) < 2 && abs(sel.height - bounds.height) < 2
        let target: RecordingTarget
        if let windowID = selectedWindowID {
            target = .window(windowID: windowID)
        } else if isFullScreen {
            target = .display(displayID: displayID)
        } else {
            target = .region(displayID: displayID, rect: sel)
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
                selectionRect = CGRect(x: start.x, y: start.y, width: pt.x - start.x, height: pt.y - start.y).standardized
                needsDisplay = true
            }
        case .drawing(let start):
            selectionRect = CGRect(x: start.x, y: start.y, width: pt.x - start.x, height: pt.y - start.y).standardized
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
        if (event.keyCode == UInt16(kVK_Return) || event.keyCode == UInt16(kVK_ANSI_KeypadEnter)),
           selectionRect != nil {
            confirmStartRecording()
        }
    }

    // MARK: - Handle Geometry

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
        return CGRect(
            x: min(minX, maxX),
            y: min(minY, maxY),
            width: max(32, abs(maxX - minX)),
            height: max(32, abs(maxY - minY))
        ).intersection(bounds)
    }
}
