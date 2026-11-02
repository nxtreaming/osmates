import AppKit
import OSMatesDomain
import OSMatesPresentation
import OSMatesXPC

// Export Disk…: a save panel with the format and, for a machine whose import brought other disks, which disk. The app
// opens the file without truncating it; osmatesd checks it, empties it and writes the disk (ADR-0147 point 8).
@MainActor
enum ExportDiskPanel {
    static func run(for item: LibraryEntry, in model: LibraryModel) {
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Disk")
        panel.prompt = String(localized: "Export")
        panel.nameFieldStringValue = "\(item.name).img"
        let format = NSPopUpButton()
        format.addItems(withTitles: [String(localized: "RAW"), String(localized: "qcow2")])
        format.setAccessibilityIdentifier("library.export.format")
        let extensions = FormatExtension(panel: panel)
        format.target = extensions
        format.action = #selector(FormatExtension.formatChanged(_:))
        let disk = NSPopUpButton()
        disk.addItems(withTitles: (1...item.diskCount).map { String(localized: "Disk \($0)") })
        disk.setAccessibilityIdentifier("library.export.disk")
        var rows = [[NSTextField(labelWithString: String(localized: "Format:")), format]]
        if item.diskCount > 1 {
            rows.append([NSTextField(labelWithString: String(localized: "Disk:")), disk])
        }
        let grid = NSGridView(views: rows)
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        let accessory = NSView()
        grid.translatesAutoresizingMaskIntoConstraints = false
        accessory.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: accessory.topAnchor, constant: 12),
            grid.bottomAnchor.constraint(equalTo: accessory.bottomAnchor, constant: -12),
            grid.centerXAnchor.constraint(equalTo: accessory.centerXAnchor),
        ])
        panel.accessoryView = accessory
        let answer = panel.runModal()
        withExtendedLifetime(extensions) {}
        guard answer == .OK, let url = panel.url else { return }
        let chosen: DiskExportFormat = format.indexOfSelectedItem == 1 ? .qcow2 : .raw
        do {
            // The panel asked before a file is replaced.
            let opened = try HandedFiles.create(url, replacing: true)
            Task {
                let written = await model.exportDisk(
                    item, as: chosen, disk: disk.indexOfSelectedItem + 1, into: opened.file)
                if !written, opened.created {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        } catch {
            model.report(.export, machine: item.name, error: error)
        }
    }
}

@MainActor
private final class FormatExtension: NSObject {
    private let panel: NSSavePanel

    init(panel: NSSavePanel) {
        self.panel = panel
    }

    @objc func formatChanged(_ sender: NSPopUpButton) {
        let name = panel.nameFieldStringValue as NSString
        let base = ["img", "qcow2"].contains(name.pathExtension) ? name.deletingPathExtension : name as String
        panel.nameFieldStringValue = base + (sender.indexOfSelectedItem == 1 ? ".qcow2" : ".img")
    }
}
