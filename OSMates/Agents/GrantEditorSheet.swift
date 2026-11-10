import AppKit
import OSMatesInterface
import OSMatesPresentation
import SwiftUI

// The grant editor as a machine's Settings presents it, with the machine fixed; Permissions presents its own
// (ADR-0107 point 4). `.form` is a fixed 470 x 400 sheet, so it takes its own size.
struct GrantEditorSheet: View {
    let model: PermissionsModel
    let fixedTarget: Bool
    let editor: GrantEditor
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        GrantEditorView(
            model: model, editor: editor, fixedTarget: fixedTarget, chooseFolder: FolderPanel.choose,
            chooseProgram: ProgramPanel.choose, done: { dismiss() }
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

// Choose Program…'s panel: an app's own executable for an app, any other file as it is; osmatesd reads the signature
// of what the path names now (ADR-0077 point 2).
@MainActor
enum ProgramPanel {
    static func choose() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = false
        panel.message = String(localized: "Choose the program that runs OSMates’ MCP server.")
        panel.prompt = String(localized: "Choose")
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        let program = url.pathExtension == "app" ? Bundle(url: url)?.executableURL ?? url : url
        return program.resolvingSymlinksInPath().path(percentEncoded: false)
    }
}
