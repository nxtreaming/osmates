import AppKit
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesXPC
import SwiftUI

// Export Disk…: the save panel with the format and, for a machine whose import brought other disks, which disk. The app
// opens the file without truncating it; osmatesd checks it, empties it and writes the disk, and the Overview's Storage
// shows its progress (ADR-0147 point 8).
@MainActor
enum ExportDiskPanel {
    static func run(for entry: LibraryEntry, in model: LibraryModel) {
        let panel = NSSavePanel()
        panel.title = String(localized: "Export Disk")
        panel.prompt = String(localized: "Export")
        panel.canCreateDirectories = true
        var choice = DiskExportChoice(diskCount: entry.diskCount)
        panel.nameFieldStringValue = choice.suggestedName(for: entry.name)
        let options = NSHostingView(
            rootView: ExportDiskOptions(choice) { [weak panel] changed in
                choice = changed
                guard let panel else { return }
                panel.nameFieldStringValue = changed.renamed(panel.nameFieldStringValue)
            })
        options.sizingOptions = [.intrinsicContentSize]
        options.frame = NSRect(origin: .zero, size: options.fittingSize)
        panel.accessoryView = options
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let chosen = choice
        do {
            // The panel asked before a file is replaced.
            let opened = try HandedFiles.create(url, replacing: true)
            Task {
                let written = await model.exportDisk(entry, as: chosen.format, disk: chosen.disk, into: opened.file)
                if !written, opened.created {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        } catch {
            model.report(.export, machine: entry.name, error: error)
        }
    }
}
