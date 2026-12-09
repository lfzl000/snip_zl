import AppKit

/// Scrolls the captured pixels independently of the shared screenshot toolbar.
@MainActor
final class ScrollCaptureEditingView: NSView {
    private let editor: CaptureOverlayView
    private let scrollView = NSScrollView()
    private let topInset: CGFloat

    override var isFlipped: Bool { true }

    init(editor: CaptureOverlayView, screen: NSScreen) {
        self.editor = editor
        self.topInset = max(24, screen.safeAreaInsets.top + 10)
        super.init(frame: CGRect(origin: .zero, size: screen.frame.size))
        autoresizingMask = [.width, .height]
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.12, alpha: 1).cgColor

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.documentView = editor
        addSubview(scrollView)
        editor.attachToolbar(to: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        let availableHeight = max(1, bounds.height - topInset - 100)
        let width = min(editor.bounds.width, bounds.width - 32)
        let height = min(editor.bounds.height, availableHeight)
        scrollView.frame = CGRect(x: bounds.midX - width / 2,
                                  y: topInset + (availableHeight - height) / 2,
                                  width: width, height: height)
        editor.layoutResultToolbar()
    }
}
