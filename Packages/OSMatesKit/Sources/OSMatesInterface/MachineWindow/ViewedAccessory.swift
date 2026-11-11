import AppKit

// Under the toolbar while a paired Mac or a browser views the machine, in the system's text and symbol (ADR-0174). One
// line, which the window's width may cut short; the full text is the row's label and help.
@MainActor
public final class ViewedAccessory: NSTitlebarAccessoryViewController {
    private let row = NSStackView()
    private let symbol = NSImageView()
    private let label = NSTextField(labelWithString: "")
    public private(set) var viewers: [String] = []

    public override init(nibName: NSNib.Name?, bundle: Bundle?) {
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .bottom
        symbol.image = NSImage(systemSymbolName: ViewedWords.symbolName, accessibilityDescription: nil)
        symbol.setAccessibilityElement(false)
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        row.setViews([symbol, label], in: .leading)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 4, left: 12, bottom: 4, right: 12)
        row.setClippingResistancePriority(.defaultLow, for: .horizontal)
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.staticText)
        row.setAccessibilityIdentifier("viewed.accessory")
        row.toolTip = ViewedWords.help
        row.frame = NSRect(x: 0, y: 0, width: 600, height: row.fittingSize.height.rounded(.up))
        view = row
    }

    public convenience init() {
        self.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    public func show(_ viewers: [String]) {
        self.viewers = viewers
        let text = ViewedWords.viewed(by: viewers) ?? ""
        label.stringValue = text
        row.setAccessibilityLabel(text)
        row.setAccessibilityHelp(ViewedWords.help)
        let height = row.fittingSize.height.rounded(.up)
        if abs(row.frame.height - height) >= 1 {
            row.setFrameSize(NSSize(width: row.frame.width, height: height))
        }
        fullScreenMinHeight = height
    }
}
