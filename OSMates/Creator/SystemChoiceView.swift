import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The first step: what the machine is made from, or a file opened with OSMates or dropped here (ADR-0122).
struct SystemChoiceView: View {
    let creator: MachineCreatorModel
    @Binding var selection: MachineCreatorModel.Choice.ID?
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Choose a System")
                .font(.title2.weight(.semibold))
                .padding([.top, .horizontal])
            switch creator.openedFile {
            case .checking(let name):
                ProgressView("Checking \(name)…")
                    .controlSize(.small)
                    .padding(.horizontal)
                    .accessibilityIdentifier("creator.openedFile")
            case .refused(let explanation):
                Label {
                    Text(explanation.description)
                } icon: {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(.red)
                }
                .font(.callout)
                .padding(.horizontal)
                .accessibilityIdentifier("creator.openedFile")
            case nil:
                EmptyView()
            }
            List(creator.choices, selection: $selection) { choice in
                HStack(spacing: 12) {
                    // The title names the system, so the row reads as its texts alone.
                    Image(systemName: CreationText.symbol(choice))
                        .font(.title2)
                        .frame(width: 32)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title(of: choice))
                        Text(detail(of: choice))
                            .font(.subheadline)
                    }
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("creator.choice.\(choice.id)")
            }
            .accessibilityLabel("Choose a System")
            .contextMenu(forSelectionType: MachineCreatorModel.Choice.ID.self) { _ in
            } primaryAction: { ids in
                selection = ids.first
                confirm()
            }
            .disabled(creator.isCheckingOpenedFile)
        }
        .dropDestination(for: URL.self) { urls, _ in
            #if DEBUG
                DropLog.took(urls, at: "creator.systems")
            #endif
            guard let url = urls.first(where: \.isFileURL) else { return }
            let opened = ChosenFiles.opened(url)
            Task { await creator.open(opened) }
        }
        .dropConfiguration { _ in .oneFile }
        .onChange(of: creator.openedFile) { _, state in
            if case .refused(let explanation) = state {
                AccessibilityNotification.Announcement(explanation.description).post()
            }
        }
    }

    private func title(of choice: MachineCreatorModel.Choice) -> String {
        switch (choice.template.source, choice.takesFile) {
        case (.restoreImage, false): String(localized: "macOS from Apple")
        case (.restoreImage, true): String(localized: "macOS from an IPSW File…")
        case (.installationMedia, _): String(localized: "\(choice.template.title) from an ISO File…")
        case (.cloudImage, _): choice.template.title
        case (.diskImage, _): String(localized: "Linux from a Disk Image…")
        case (.otherApp, _): String(localized: "From Another App…")
        }
    }

    private func detail(of choice: MachineCreatorModel.Choice) -> String {
        switch (choice.template.source, choice.takesFile) {
        case (.cloudImage, _):
            if let desktop = choice.template.desktop {
                return desktopDetail(desktop, download: creator.downloadSizes[choice.template.id])
            }
            let headless = String(localized: "Headless server, reached over SSH")
            guard let size = creator.downloadSizes[choice.template.id] else { return headless }
            return size == 0
                ? String(localized: "\(headless) · Downloaded")
                : String(localized: "\(headless) · Downloads \(CreationText.bytes(size))")
        case (.restoreImage, false):
            if let image = creator.latestRestoreImage {
                return String(localized: "The newest macOS this Mac runs: \(image.version) (\(image.build))")
            }
            return creator.latestRestoreImageProblem.map {
                String(localized: "Apple did not answer: \(Explanation($0).description)")
            }
                ?? String(localized: "Asking Apple for the newest macOS…")
        case (.restoreImage, true):
            return String(localized: "A restore image you downloaded")
        case (.installationMedia, _):
            return String(localized: "The ISO image of Windows 11 for Arm, from Microsoft")
        case (.diskImage, _):
            return String(localized: "An arm64 cloud image, qcow2, RAW or ASIF, from a file or a URL")
        case (.otherApp, _):
            return String(
                localized: "A Windows, Linux or macOS machine another Mac app made, from its folder or a disk")
        }
    }

    // The packages come from the distribution's mirror in the creation, whether the image is cached or not (ADR-0136).
    private func desktopDetail(_ desktop: LinuxDesktop, download: UInt64?) -> String {
        let about = String(localized: "\(desktop.title), signs in by itself, for agents and you")
        let packages = CreationText.bytes(desktop.packagesDownload)
        guard let download else { return String(localized: "\(about) · About \(packages) of packages") }
        return download == 0
            ? String(localized: "\(about) · Downloaded, then about \(packages) of packages")
            : String(
                localized: "\(about) · Downloads \(CreationText.bytes(download)), then about \(packages) of packages")
    }
}
