import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// From Another App (ADR-0117, ADR-0147).
struct ImportSourceSection: View {
    let creator: MachineCreatorModel
    let host: CreatorHost

    var body: some View {
        Section {
            LabeledContent {
                Button {
                    host.chooseMachine(open)
                } label: {
                    Text("Choose…", bundle: .module)
                }
                .disabled(creator.isInspecting)
                .accessibilityIdentifier("creator.import.choose")
            } label: {
                if let location = creator.importLocation {
                    Label {
                        Text(verbatim: location.lastPathComponent)
                    } icon: {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: location.path(percentEncoded: false)))
                            .accessibilityHidden(true)
                    }
                } else {
                    Text("A folder or disk file of another app's Windows, Linux or macOS machine", bundle: .module)
                }
            }
            // Takes the drop before the library's, as the panel takes any folder or file (ADR-0117, ADR-0122).
            .dropDestination(for: URL.self) { urls, _ in
                host.tookDrop(urls, "creator.import.source")
                if let url = urls.first(where: \.isFileURL) {
                    open(url)
                }
            }
            .dropConfiguration { _ in .oneFile }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("creator.import.source")
            if creator.isInspecting {
                ProgressView {
                    Text("Reading the machine…", bundle: .module)
                }
                .controlSize(.small)
            } else if let survey = creator.importSurvey {
                Text(verbatim: survey.sourceLine)
                    .accessibilityIdentifier("creator.import.survey")
                if creator.offersDiskImage {
                    LabeledContent {
                        Button {
                            Task { await creator.useAsDiskImage() }
                        } label: {
                            Text("Use as Disk Image…", bundle: .module)
                        }
                        .accessibilityIdentifier("creator.import.useAsDiskImage")
                    } label: {
                        Text("Or set it up anew with cloud-init, as Linux from a Disk Image does.", bundle: .module)
                    }
                }
            } else if let refusal = creator.importRefusal {
                ExplanationView(refusal)
                    .accessibilityIdentifier("creator.import.refusal")
            }
            ProblemLabels(creator.problems(for: .installationFile))
        } header: {
            Text("Machine", bundle: .module)
        }
    }

    // The library keeps where the source was, for a resume (ADR-0117).
    private func open(_ url: URL) {
        let opened = host.opened(url, [.machine])
        Task { await creator.open(opened) }
    }
}

struct ImportAccountSection: View {
    @Bindable var creator: MachineCreatorModel
    let system: GuestOperatingSystem

    var body: some View {
        Section {
            if system != .windows {
                TextField(text: $creator.user, prompt: Text("The first one that signs in", bundle: .module)) {
                    Text("User Name", bundle: .module)
                }
                .accessibilityIdentifier("creator.user")
                // POSIX's portable name, which an existing account has, not the one cloud-init makes.
                if !creator.problems(for: .user).isEmpty {
                    ProblemLabel(
                        String(
                            localized:
                                "Use 1 to 32 letters, digits, dots, underscores and hyphens, not starting with a hyphen.",
                            bundle: .module),
                        severity: .error)
                }
            }
            if system != .linux {
                PasswordFields(creator: creator, contentType: .password)
                Text("Optional. OSMates keeps it in your Keychain, and types it to sign in.", bundle: .module)
            }
        } header: {
            Text("Account", bundle: .module)
        }
    }
}

struct PreparationSection: View {
    let creator: MachineCreatorModel
    let host: CreatorHost
    let survey: ImportSurvey?

    var body: some View {
        if let survey, survey.preparationSteps.isEmpty {
            EmptyView()
        } else {
            Section {
                if let survey {
                    ForEach(Array(survey.preparationSteps.enumerated()), id: \.offset) { index, step in
                        Text(verbatim: "\(index + 1). \(step)")
                            .textSelection(.enabled)
                    }
                } else {
                    Text(
                        "A Windows or Linux machine is best prepared in its app first. Choose the machine to see its steps.",
                        bundle: .module)
                }
                LabeledContent {
                    Button {
                        host.savePreparationDisc()
                    } label: {
                        Text("Save Preparation Disc…", bundle: .module)
                    }
                    .disabled(creator.isSavingDisc)
                    .accessibilityIdentifier("creator.import.saveDisc")
                } label: {
                    Text("The OSMATES disc holds OSMates' agent and the preparation.", bundle: .module)
                }
                ForEach(creator.importPreparationNotes, id: \.self) { note in
                    switch note {
                    case .controller, .initramfs:
                        ProblemLabel(note.text, severity: .warning)
                            .accessibilityIdentifier("creator.import.controller")
                    case .bitLocker:
                        Label {
                            Text(verbatim: note.text)
                        } icon: {
                            Image(systemName: "lock.fill")
                                .accessibilityHidden(true)
                        }
                        .accessibilityIdentifier("creator.import.bitLocker")
                    }
                }
                if survey?.system == .windows {
                    Text(verbatim: ImportSurvey.helloOnlyText)
                }
            } header: {
                Text("Prepare the Old Machine", bundle: .module)
            }
        }
    }
}

