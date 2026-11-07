import AppKit
import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// The grant editor as a machine's Settings presents it, with the machine fixed; Permissions presents its own
// (ADR-0107 point 4). `.form` is a fixed 470 x 400 sheet, so it takes its own size (probe P5).
struct GrantEditorSheet: View {
    let model: PermissionsModel
    let fixedTarget: Bool
    let editor: GrantEditor
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        GrantEditorView(
            model: model, editor: editor, fixedTarget: fixedTarget, chooseFolder: FolderPanel.choose,
            done: { dismiss() }
        )
        .presentationSizing(.fitted)
    }
}

// A sheet's item: the editor as it opened.
struct EditorItem: Identifiable {
    let id = UUID()
    let editor: GrantEditor
}

// Add Folder…'s panel, a window of its own over the sheet.
@MainActor
enum FolderPanel {
    static func choose() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }
}
