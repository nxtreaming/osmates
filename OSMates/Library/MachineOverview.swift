import AppKit
import Foundation
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// A machine's Overview with its Info inspector, over the library model's facts; the app runs what they ask (ADR-0155).
struct LibraryMachineOverview: View {
    @Environment(LibraryModel.self) private var model
    @Environment(LibraryNavigation.self) private var navigation
    @Environment(\.openURL) private var openURL
    @Environment(\.openSettings) private var openSettings
    let entry: LibraryEntry

    var body: some View {
        let facts = model.overviewFacts(of: entry)
        MachineOverview(facts)
            .inspector(isPresented: Bindable(navigation).isInspectorShown) {
                MachineInfoInspector(facts)
                    .inspectorColumnWidth(min: 240, ideal: 300, max: 420)
            }
            .environment(\.overviewHandlers, handlers)
            // A layout may have been installed since the last time (ADR-0125).
            .task(id: entry.id) { await model.loadKeyboardLayoutNames() }
    }

    private var handlers: OverviewHandlers {
        OverviewHandlers(
            recover: { LibraryActions.perform($0, in: model, openURL: openURL) },
            cancelCompaction: { entry in Task { await model.cancelCompaction(entry) } },
            cancelMove: { entry in Task { await model.cancelMove(entry) } },
            cancelExport: { entry in Task { await model.cancelExport(entry) } },
            insertDisc: { file, entry in Task { await model.insertDisc(file, into: entry) } },
            turnOnSSHByName: { SSHByName.show(with: openSettings) },
            refreshInfo: { model.refreshInfo() },
            tookDrop: { urls, target in
                #if DEBUG
                    DropLog.took(urls, at: target)
                #endif
            })
    }
}

// Settings > Command Line keeps ssh by Name, with what it writes to ~/.ssh/config (ADR-0056).
@MainActor
enum SSHByName {
    static func show(with openSettings: OpenSettingsAction) {
        UserDefaults.standard.set(SettingsPane.commandLine.rawValue, forKey: SettingsPane.storageKey)
        openSettings()
    }
}

// The library's Open panel for a disc, as the machine window's: an alias is the file it is, which the library refuses
// before sending (ADR-0152).
@MainActor
enum DiscPanel {
    static let types = [ChosenFiles.iso, UTType(filenameExtension: "cdr")].compactMap(\.self)

    static func choose(for machine: String, changing: Bool, _ chosen: (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        panel.allowedContentTypes = types
        panel.message = String(localized: "Choose an ISO or CDR image for the DVD drive of “\(machine)”.")
        panel.prompt = changing ? String(localized: "Change") : String(localized: "Insert")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        chosen(url)
    }
}
