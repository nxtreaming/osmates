import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A file opened with OSMates or dropped here opens its system's form (ADR-0122).
struct SystemChoiceList: View {
    let creator: MachineCreatorModel
    let host: CreatorHost
    @Binding var selection: MachineCreatorModel.Choice.ID?
    let confirm: () -> Void
    // The arrows choose a system as soon as the sheet shows, and again after Previous.
    @FocusState private var isFocused: Bool

    private enum Group: CaseIterable {
        case linux, macOS, windows, freeBSD, otherApp

        init(_ choice: MachineCreatorModel.Choice) {
            if choice.isImport {
                self = .otherApp
                return
            }
            self =
                switch choice.template.system {
                case .linux: .linux
                case .macOS: .macOS
                case .windows: .windows
                case .freeBSD: .freeBSD
                }
        }

        var title: Text {
            switch self {
            case .linux: Text("Linux", bundle: .module)
            case .macOS: Text("macOS", bundle: .module)
            case .windows: Text("Windows", bundle: .module)
            case .freeBSD: Text("FreeBSD", bundle: .module)
            case .otherApp: Text("From Another App", bundle: .module)
            }
        }
    }

    var body: some View {
        List(selection: $selection) {
            switch creator.openedFile {
            case .checking(let name):
                Section {
                    ProgressView {
                        Text("Checking “\(name)”…", bundle: .module)
                    }
                    .controlSize(.small)
                    .accessibilityIdentifier("creator.openedFile")
                }
            case .refused(let explanation):
                Section {
                    ExplanationView(explanation)
                        .accessibilityIdentifier("creator.openedFile")
                }
            case nil:
                EmptyView()
            }
            if !creator.templateMachines.isEmpty {
                Section {
                    ForEach(creator.templateMachines) { template in
                        templateRow(template)
                            .tag(MachineCreatorModel.id(of: template))
                    }
                } header: {
                    Text("Templates", bundle: .module)
                }
            }
            if creator.hasOrganizationSection {
                organizationSection
            }
            ForEach(Group.allCases, id: \.self) { group in
                let choices = creator.choices.filter { Group($0) == group }
                if !choices.isEmpty {
                    Section {
                        ForEach(choices) { choice in
                            row(choice)
                        }
                        if group == .macOS, let problem = creator.latestRestoreImageProblem {
                            ExplanationView(Explanation(problem))
                                .accessibilityIdentifier("creator.appleProblem")
                        } else if group == .macOS, let needsMacOS = creator.latestRestoreImageNeedsMacOS {
                            ExplanationView(needsMacOS)
                                .accessibilityIdentifier("creator.appleNeedsMacOS")
                        }
                    } header: {
                        group.title
                    }
                }
            }
        }
        .focused($isFocused)
        .onAppear { isFocused = true }
        .accessibilityLabel(Text("Choose a System", bundle: .module))
        .contextMenu(forSelectionType: MachineCreatorModel.Choice.ID.self) { _ in
        } primaryAction: { ids in
            selection = ids.first
            confirm()
        }
        .disabled(creator.isCheckingOpenedFile)
        .dropDestination(for: URL.self) { urls, _ in
            host.tookDrop(urls, "creator.systems")
            guard let url = urls.first(where: \.isFileURL) else { return }
            let opened = host.opened(url, [.iso, .ipsw, .machine])
            Task { await creator.open(opened) }
        }
        .dropConfiguration { _ in .oneFile }
        .accessibilityDropPoint(.center, description: Text("Create a machine from this file", bundle: .module))
        .onChange(of: creator.openedFile) { _, state in
            if case .refused(let explanation) = state {
                AccessibilityNotification.Announcement(explanation.description).post()
            }
        }
    }

    private func row(_ choice: MachineCreatorModel.Choice) -> some View {
        HStack {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: CreatorWords.title(of: choice))
                    Text(
                        verbatim: CreatorWords.detail(
                            of: choice, latest: creator.latestRestoreImage,
                            latestFailed: creator.latestRestoreImageProblem != nil)
                    )
                    .font(.subheadline)
                }
            } icon: {
                Image(systemName: CreatorWords.symbol(choice))
                    .accessibilityHidden(true)
            }
            Spacer()
            if choice.template.source == .restoreImage, !choice.takesFile, creator.latestRestoreImage == nil,
                creator.latestRestoreImageProblem == nil
            {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityHidden(true)
            } else if let download = CreatorWords.download(of: choice, size: creator.downloadSizes[choice.template.id])
            {
                Text(verbatim: download)
                    .font(.subheadline)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: CreatorWords.title(of: choice)))
        .accessibilityValue(Text(verbatim: accessibilityValue(of: choice)))
        .accessibilityIdentifier("creator.choice.\(choice.id)")
    }

    // A template's machine is a clone, made at once (ADR-0161).
    private func templateRow(_ template: TemplateMachine) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: template.name)
                Text(verbatim: CreatorWords.detail(of: template))
                    .font(.subheadline)
            }
        } icon: {
            Image(systemName: "square.stack")
                .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: template.name))
        .accessibilityValue(Text(verbatim: CreatorWords.detail(of: template)))
        .accessibilityIdentifier("creator.template.\(template.name)")
    }

    // The organization's images; one whose signature doesn't hold shows why and can't be chosen (ADR-0197).
    private var organizationSection: some View {
        Section {
            ForEach(creator.organizationImages) { image in
                imageRow(image)
                    .tag(MachineCreatorModel.id(of: image))
                    .selectionDisabled(!image.isPullable)
            }
            ForEach(creator.organizationImageProblems, id: \.repository) { problem in
                Label {
                    Text(verbatim: CreatorWords.problem(problem))
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                }
                .accessibilityIdentifier("creator.organizationProblem")
            }
            if let failure = creator.organizationImagesFailure {
                ExplanationView(Explanation(failure))
                    .accessibilityIdentifier("creator.organizationFailure")
            }
        } header: {
            Text("Organization Images", bundle: .module)
        }
    }

    private func imageRow(_ image: OrganizationImage) -> some View {
        HStack {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: CreatorWords.title(of: image))
                    Text(verbatim: CreatorWords.detail(of: image))
                        .font(.subheadline)
                }
            } icon: {
                Image(systemName: "shippingbox")
                    .accessibilityHidden(true)
            }
            Spacer()
            if let signature = CreatorWords.signature(of: image) {
                Text(verbatim: signature)
                    .font(.subheadline)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: CreatorWords.title(of: image)))
        .accessibilityValue(
            Text(
                verbatim: [CreatorWords.detail(of: image), CreatorWords.signature(of: image)].compactMap(\.self)
                    .joined(separator: ", "))
        )
        .accessibilityIdentifier("creator.image.\(image.id)")
    }

    private func accessibilityValue(of choice: MachineCreatorModel.Choice) -> String {
        let detail = CreatorWords.detail(
            of: choice, latest: creator.latestRestoreImage, latestFailed: creator.latestRestoreImageProblem != nil)
        let download = CreatorWords.download(of: choice, size: creator.downloadSizes[choice.template.id])
        return [detail, download].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: ", ")
    }
}