struct IdentitySection: View {
    @Bindable var creator: MachineCreatorModel
    let survey: ImportSurvey

    var body: some View {
        Section {
            Picker(selection: $creator.identityChoice) {
                keepTitle.tag(MachineCreatorModel.IdentityChoice.keep)
                Text("New Identity", bundle: .module).tag(MachineCreatorModel.IdentityChoice.new)
            } label: {
                Text("Identity", bundle: .module)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .accessibilityIdentifier("creator.import.identity")
            if survey.system == .windows, creator.identityChoice == .keep {
                if let uuid = survey.systemUUID {
                    ReadableRow(Text("System UUID", bundle: .module)) {
                        Text(verbatim: uuid.uuidString)
                    }
                    .textSelection(.enabled)
                    .accessibilityIdentifier("creator.import.uuid")
                } else {
                    TextField(
                        text: $creator.pastedUUID,
                        prompt: Text(verbatim: "B6D43842-9000-753E-9406-B310EAFA2B1E")
                    ) {
                        Text("System UUID", bundle: .module)
                    }
                    .accessibilityIdentifier("creator.import.pastedUUID")
                }
            }
            ProblemLabels(creator.problems(for: .identity))
        } header: {
            Text("Identity", bundle: .module)
        } footer: {
            footer
                .foregroundStyle(.primary)
                .accessibilityIdentifier("creator.import.identityNote")
        }
    }

    private var keepTitle: Text {
        switch survey.system {
        case .windows: Text("Keep Its Identity", bundle: .module)
        case .linux, .freeBSD: Text("Keep Its MAC Address", bundle: .module)
        case .macOS: Text("Keep Its Identifier", bundle: .module)
        }
    }

    private var footer: Text {
        let kept = creator.identityChoice == .keep
        switch survey.system {
        case .windows:
            guard kept else {
                return Text("Windows sees a new PC and may ask to be activated again.", bundle: .module)
            }
            return survey.systemUUID == nil
                ? Text(
                    "\(survey.identityLine) Windows sees the same PC, which its activation follows.", bundle: .module)
                : Text("Windows sees the same PC, which its activation follows.", bundle: .module)
        case .linux, .freeBSD:
            return kept
                ? Text(verbatim: survey.identityLine)
                : Text("It gets a new MAC address: a network set up for the old one stays down.", bundle: .module)
        case .macOS:
            return Text(verbatim: ImportSurvey.macIdentityText(kept: kept))
        }
    }
}

struct OtherDisksSection: View {
    @Bindable var creator: MachineCreatorModel
    let survey: ImportSurvey

    var body: some View {
        Section {
            Toggle(isOn: $creator.bringsOtherDisks) {
                Text("Bring Its Other Disks", bundle: .module)
                Text(
                    verbatim: survey.otherDisks.map {
                        "\(ImportProblem.shown($0.file)): \($0.virtualSize.map { Formats.size($0) } ?? "ASIF")"
                    }.formatted(.list(type: .and))
                )
                .foregroundStyle(.primary)
            }
            .accessibilityIdentifier("creator.import.otherDisks")
        }
    }
}

struct StaysBehindSection: View {
    let survey: ImportSurvey

    var body: some View {
        Section {
            ForEach(survey.leftBehindLines, id: \.self) { line in
                Text(verbatim: line)
                    .accessibilityIdentifier("creator.import.staysBehind")
            }
        } header: {
            Text("What Stays Behind", bundle: .module)
        }
    }
}
