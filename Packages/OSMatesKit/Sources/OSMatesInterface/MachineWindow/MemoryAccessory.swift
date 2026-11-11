import AppKit
import OSMatesDomain
import OSMatesPresentation

// Under the toolbar while a macOS guest can use less than half of the machine's memory, as its agent says, with Show
// Snapshots, where the revert is (ADR-0177). The sentence wraps rather than truncates; fullScreenMinHeight keeps it in
// full screen.
@MainActor
public final class MemoryAccessory: NSTitlebarAccessoryViewController {
    private let row = NSStackView()
    private let symbol = NSImageView()
    private let sentence = NSTextField(wrappingLabelWithString: "")
    private let snapshots = NSButton()
    public private(set) var shortfall: MacOSMemoryShortfall?

    // One line beside a default-size button, the height AppKit gives a bottom accessory.
    private static let height: CGFloat = 36

    public init(target: AnyObject) {
        super.init(nibName: nil, bundle: nil)
        layoutAttribute = .bottom
        automaticallyAdjustsSize = false
        symbol.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        symbol.symbolConfiguration = .preferringMulticolor()
        symbol.setAccessibilityElement(false)
        sentence.maximumNumberOfLines = 0
        sentence.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        snapshots.title = MachineAction.showSnapshots.title
        snapshots.bezelStyle = .push
        snapshots.target = target
        snapshots.action = #selector(MachineWindowActions.showSnapshots(_:))
        snapshots.setContentCompressionResistancePriority(.required, for: .horizontal)
        snapshots.setAccessibilityIdentifier("memory.snapshots")
        row.setViews([symbol, sentence, snapshots], in: .leading)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        row.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        row.setClippingResistancePriority(.defaultLow, for: .horizontal)
        row.frame = NSRect(x: 0, y: 0, width: 600, height: Self.height)
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.group)
        row.setAccessibilityIdentifier("memory.accessory")
        view = row
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        nil
    }

    public func show(_ shortfall: MacOSMemoryShortfall) {
        self.shortfall = shortfall
        sentence.stringValue = MachineWindowWords.memoryShort(shortfall)
        row.setAccessibilityLabel(sentence.stringValue)
        view.needsLayout = true
    }

    // The sentence takes the width the symbol and the button leave, in as many lines as it needs.
    public override func viewDidLayout() {
        super.viewDidLayout()
        let others = symbol.fittingSize.width + snapshots.fittingSize.width + row.spacing * 2
        let width = max(40, (row.bounds.width - row.edgeInsets.left - row.edgeInsets.right - others).rounded(.down))
        if abs(sentence.preferredMaxLayoutWidth - width) >= 1 {
            sentence.preferredMaxLayoutWidth = width
            row.needsLayout = true
        }
        let height = max(Self.height, row.fittingSize.height.rounded(.up))
        if abs(row.frame.height - height) >= 1 {
            row.setFrameSize(NSSize(width: row.frame.width, height: height))
        }
        fullScreenMinHeight = height
    }
}
