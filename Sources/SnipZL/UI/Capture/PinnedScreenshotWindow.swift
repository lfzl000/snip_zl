import AppKit
import SnipZLCore

@MainActor
private final class PinnedResizeHandle: NSView {
    private var dragStart: (point: CGPoint, frame: CGRect)?

    override var mouseDownCanMoveWindow: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .frameResize(position: .bottomRight, directions: .all))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.secondaryLabelColor.setStroke()
        let marks = NSBezierPath()
        marks.lineWidth = 1.4
        marks.lineCapStyle = .round
        for length in [5.0, 10.0] {
            marks.move(to: CGPoint(x: bounds.maxX - 4 - length, y: 4))
            marks.line(to: CGPoint(x: bounds.maxX - 4, y: 4 + length))
        }
        marks.stroke()
    }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        dragStart = (window.convertPoint(toScreen: event.locationInWindow), window.frame)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let window, let dragStart else { return }
        let point = window.convertPoint(toScreen: event.locationInWindow)
        let minimum = window.frameRect(forContentRect: CGRect(origin: .zero, size: window.contentMinSize)).size
        let width = max(minimum.width, dragStart.frame.width + point.x - dragStart.point.x)
        let height = max(minimum.height, dragStart.frame.height + dragStart.point.y - point.y)
        let frame = CGRect(x: dragStart.frame.minX, y: dragStart.frame.maxY - height, width: width, height: height)
        window.setFrame(frame, display: true)
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
    }
}

@MainActor
final class PinnedScreenshotWindow: NSWindowController, NSWindowDelegate {
    private static var openWindows: [Int: PinnedScreenshotWindow] = [:]
    private static let controlsHeight: CGFloat = 42

    private let image: CGImage
    private let settings: AppSettings
    private let type: String

    static func show(_ image: CGImage, on screen: NSScreen?, settings: AppSettings, type: String) {
        let screen = screen ?? NSScreen.main
        let usable = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 900, height: 600)
        let backingScale = screen?.backingScaleFactor ?? 1
        let maxWidth = min(420, usable.width * 0.75)
        let maxHeight = min(280, max(38, usable.height * 0.75 - controlsHeight))
        let scale = min(1 / backingScale, maxWidth / CGFloat(image.width), maxHeight / CGFloat(image.height))
        let imageSize = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        let size = CGSize(width: max(imageSize.width, 168), height: imageSize.height + controlsHeight)
        let panel = NSPanel(
            contentRect: CGRect(x: usable.midX - size.width / 2, y: usable.midY - size.height / 2,
                                width: size.width, height: size.height),
            styleMask: [.titled, .closable, .resizable, .utilityWindow],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.title = "截图贴图"
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentMinSize = CGSize(width: 168, height: controlsHeight + min(38, imageSize.height))

        let controller = PinnedScreenshotWindow(panel: panel, image: image, settings: settings, type: type)
        panel.delegate = controller
        openWindows[panel.windowNumber] = controller
        panel.orderFrontRegardless()
    }

    private init(panel: NSPanel, image: CGImage, settings: AppSettings, type: String) {
        self.image = image
        self.settings = settings
        self.type = type
        super.init(window: panel)
        panel.contentView = makeContentView()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func makeContentView() -> NSView {
        let content = NSView()
        let imageView = NSImageView()
        imageView.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            imageView.setContentHuggingPriority(.defaultLow, for: axis)
            imageView.setContentCompressionResistancePriority(.defaultLow, for: axis)
        }

        let copy = NSButton(title: "复制", target: self, action: #selector(copyImage(_:)))
        copy.keyEquivalent = "c"
        copy.keyEquivalentModifierMask = .command

        let save = NSButton(title: "保存", target: self, action: #selector(saveImage(_:)))
        save.keyEquivalent = "s"
        save.keyEquivalentModifierMask = .command
        save.toolTip = "保存到设置中的截图目录"

        let menu = NSMenu()
        menu.addItem(withTitle: copy.title, action: copy.action, keyEquivalent: "").target = self
        menu.addItem(withTitle: save.title, action: save.action, keyEquivalent: "").target = self
        imageView.menu = menu

        let controls = NSStackView(views: [copy, save])
        controls.spacing = 8
        controls.translatesAutoresizingMaskIntoConstraints = false
        let resizeHandle = PinnedResizeHandle()
        resizeHandle.toolTip = "拖动调整贴图大小"
        resizeHandle.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(imageView)
        content.addSubview(controls)
        content.addSubview(resizeHandle)

        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: content.topAnchor),
            imageView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            imageView.bottomAnchor.constraint(equalTo: controls.topAnchor),
            controls.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            controls.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            controls.heightAnchor.constraint(equalToConstant: Self.controlsHeight),
            resizeHandle.widthAnchor.constraint(equalToConstant: 22),
            resizeHandle.heightAnchor.constraint(equalToConstant: 22),
            resizeHandle.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            resizeHandle.bottomAnchor.constraint(equalTo: content.bottomAnchor)
        ])
        return content
    }

    @objc private func copyImage(_ sender: Any?) {
        ScreenshotExport.copy(image, settings: settings)
    }

    @objc private func saveImage(_ sender: Any?) {
        ScreenshotExport.save(image, settings: settings, type: type, showSavePanel: false)
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel else { return }
        Self.openWindows.removeValue(forKey: panel.windowNumber)
    }
}
