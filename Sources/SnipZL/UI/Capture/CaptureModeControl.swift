import AppKit

/// The screenshot underneath can be any color, so each option has an explicit text and background color.
@MainActor
final class CaptureModeControl: NSView {
    private let screenshotButton = NSButton()
    private let scrollButton = NSButton()
    private let onSelect: (Bool) -> Void

    init(isScrolling: Bool, onSelect: @escaping (Bool) -> Void) {
        self.onSelect = onSelect
        let buttonSize = CGSize(width: 108, height: 34)
        let padding: CGFloat = 4
        let spacing: CGFloat = 4
        super.init(frame: CGRect(
            x: 0, y: 0,
            width: 2 * (buttonSize.width + padding) + spacing,
            height: buttonSize.height + 2 * padding
        ))
        wantsLayer = true
        layer?.backgroundColor = NSColor(srgbRed: 0.12, green: 0.14, blue: 0.17, alpha: 1).cgColor
        layer?.borderColor = NSColor(srgbRed: 0.49, green: 0.53, blue: 0.60, alpha: 1).cgColor
        layer?.borderWidth = 1
        layer?.cornerRadius = 12

        configure(screenshotButton, title: "普通截图", action: #selector(selectScreenshot))
        configure(scrollButton, title: "滚动截图", action: #selector(selectScroll))
        screenshotButton.frame = CGRect(origin: CGPoint(x: padding, y: padding), size: buttonSize)
        scrollButton.frame = screenshotButton.frame.offsetBy(dx: buttonSize.width + spacing, dy: 0)
        setScrollMode(isScrolling)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configure(_ button: NSButton, title: String, action: Selector) {
        button.setButtonType(.pushOnPushOff)
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 8
        button.target = self
        button.action = action
        button.attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold),
            .foregroundColor: NSColor.white
        ])
        button.attributedAlternateTitle = button.attributedTitle
        button.setAccessibilityLabel(title)
        addSubview(button)
    }

    func setScrollMode(_ isScrolling: Bool) {
        screenshotButton.state = isScrolling ? .off : .on
        scrollButton.state = isScrolling ? .on : .off
        let selected = NSColor(srgbRed: 0.14, green: 0.34, blue: 0.76, alpha: 1).cgColor
        screenshotButton.layer?.backgroundColor = isScrolling ? nil : selected
        scrollButton.layer?.backgroundColor = isScrolling ? selected : nil
    }

    @objc private func selectScreenshot() { onSelect(false) }
    @objc private func selectScroll() { onSelect(true) }
}
