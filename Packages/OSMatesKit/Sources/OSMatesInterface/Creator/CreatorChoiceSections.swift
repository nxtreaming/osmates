import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// The setup assistant's note in its own words, what fitting changed, and that only Create makes the machine
// (ADR-0201).
struct DraftSection: View {
    let draft: FittedDraft

    var body: some View {
        Section {
            if !draft.draft.note.isEmpty {
                Label {
                    Text(verbatim: draft.draft.note)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "apple.intelligence")
                        .accessibilityHidden(true)
                }
                .accessibilityIdentifier("creator.draft.note")
            }
            ForEach(draft.adjustments, id: \.self) { adjustment in
                ProblemLabel(SetupAssistantWords.adjustment(adjustment), severity: .warning)
            }
        } header: {
            Text("Drafted by Apple Intelligence", bundle: .module)
        } footer: {
            Text("Check each setting. Nothing is created until you click Create.", bundle: .module)
                .foregroundStyle(.primary)
        }
        .accessibilityIdentifier("creator.draft")
    }
}

// A Linux machine with a display draws with the Mac's GPU when this is on (ADR-0157); off and disabled where this
// Mac's macOS lacks it on the engine, which the line under it says (ADR-0221).
struct GraphicsSection: View {
    @Bindable var creator: MachineCreatorModel

    var body: some View {
        Section {
            Toggle(isOn: $creator.hasAcceleratedGraphics) {
                Text("3D Acceleration", bundle: .module)
            }
            .disabled(!creator.offersAcceleratedGraphics)
            .accessibilityIdentifier("creator.acceleratedGraphics")
            if creator.acceleratedGraphicsNeedsMacOS {
                ProblemLabel(
                    CreatorWords.acceleratedGraphicsNeedsMacOS(
                        otherEngineHasIt: creator.template?.takesEngineChoice == true),
                    severity: .warning
                )
                .accessibilityIdentifier("creator.acceleratedGraphicsNote")
            }
        } footer: {
            Text(
                "Draws the display with the Mac’s GPU, with OpenGL ES 3.0. A machine with it on can’t be suspended or keep its memory in a snapshot.",
                bundle: .module
            )
            .foregroundStyle(.primary)
        }
    }
}

// What the machine may reach from its first boot; its settings change it later (ADR-0086).
struct NetworkAccessChoiceSection: View {
    @Bindable var creator: MachineCreatorModel

    var body: some View {
        Section {
            Picker(selection: $creator.egressMode) {
                Text("Open", bundle: .module).tag(EgressMode.open)
                Text("Allowed Destinations Only", bundle: .module).tag(EgressMode.allowlist)
                Text("Blocked", bundle: .module).tag(EgressMode.blocked)
            } label: {
                Text("Network Access", bundle: .module)
            }
            .pickerStyle(.radioGroup)
            .accessibilityIdentifier("creator.egress")
            if creator.egressMode == .allowlist {
                ForEach(EgressPreset.allCases, id: \.self) { preset in
                    Toggle(
                        isOn: Binding(
                            get: { creator.usesPreset(preset) },
                            set: { creator.setPreset(preset, on: $0) })
                    ) {
                        Text(verbatim: MachineSettingsWords.preset(preset))
                        Text(verbatim: preset.summary)
                    }
                    .accessibilityIdentifier("creator.egress.preset.\(preset.rawValue)")
                }
            }
        } footer: {
            Text("Change it, and add other destinations, in the machine’s settings.", bundle: .module)
                .foregroundStyle(.primary)
        }
    }
}

// Folders of the Mac the machine shares from its first start. A suggested share waits for its folder; the worker opens
// each folder when the machine starts, so macOS may ask then (ADR-0043, ADR-0201).
struct SharesChoiceSection: View {
    @Bindable var creator: MachineCreatorModel
    @State private var choosing: Choosing?

    private enum Choosing: Identifiable {
        case new
        case folder(for: MachineCreatorModel.ShareChoice.ID)

        var id: String {
            switch self {
            case .new: ""
            case .folder(let share): share
            }
        }
    }

    var body: some View {
        Section {
            ForEach(creator.shares) { share in
                row(share)
            }
            ProblemLabels(creator.problems(for: .shares))
            Button {
                choosing = .new
            } label: {
                Text("Add Folder…", bundle: .module)
            }
            .accessibilityIdentifier("creator.shares.add")
        } header: {
            Text("Shared Folders", bundle: .module)
        } footer: {
            Text("OSMatesWorker may ask for access to a folder you add.", bundle: .module)
                .foregroundStyle(.primary)
        }
        .fileImporter(
            isPresented: Binding(get: { choosing != nil }, set: { if !$0 { choosing = nil } }),
            allowedContentTypes: [.folder]
        ) { result in
            defer { choosing = nil }
            guard case .success(let folder) = result, let choosing else { return }
            switch choosing {
            case .new: creator.addShare(folder: folder)
            case .folder(let share): creator.chooseFolder(folder, for: share)
            }
        }
    }

    private func row(_ share: MachineCreatorModel.ShareChoice) -> some View {
        LabeledContent {
            HStack {
                if share.folder == nil {
                    Button {
                        choosing = .folder(for: share.id)
                    } label: {
                        Text("Choose Folder…", bundle: .module)
                    }
                    .accessibilityLabel(Text("Choose a Folder for “\(share.name)”", bundle: .module))
                } else {
                    Toggle(
                        isOn: Binding(
                            get: { share.readOnly },
                            set: { creator.setReadOnly($0, of: share.id) })
                    ) {
                        Text("Read Only", bundle: .module)
                    }
                    .accessibilityLabel(Text("Read Only for “\(share.name)”", bundle: .module))
                }
                Button {
                    creator.removeShare(share.id)
                } label: {
                    Text("Remove", bundle: .module)
                }
                .accessibilityLabel(Text("Remove “\(share.name)”", bundle: .module))
            }
        } label: {
            Text(verbatim: share.name)
            if let folder = share.folder {
                Text(verbatim: (folder.path(percentEncoded: false) as NSString).abbreviatingWithTildeInPath)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            } else if !share.purpose.isEmpty {
                Text(verbatim: share.purpose)
                    .foregroundStyle(.primary)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("creator.share")
    }
}
