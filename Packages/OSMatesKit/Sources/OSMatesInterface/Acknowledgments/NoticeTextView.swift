import AppKit
import OSMatesSBOM
import SwiftUI

// Never touches the layout manager, which would drop TextKit 2's viewport layout of a 1.4 MB notice (ADR-0087).
struct NoticeTextView: NSViewRepresentable {
    let key: String
    let notices: [Acknowledgments.Notice]

    final class Coordinator {
        var key: String?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false
        if let textView = scrollView.documentView as? NSTextView {
            textView.isEditable = false
            textView.isSelectable = true
            textView.drawsBackground = false
            // Its text starts where the form's rows above it do.
            textView.textContainerInset = NSSize(width: 20, height: 12)
            textView.setAccessibilityIdentifier("notice")
            textView.setAccessibilityLabel(String(localized: "Notice", bundle: .module))
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard context.coordinator.key != key, let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.key = key
        textView.textStorage?.setAttributedString(Self.text(of: notices))
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    static func text(of notices: [Acknowledgments.Notice]) -> NSAttributedString {
        let size = NSFont.smallSystemFontSize
        let body: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: size, weight: .regular), .foregroundColor: NSColor.textColor,
        ]
        let heading: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: size, weight: .bold), .foregroundColor: NSColor.textColor,
        ]
        let text = NSMutableAttributedString()
        for (index, notice) in notices.enumerated() {
            if index > 0 {
                text.append(NSAttributedString(string: "\n\n", attributes: body))
            }
            text.append(NSAttributedString(string: notice.name + "\n\n", attributes: heading))
            text.append(NSAttributedString(string: notice.text, attributes: body))
        }
        return text
    }
}
