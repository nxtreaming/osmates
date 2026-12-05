import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// The sheet's buttons sit at the bottom as in Xcode's new-project sheet; the content scrolls (ADR-0047).
public struct MachineCreatorView: View {
    @Bindable var creator: MachineCreatorModel
    let host: CreatorHost
    let waitingFile: String?
    let created: (JobStatus) -> Void
    let cancel: () -> Void
    // A template's clone, made at once without a job (ADR-0161).
    let madeFromTemplate: (MachineDetails) -> Void
    // Nil where no model drafts, as in a build without it (ADR-0201).
    let assistant: SetupAssistantModel?
    @State private var selection: MachineCreatorModel.Choice.ID?

    public static let minimumSize = CGSize(width: 520, height: 460)
    public static let idealSize = CGSize(width: 580, height: 640)

    public init(
        creator: MachineCreatorModel, host: CreatorHost, waitingFile: String?, assistant: SetupAssistantModel? = nil,
        created: @escaping (JobStatus) -> Void, cancel: @escaping () -> Void,
        madeFromTemplate: @escaping (MachineDetails) -> Void = { _ in }
    ) {
        self.creator = creator
        self.host = host
        self.waitingFile = waitingFile
        self.created = created
        self.cancel = cancel
        self.madeFromTemplate = madeFromTemplate
        self.assistant = assistant
    }

    public var body: some View {
        VStack(spacing: 0) {
            switch creator.step {
            case .chooseSystem:
                if let assistant, assistant.isShown {
                    SetupAssistantField(assistant: assistant, creator: creator)
                    Divider()
                }
                SystemChoiceList(creator: creator, host: host, selection: $selection, confirm: choose)
                    .onAppear { assistant?.refresh() }
            case .configure:
                MachineForm(creator: creator, host: host)
            }
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                if creator.step == .configure, let waitingFile {
                    Label {
                        Text("“\(waitingFile)” opens once you go back or close this form.", bundle: .module)
                    } icon: {
                        Image(systemName: "doc")
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("creator.nextFile")
                }
                // osmatesd starts it, so it starts even if OSMates quits first (ADR-0233).
                if creator.step == .configure, creator.offersStartWhenReady {
                    Toggle(isOn: $creator.startsWhenReady) {
                        Text("Start when ready", bundle: .module)
                    }
                    .toggleStyle(.checkbox)
                    .disabled(creator.isCreating)
                    .help(Text("Starts the machine once it’s made, even if you quit OSMates.", bundle: .module))
                    .accessibilityIdentifier("creator.startsWhenReady")
                }
                buttons
            }
            .padding()
        }
        .frame(
            minWidth: Self.minimumSize.width, idealWidth: Self.idealSize.width, maxWidth: .infinity,
            minHeight: Self.minimumSize.height, idealHeight: Self.idealSize.height, maxHeight: .infinity
        )
        // A draft the sheet no longer shows fills nothing.
        .onDisappear { assistant?.stop() }
        .alert(
            Text("The machine could not be created", bundle: .module),
            isPresented: Binding(get: { creator.failure != nil }, set: { if !$0 { creator.failure = nil } })
        ) {
            Button(role: .cancel) {
            } label: {
                Text("OK", bundle: .module)
            }
            .keyboardShortcut(.defaultAction)
        } message: {
            Text(verbatim: creator.failure.map { Explanation($0).description } ?? "")
        }
    }

    private var buttons: some View {
        HStack {
            // While Create waits for osmatesd, its job may still start: the sheet stays until it answers.
            Button(role: .cancel) {
                if creator.pullProgress != nil {
                    Task { await creator.cancelPull() }
                } else {
                    cancel()
                }
            } label: {
                Text("Cancel", bundle: .module)
            }
            .keyboardShortcut(.cancelAction)
            .disabled(creator.isCreating && creator.pullProgress == nil)
            .accessibilityIdentifier("creator.cancel")
            Spacer()
            if creator.isCreating {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel(Text("Creating", bundle: .module))
            }
            switch creator.step {
            case .chooseSystem:
                Button(action: choose) {
                    Text("Continue", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(selection == nil || creator.isCheckingOpenedFile)
                .accessibilityIdentifier("creator.continue")
            case .configure:
                Button {
                    creator.back()
                } label: {
                    Text("Previous", bundle: .module)
                }
                .disabled(creator.isCreating)
                .accessibilityIdentifier("creator.previous")
                Button {
                    Task {
                        if creator.chosenTemplate != nil {
                            if let machine = await creator.createFromTemplate() {
                                madeFromTemplate(machine)
                            }
                        } else if creator.chosenImage != nil {
                            if let machine = await creator.createFromImage() {
                                madeFromTemplate(machine)
                            }
                        } else if let job = await creator.create() {
                            created(job)
                        }
                    }
                } label: {
                    creator.isImport ? Text("Import", bundle: .module) : Text("Create", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!creator.canCreate)
                .accessibilityIdentifier("creator.create")
            }
        }
    }

    private func choose() {
        guard let selection else { return }
        creator.choose(id: selection)
    }
}
