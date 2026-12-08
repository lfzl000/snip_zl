import AppKit

/// Full-screen borderless overlay panel that covers Menu Bar, Notch, Dock, and Full-Screen Spaces with 0px shift.
@MainActor
final class CaptureOverlayPanel: NSPanel {
    init(screen: NSScreen) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        self.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)) + 1)
        self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        self.isOpaque = true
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

    /// Prevent macOS from pushing our borderless overlay down below the menu bar or notch.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}
