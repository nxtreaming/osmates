import AppKit
import OSMatesDomain
import SwiftUI

// Plain text, never a terminal: the cast is the guest's (ADR-0107 point 12).
struct OutputTextView: NSViewRepresentable {
    let text: AsciicastText

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.usesFindBar = true
        view.isAutomaticLinkDetectionEnabled = false
        view.textContainerInset = NSSize(width: 6, height: 6)
        view.setAccessibilityLabel(String(localized: "Output", bundle: .module))
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        let font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let shown = NSMutableAttributedString()
        for line in text.lines {
            switch line {
            case .text(let words):
                shown.append(
                    NSAttributedString(
                        string: words + "\n", attributes: [.font: font, .foregroundColor: NSColor.textColor]))
            case .marker(let words):
                shown.append(
                    NSAttributedString(
                        string: words + "\n",
                        attributes: [.font: font.withTraits(.italic), .foregroundColor: NSColor.secondaryLabelColor]))
            }
        }
        view.textStorage?.setAttributedString(shown)
    }
}

extension NSFont {
    fileprivate func withTraits(_ traits: NSFontDescriptor.SymbolicTraits) -> NSFont {
        NSFont(descriptor: fontDescriptor.withSymbolicTraits(traits), size: pointSize) ?? self
    }
}
