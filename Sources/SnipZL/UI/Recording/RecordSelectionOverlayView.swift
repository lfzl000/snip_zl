import AppKit
import AVFoundation
import Carbon
import SnipZLCore
import SwiftUI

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
        self.isReleasedWhenClosed = false
        self.setFrame(screen.frame, display: false)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Interactive recording preparation bar mounted right below the selected recording area.
private struct RecordingPrepBarView: View {
    @ObservedObject var settings: AppSettings
    let microphones: [AVCaptureDevice]
    let dimensionText: String
    let onSelectFullScreen: () -> Void
    let onStartRecording: () -> Void
    let onCancel: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(dimensionText)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.white.opacity(0.9))

            Divider().frame(height: 18)

            // System / Media audio toggle (zero virtual audio driver)
            Toggle(isOn: $settings.recordingAudio.captureSystemAudio) {
                Label("媒体声音", systemImage: settings.recordingAudio.captureSystemAudio ? "speaker.wave.2.fill" : "speaker.slash")
                    .font(.caption)
            }
            .toggleStyle(.button)
            .controlSize(.small)

            // Microphone toggle (on-demand permission request)
            Toggle(isOn: Binding(
                get: { settings.recordingAudio.captureMicrophone },
                set: { enabled in
                    if enabled {
                        Task { @MainActor in
                            let status = PermissionManager.microphoneStatus()
                            if status == .notDetermined {
                                let granted = await PermissionManager.requestMicrophoneAccess()
                                settings.recordingAudio.captureMicrophone = granted
                            } else if status == .authorized {
                                settings.recordingAudio.captureMicrophone = true
                            } else {
                                settings.recordingAudio.captureMicrophone = false
                                if let url = SystemPermissionKind.microphone.systemSettingsURL {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }
                    } else {
                        settings.recordingAudio.captureMicrophone = false
                    }
                }
            )) {
                Label("麦克风", systemImage: settings.recordingAudio.captureMicrophone ? "mic.fill" : "mic.slash")
                    .font(.caption)
            }
            .toggleStyle(.button)
            .controlSize(.small)

            if settings.recordingAudio.captureMicrophone, !microphones.isEmpty {
                Picker("", selection: Binding(
                    get: { settings.recordingAudio.microphoneDeviceID ?? "" },
                    set: { settings.recordingAudio.microphoneDeviceID = $0.isEmpty ? nil : $0 }
                )) {
                    Text("默认麦").tag("")
                    ForEach(microphones, id: \.uniqueID) { dev in
                        Text(dev.localizedName).tag(dev.uniqueID)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: 110)
                .controlSize(.small)
            }

            Divider().frame(height: 18)

            Picker("", selection: $settings.recordingFrameRate) {
                ForEach(RecordingFrameRate.allCases) { fps in
                    Text(fps.displayName).tag(fps)
                }
            }
            .labelsHidden()
            .frame(width: 72)
            .controlSize(.small)

            Button("全屏") {
                onSelectFullScreen()
            }
            .controlSize(.small)

            Button("取消") {
                onCancel()
            }
            .controlSize(.small)

            Button {
                onStartRecording()
            } label: {
                Label("开始录制", systemImage: "record.circle.fill")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
        .environment(\.colorScheme, .dark)
    }
}

/// Live translucent recording region/window selection canvas (top-left flipped coordinates).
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
    private var prepBarHost: NSHostingView<RecordingPrepBarView>?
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
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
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
        needsDisplay = true
    }

    func clearSelection() {
        selectionRect = nil
        selectedWindowID = nil
        prepBarHost?.removeFromSuperview()
        prepBarHost = nil
        needsDisplay = true
    }

    func teardown() {
        prepBarHost?.removeFromSuperview()
        prepBarHost = nil
        if let existing = trackingArea {
            removeTrackingArea(existing)
            trackingArea = nil
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let cutout = selectionRect ?? (isMouseInside ? (hoveredWindow?.frame ?? bounds) : nil)

        ctx.saveGState()
        ctx.setFillColor(NSColor(white: 0, alpha: 0.34).cgColor)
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
            ctx.setStrokeColor(NSColor.systemRed.withAlphaComponent(0.85).cgColor)
            ctx.setLineWidth(2.5)
            ctx.stroke(hover.insetBy(dx: 1.25, dy: 1.25))
            ctx.restoreGState()

            let tip = hoveredWindow != nil
                ? "录屏 · \(hoveredWindow!.ownerName) (\(Int(hover.width))×\(Int(hover.height))) — 单击录窗口 / 拖拽框选"
                : "录屏 · 全屏 (\(Int(hover.width))×\(Int(hover.height))) — 单击录全屏 / 拖拽框选"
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
        let w = sz.width + 16
        let h = sz.height + 8
        let x = max(8, min(anchor.minX, bounds.width - w - 8))
        var y = anchor.minY - h - 8
        if y < 8 { y = anchor.minY + 12 }

        let rect = CGRect(x: x, y: y, width: w, height: h)
        ctx.saveGState()
        ctx.setFillColor(NSColor(white: 0.08, alpha: 0.85).cgColor)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: 6, cornerHeight: 6, transform: nil))
        ctx.fillPath()
        ctx.restoreGState()
        attr.draw(at: CGPoint(x: rect.minX + 8, y: rect.minY + 4))
    }

    private func refreshPrepBar() {
        guard let sel = selectionRect else {
            prepBarHost?.removeFromSuperview()
            prepBarHost = nil
            return
        }

        let pxW = Int((sel.width * screen.backingScaleFactor).rounded()) & ~1
        let pxH = Int((sel.height * screen.backingScaleFactor).rounded()) & ~1
        let dimText = "\(max(2, pxW)) × \(max(2, pxH)) px"

        let view = RecordingPrepBarView(
            settings: settings,
            microphones: microphones,
            dimensionText: dimText,
            onSelectFullScreen: { [weak self] in
                guard let self else { return }
                self.selectedWindowID = nil
                self.selectionRect = self.bounds
                self.refreshPrepBar()
                self.needsDisplay = true
            },
            onStartRecording: { [weak self] in
                self?.confirmStartRecording()
            },
            onCancel: { [weak self] in
                self?.onCancel()
            }
        )

        if let host = prepBarHost {
            host.rootView = view
        } else {
            let host = NSHostingView(rootView: view)
            addSubview(host)
            prepBarHost = host
        }

        if let host = prepBarHost {
            let size = host.fittingSize
            let margin: CGFloat = 12
            var x = sel.midX - size.width / 2
            x = max(margin, min(x, bounds.width - size.width - margin))

            var y = sel.maxY + 10
            if y + size.height + margin > bounds.height {
                let above = sel.minY - size.height - 10
                y = above >= margin ? above : (bounds.height - size.height - 20)
            }
            host.frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        }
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
            if let host = prepBarHost, host.frame.contains(pt) {
                NSCursor.arrow.set()
            } else if hitTestHandle(at: pt, in: sel) != nil {
                NSCursor.crosshair.set()
            } else if sel.contains(pt) {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if let host = prepBarHost, host.frame.contains(pt) {
            return
        }

        guard let sel = selectionRect else {
            onActivateDisplay(displayID)
            dragMode = .pendingClickOrDrag(start: pt, hoveredWindow: hoveredWindow)
            return
        }

        if let handle = hitTestHandle(at: pt, in: sel) {
            selectedWindowID = nil
            prepBarHost?.isHidden = true
            dragMode = .resizing(handle: handle, initialRect: sel)
            return
        }

        if sel.contains(pt) {
            selectedWindowID = nil
            prepBarHost?.isHidden = true
            dragMode = .moving(start: pt, initialRect: sel)
            return
        }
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
            prepBarHost?.isHidden = false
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
            if let sel = selectionRect, sel.width < 16 || sel.height < 16 {
                selectionRect = nil
            }
        default:
            break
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
