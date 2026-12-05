import Foundation
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A machine being made: its step and how far it is in the welcome's words (ADR-0232), the live screen while a system
// installs, what it was asked for, and Stop Creating…, Resume and Delete (ADR-0155 point 9). The source's row takes
// only the file the creation needs (ADR-0122).
public struct CreationDetail: View {
    @Environment(\.libraryHandlers) private var handlers
    @Environment(\.overviewHandlers) private var overview
    @Environment(\.openURL) private var openURL
    private let entry: LibraryEntry
    private let thumbnail: MachineThumbnail?
    private let refusal: Explanation?
    private let startsWhenReady: Bool
    private let layoutNames: [String: String]

    // `refusal` says why a dropped file is not the one the creation needs; `startsWhenReady`, the welcome's first
    // machine, which starts once it is made while OSMates is open (ADR-0106).
    public init(
        _ entry: LibraryEntry, thumbnail: MachineThumbnail? = nil, refusal: Explanation? = nil,
        startsWhenReady: Bool = false, layoutNames: [String: String] = [:]
    ) {
        self.entry = entry
        self.thumbnail = thumbnail
        self.refusal = refusal
        self.startsWhenReady = startsWhenReady
        self.layoutNames = layoutNames
    }

    public var body: some View {
        Form {
            if entry.showsLiveScreen {
                Section {
                    MachinePreview(entry: entry, thumbnail: thumbnail)
                }
            }
            Section {
                ValueRow(entry.systemTitle ?? LibraryWords.system(entry.system)) { Text("System", bundle: .module) }
                if entry.progress == nil {
                    MachineStatusLabel(entry.status, system: entry.system)
                        .accessibilityIdentifier("creation.status")
                }
                if let progress = entry.progress {
                    ProgressView(value: progress.fraction) {
                        Text(verbatim: CreationWords.phase(progress, system: entry.system))
                    } currentValueLabel: {
                        if let started = entry.creation?.startedAt {
                            Text(verbatim: CreationWords.started(started))
                        }
                    }
                    .accessibilityIdentifier("creation.progress")
                }
                if let reason = entry.installationPause {
                    Label {
                        Text(verbatim: reason)
                    } icon: {
                        Image(systemName: "pause.circle")
                    }
                }
                if startsWhenReady, entry.canCancel {
                    Label {
                        Text("Starts when it’s ready, while OSMates is open.", bundle: .module)
                    } icon: {
                        Image(systemName: "play.circle")
                    }
                    .accessibilityIdentifier("creation.startsWhenReady")
                }
                if case .interrupted(let interruption) = entry.state {
                    Label {
                        Text(verbatim: OverviewWords.interruption(interruption))
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                    }
                    .accessibilityIdentifier("creation.interruption")
                }
                if let refusal, entry.needsInstallationFile {
                    ExplanationView(refusal)
                        .accessibilityIdentifier("creation.droppedFile")
                }
                ButtonRow {
                    ForEach(stopItems) { item in
                        MachineActionButton(item: item, entry: entry, identifier: "creation.stop")
                    }
                    // A refused file's creation waits for the right one, with the page to get it (ADR-0104).
                    if let page = entry.failurePage {
                        Button(RecoveryAction.openPage(page).title()) { openURL(page.url) }
                            .accessibilityIdentifier("creation.downloadPage")
                    }
                    if entry.canResume {
                        Button(resumeTitle) {
                            if entry.needsInstallationFile {
                                overview.chooseFile(entry)
                            } else {
                                handlers.perform(.resumeCreation, entry)
                            }
                        }
                        .disabled(!handlers.isAvailable)
                        .help(MachineAction.resumeCreation.help)
                        .accessibilityIdentifier("creation.resume")
                    }
                    Spacer()
                    ForEach(deleteItems) { item in
                        MachineActionButton(item: item, entry: entry, identifier: "creation.delete")
                    }
                }
            }
            if let request = entry.creation?.request {
                Section(String(localized: "Settings", bundle: .module)) {
                    ValueRow(request.cpuCount.formatted()) { Text("CPUs", bundle: .module) }
                    ValueRow(Formats.size(request.memorySize)) { Text("Memory", bundle: .module) }
                    ValueRow(Formats.size(request.diskSize)) { Text("Disk", bundle: .module) }
                    ValueRow(CreatorWords.display(entry.display)) { Text("Display", bundle: .module) }
                    if let edition = entry.creation?.windowsSetup {
                        WindowsEditionRows(setup: edition)
                    }
                    if let url = request.imageURL {
                        ValueRow(ImageURL.shown(url)) { Text("Image", bundle: .module) }
                    } else if let file = entry.creation?.installationFile {
                        ValueRow(file.name, identifier: "creation.file") {
                            request.image == MachineTemplate.linuxImage.id
                                ? Text("Image", bundle: .module) : Text("Installation File", bundle: .module)
                        }
                    }
                }
                LocaleSection(
                    configuration: nil, macOS: entry.creation?.macOSLocale, windows: entry.creation?.windowsSetup,
                    guest: nil, layoutNames: layoutNames)
            }
        }
        .formStyle(.grouped)
        // Takes the drop before the library's, which would open a creator (ADR-0122).
        .dropDestination(for: URL.self, isEnabled: entry.needsInstallationFile && handlers.isAvailable) { urls, _ in
            overview.tookDrop(urls, "creation.interruption")
            guard let url = urls.first(where: \.isFileURL) else { return }
            overview.dropFile(url, entry)
        }
        .dropConfiguration { _ in .oneFile }
    }

    private var stopItems: [MachineActions.Item] {
        entry.actions.item(.stopCreating).isEnabled ? [entry.actions.item(.stopCreating)] : []
    }

    private var deleteItems: [MachineActions.Item] {
        entry.actions.item(.delete).isEnabled ? [entry.actions.item(.delete)] : []
    }

    private var resumeTitle: String {
        entry.needsInstallationFile
            ? String(localized: "Choose the File and Resume…", bundle: .module) : MachineAction.resumeCreation.title
    }
}
