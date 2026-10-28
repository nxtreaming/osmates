import AppKit
import OSMatesDomain

// fullScreenMinHeight keeps it visible in full screen (ADR-0077 point 12).
@MainActor
final class ControlAccessory: NSTitlebarAccessoryViewController {
    static let height: CGFloat = 32

    private let symbol = NSImageView()
    private let headline = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let recorded = NSStackView()
    private let take = NSButton()
    private let resume = NSButton()
    private let end = NSButton()
    private let undo = NSButton()

    init(target: AnyObject) {
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .bottom
        fullScreenMinHeight = Self.height
        headline.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        headline.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        detail.stringValue = MachineText.controlSleep
        let buttons: [(NSButton, String, Selector, String)] = [
            (
                take, String(localized: "Take Control"), #selector(MachineWindowController.takeControl(_:)),
                "control.take"
            ),
            (
                resume, String(localized: "Resume Agent"), #selector(MachineWindowController.resumeAgent(_:)),
                "control.resume"
            ),
            (
                end, String(localized: "End Agent Session"), #selector(MachineWindowController.endAgentSession(_:)),
                "control.end"
            ),
            (
                undo, String(localized: "Undo Agent Session…"),
                #selector(MachineWindowController.undoAgentSession(_:)), "control.undo"
            ),
        ]
        for (button, label, action, identifier) in buttons {
            button.title = label
            button.bezelStyle = .push
            button.controlSize = .small
            button.target = target
            button.action = action
            button.setAccessibilityIdentifier(identifier)
        }
        let recordedSymbol = NSImageView(
            image: NSImage(systemSymbolName: "record.circle", accessibilityDescription: nil) ?? NSImage())
        let recordedLabel = NSTextField(labelWithString: String(localized: "Recorded"))
        recordedLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        recordedLabel.textColor = .secondaryLabelColor
        recorded.setViews([recordedSymbol, recordedLabel], in: .leading)
        recorded.orientation = .horizontal
        recorded.spacing = 4
        recorded.setAccessibilityElement(true)
        recorded.setAccessibilityRole(.staticText)
        recorded.setAccessibilityLabel(String(localized: "This agent session is recorded"))
        recorded.setAccessibilityIdentifier("control.recorded")
        recorded.isHidden = true
        let texts = NSStackView(views: [headline, detail])
        texts.orientation = .horizontal
        texts.spacing = 8
        texts.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        headline.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.fittingSizeCompression, for: .horizontal)
        let row = NSStackView(views: [symbol, texts, recorded, NSView(), take, resume, end, undo])
        row.orientation = .horizontal
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        row.setAccessibilityIdentifier("control.accessory")
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.group)
        row.frame = NSRect(x: 0, y: 0, width: 600, height: Self.height)
        row.heightAnchor.constraint(equalToConstant: Self.height).isActive = true
        view = row
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    func show(_ state: ControlState) {
        let paused = state.isPaused
        symbol.image = NSImage(
            systemSymbolName: paused ? "pause.circle" : "cursorarrow.rays",
            accessibilityDescription: nil)
        headline.stringValue = MachineText.control(state)
        view.setAccessibilityLabel(headline.stringValue)
        view.setAccessibilityHelp(MachineText.controlSleep)
        take.isHidden = paused
        resume.isHidden = !paused
        end.isHidden = !paused
        undo.isHidden = !paused || !state.canUndo
        recorded.isHidden = !state.recorded
    }
}
