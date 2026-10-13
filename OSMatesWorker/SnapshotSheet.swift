import AppKit

// Without memory, a machine the person paused gets a crash-consistent snapshot, which the sheet says (ADR-0048).
@MainActor
final class SnapshotSheet: NSObject {
    typealias Take = (_ name: String?, _ includingMemory: Bool) async throws -> Void

    private let sheet: NSWindow
    private let name = NSTextField()
    private let memory: NSButton
    private let note = NSTextField(wrappingLabelWithString: "")
    private let progress = NSProgressIndicator()
    private let takeButton: NSButton
    private let cancelButton: NSButton
    private let isPaused: Bool
    private let take: Take
    private var done: ((Error?) -> Void)?

    init(machine: String, savesMemory: Bool, isPaused: Bool, take: @escaping Take) {
        self.isPaused = isPaused
        self.take = take
        sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        memory = NSButton(checkboxWithTitle: String(localized: "Include memory"), target: nil, action: nil)
        takeButton = NSButton(title: String(localized: "Take Snapshot"), target: nil, action: nil)
        cancelButton = NSButton(title: String(localized: "Cancel"), target: nil, action: nil)
        super.init()
        let title = NSTextField(labelWithString: String(localized: "Take a snapshot of \(machine)"))
        title.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        let nameLabel = NSTextField(labelWithString: String(localized: "Name:"))
        name.placeholderString = String(localized: "Date and time")
        name.setAccessibilityIdentifier("snapshot.name")
        name.widthAnchor.constraint(equalToConstant: 260).isActive = true
        memory.state = savesMemory ? .on : .off
        memory.isEnabled = savesMemory
        memory.target = self
        memory.action = #selector(memoryChanged)
        memory.setAccessibilityIdentifier("snapshot.memory")
        if !savesMemory {
            memory.toolTip = String(localized: "This machine’s engine saves its disks only.")
        }
        note.textColor = .secondaryLabelColor
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.preferredMaxLayoutWidth = 260
        progress.style = .spinning
        progress.controlSize = .small
        progress.isDisplayedWhenStopped = false
        takeButton.keyEquivalent = "\r"
        takeButton.target = self
        takeButton.action = #selector(takeClicked)
        takeButton.setAccessibilityIdentifier("snapshot.take")
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)

        // A form's labels right-aligned beside their controls, and the buttons at the bottom right.
        let form = NSGridView(views: [
            [nameLabel, name], [NSGridCell.emptyContentView, memory], [NSGridCell.emptyContentView, note],
        ])
        form.column(at: 0).xPlacement = .trailing
        form.rowAlignment = .firstBaseline
        form.columnSpacing = 8
        form.rowSpacing = 10
        let buttons = NSStackView(views: [progress, cancelButton, takeButton])
        buttons.spacing = 12
        let content = NSView()
        for view in [title, form, buttons] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            title.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            title.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            title.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -20),
            form.topAnchor.constraint(equalTo: title.bottomAnchor, constant: 16),
            form.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            form.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            buttons.topAnchor.constraint(equalTo: form.bottomAnchor, constant: 20),
            buttons.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: 20),
            buttons.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
        ])
        sheet.contentView = content
        sheet.initialFirstResponder = name
        updateNote()
    }

    // `done` gets nil once the snapshot is taken, the error otherwise; a cancel calls nothing.
    func begin(on window: NSWindow, done: @escaping (Error?) -> Void) {
        self.done = done
        window.beginSheet(sheet)
    }

    @objc private func memoryChanged() {
        updateNote()
    }

    private func updateNote() {
        let includesMemory = memory.state == .on
        note.stringValue =
            switch (includesMemory, isPaused) {
            case (true, _):
                String(localized: "The machine continues from this moment when you revert to it.")
            case (false, true):
                String(
                    localized: "The guest is paused and cannot write what it holds: the disks are as after a power cut."
                )
            case (false, false):
                String(localized: "The guest writes what it holds to its disks first; reverting starts it again.")
            }
        if let content = sheet.contentView {
            sheet.setContentSize(content.fittingSize)
        }
    }

    @objc private func takeClicked() {
        let snapshotName = name.stringValue.trimmingCharacters(in: .whitespaces)
        let includesMemory = memory.state == .on
        takeButton.isEnabled = false
        cancelButton.isEnabled = false
        name.isEnabled = false
        memory.isEnabled = false
        progress.startAnimation(nil)
        Task {
            do {
                try await take(snapshotName.isEmpty ? nil : snapshotName, includesMemory)
                finish(nil)
            } catch {
                finish(error)
            }
        }
    }

    @objc private func cancelClicked() {
        close()
    }

    private func finish(_ error: Error?) {
        close()
        done?(error)
    }

    private func close() {
        progress.stopAnimation(nil)
        sheet.sheetParent?.endSheet(sheet)
    }
}
