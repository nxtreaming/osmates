import AppKit

// Child windows, which the window's ScreenCaptureKit capture leaves out of agents' screenshots (ADR-0048).
@MainActor
private func overlayWindow(above parent: NSWindow, ignoresMouse: Bool) -> NSWindow {
    let window = NSWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    window.ignoresMouseEvents = ignoresMouse
    window.isReleasedWhenClosed = false
    window.collectionBehavior = [.fullScreenAuxiliary, .transient]
    return window
}

// "Press ⌃⌥ to release the keyboard", or the pointer and keyboard while Capture Pointer holds it (ADR-0113), with what
// system shortcuts stay with the Mac below it, near the top of the display for a moment, and read out by VoiceOver; for
// a window opened in the background, how to type in it (ADR-0074).
@MainActor
final class CaptureNotice {
    private weak var parent: NSWindow?
    private var window: NSWindow?
    private var fade: Task<Void, Never>?

    static let shown = Duration.milliseconds(2500)

    init(parent: NSWindow) {
        self.parent = parent
    }

    func show(over area: NSRect, releasesWithChord: Bool, staysWithMac: String?, holdsPointer: Bool = false) {
        let text =
            switch (releasesWithChord, holdsPointer) {
            case (true, false): String(localized: "Press ⌃⌥ to release the keyboard")
            case (false, false): String(localized: "Choose Machine > Release Keyboard to release the keyboard")
            case (true, true):
                String(localized: "Keep the mouse still and press ⌃⌥ to release the pointer and keyboard")
            case (false, true): String(localized: "Choose Machine > Release Pointer to release the pointer")
            }
        show(text, detail: staysWithMac, over: area)
    }

    func showUnattended(over area: NSRect, machine: String) {
        show(String(localized: "Click in the window to type in “\(machine)”."), detail: nil, over: area)
    }

    // One line of the window's own, such as how to take control of a machine an agent drives (ADR-0085).
    func show(_ text: String, over area: NSRect) {
        show(text, detail: nil, over: area)
    }

    private func show(_ text: String, detail: String?, over area: NSRect) {
        guard let parent else { return }
        let window = self.window ?? overlayWindow(above: parent, ignoresMouse: true)
        self.window = window
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: NSFont.systemFontSize + 2, weight: .medium)
        label.textColor = .labelColor
        let lines = NSStackView(views: [label])
        lines.orientation = .vertical
        lines.spacing = 4
        if let detail {
            let label = NSTextField(labelWithString: detail)
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            label.textColor = .secondaryLabelColor
            lines.addArrangedSubview(label)
        }
        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.blendingMode = .behindWindow
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        lines.translatesAutoresizingMaskIntoConstraints = false
        background.addSubview(lines)
        NSLayoutConstraint.activate([
            lines.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 20),
            lines.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -20),
            lines.topAnchor.constraint(equalTo: background.topAnchor, constant: 12),
            lines.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -12),
        ])
        window.contentView = background
        let size = background.fittingSize
        window.setFrame(
            NSRect(
                x: area.midX - size.width / 2, y: area.maxY - size.height - 24, width: size.width, height: size.height),
            display: false)
        window.alphaValue = 1
        if window.parent == nil {
            parent.addChildWindow(window, ordered: .above)
        }
        window.orderFront(nil)
        NSAccessibility.post(
            element: parent, notification: .announcementRequested,
            userInfo: [
                .announcement: [text, detail].compactMap(\.self).joined(separator: ". "),
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
        fade?.cancel()
        fade = Task { [weak self] in
            try? await Task.sleep(for: Self.shown)
            guard !Task.isCancelled, let window = self?.window else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                window.animator().alphaValue = 0
            } completionHandler: {
                MainActor.assumeIsolated {
                    if self?.window?.alphaValue == 0 { self?.hide() }
                }
            }
        }
    }

    func hide() {
        fade?.cancel()
        guard let window else { return }
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
    }
}

// A paused machine's display, dimmed, with why, and Resume when the person paused it or the Mac's sleep holds it
// (ADR-0109). The overlay cannot become key, so Resume takes clicks only and draws as no default button.
@MainActor
final class PausedOverlay {
    private weak var parent: NSWindow?
    private var window: NSWindow?
    private let resume: () -> Void

    init(parent: NSWindow, resume: @escaping () -> Void) {
        self.parent = parent
        self.resume = resume
    }

    func show(over area: NSRect, title: String, detail: String?, canResume: Bool) {
        guard let parent else { return }
        let window = self.window ?? overlayWindow(above: parent, ignoresMouse: false)
        self.window = window
        // White text on the dimmed display, so the button is drawn for a dark background in either appearance.
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = content(title: title, detail: detail, canResume: canResume)
        place(over: area)
        if window.parent == nil {
            parent.addChildWindow(window, ordered: .above)
        }
        window.orderFront(nil)
    }

    func place(over area: NSRect) {
        window?.setFrame(area, display: true)
    }

    func hide() {
        guard let window else { return }
        window.parent?.removeChildWindow(window)
        window.orderOut(nil)
    }

    private func content(title: String, detail: String?, canResume: Bool) -> NSView {
        let dim = NSView()
        dim.wantsLayer = true
        dim.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        let symbol = NSImageView(
            image: NSImage(systemSymbolName: "pause.circle", accessibilityDescription: nil) ?? NSImage())
        symbol.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 56, weight: .light)
        symbol.contentTintColor = .white
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.systemFontSize + 4, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        var views: [NSView] = [symbol, label]
        if let detail {
            let explanation = NSTextField(wrappingLabelWithString: detail)
            explanation.textColor = .white.withAlphaComponent(0.85)
            explanation.alignment = .center
            explanation.preferredMaxLayoutWidth = 360
            views.append(explanation)
        }
        if canResume {
            let button = NSButton(title: String(localized: "Resume"), target: self, action: #selector(resumeClicked))
            button.bezelStyle = .push
            button.controlSize = .large
            button.setAccessibilityIdentifier("paused.resume")
            views.append(button)
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        dim.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: dim.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: dim.centerYAnchor),
        ])
        dim.setAccessibilityElement(true)
        dim.setAccessibilityRole(.group)
        dim.setAccessibilityLabel(detail.map { "\(title). \($0)" } ?? title)
        return dim
    }

    @objc private func resumeClicked() {
        resume()
    }
}
