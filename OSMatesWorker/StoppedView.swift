import AppKit

// The window's content once its machine has stopped and the window stays: why, and Start (ADR-0048).
final class StoppedView: NSView {
    private let start: () -> Void
    private let startButton: NSButton
    private let progress = NSProgressIndicator()
    private let message: NSTextField

    init(icon: NSImage, title: String, detail: String?, startTitle: String, start: @escaping () -> Void) {
        self.start = start
        startButton = NSButton(title: startTitle, target: nil, action: nil)
        message = NSTextField(wrappingLabelWithString: detail ?? "")
        super.init(frame: .zero)
        startButton.target = self
        startButton.action = #selector(startClicked)
        startButton.bezelStyle = .push
        startButton.controlSize = .large
        startButton.keyEquivalent = "\r"
        startButton.setAccessibilityIdentifier("stopped.start")

        let image = NSImageView(image: icon)
        image.imageScaling = .scaleProportionallyUpOrDown
        image.widthAnchor.constraint(equalToConstant: 96).isActive = true
        image.heightAnchor.constraint(equalToConstant: 96).isActive = true
        image.setAccessibilityElement(false)
        let heading = NSTextField(labelWithString: title)
        heading.font = .preferredFont(forTextStyle: .title2)
        heading.alignment = .center
        message.alignment = .center
        message.textColor = .secondaryLabelColor
        message.isHidden = detail == nil
        message.preferredMaxLayoutWidth = 420
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false

        let stack = NSStackView(views: [image, heading, message, startButton, progress])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.setCustomSpacing(20, after: message)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 20),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    // While a start from here waits for the machine to run in a new worker.
    var isStarting = false {
        didSet {
            startButton.isEnabled = !isStarting
            if isStarting {
                progress.startAnimation(nil)
            } else {
                progress.stopAnimation(nil)
            }
        }
    }

    @objc private func startClicked() {
        start()
    }
}
