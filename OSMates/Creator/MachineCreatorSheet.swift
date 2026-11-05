import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// New Machine…: a sheet on the library window in two steps, a system and then its form (ADR-0047).
struct MachineCreatorSheet: View {
    // File > Import Machine… opens the import's form and its panel; a dropped machine comes as a file (ADR-0117).
    var importing = false
    @Environment(LibraryModel.self) private var library
    @Environment(WindowRequests.self) private var requests
    @Environment(\.dismiss) private var dismiss
    @Environment(\.notificationAuthorization) private var notificationAuthorization
    @State private var creator: MachineCreatorModel?

    var body: some View {
        Group {
            if let creator {
                CreatorSteps(creator: creator) { job in
                    let location = creator.isImport ? creator.importLocation : nil
                    Task { await library.creationStarted(job, importedFrom: location) }
                    // An installation takes long enough to be told of its end (ADR-0110 point 12).
                    if let system = creator.template?.system, system != .linux {
                        Task { await notificationAuthorization?.ask() }
                    }
                    dismiss()
                } cancel: {
                    dismiss()
                }
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(width: 580, height: 600)
        .task {
            guard creator == nil,
                let model = library.makeCreator(
                    defaultUser: GuestUserName.suggested(from: NSUserName()), availableKeys: PublicKeys.available())
            else { return }
            creator = model
            if importing, let choice = model.importChoice {
                model.choose(choice)
                ImportPanel.choose { url in
                    let opened = ChosenFiles.opened(url, as: [.machine])
                    Task { await model.open(opened) }
                }
            }
            takeFile()
            await model.load()
        }
        .onChange(of: requests.creationFile?.id) { takeFile() }
        .onChange(of: creator?.step) { takeFile() }
        .onChange(of: creator?.isCreating) { takeFile() }
    }

    // A file opened with OSMates or dropped on the library, once this creator can take it (ADR-0122).
    private func takeFile() {
        guard let creator, let file = requests.creationFile, creator.takes(file) else { return }
        _ = requests.takeCreationFile()
        Task { await creator.open(file) }
    }
}

private struct CreatorSteps: View {
    @Environment(WindowRequests.self) private var requests
    @Bindable var creator: MachineCreatorModel
    let created: (JobStatus) -> Void
    let cancel: () -> Void
    @State private var selection: MachineCreatorModel.Choice.ID?

    var body: some View {
        VStack(spacing: 0) {
            switch creator.step {
            case .chooseSystem:
                SystemChoiceView(creator: creator, selection: $selection) { choose() }
            case .configure:
                if creator.isImport {
                    ImportFormView(creator: creator)
                } else {
                    MachineFormView(creator: creator)
                }
            }
            if creator.step == .configure, let waiting = requests.creationFile {
                Text("\(waiting.name) opens once you go back or close this form.")
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding([.horizontal, .bottom])
                    .accessibilityIdentifier("creator.nextFile")
            }
            Divider()
            HStack {
                Button("Cancel", role: .cancel, action: cancel)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("creator.cancel")
                Spacer()
                if creator.step == .configure {
                    Button("Previous") { creator.back() }
                    Button(creator.isImport ? "Import" : "Create") {
                        Task {
                            if let job = await creator.create() {
                                created(job)
                            }
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!creator.canCreate)
                    .accessibilityIdentifier("creator.create")
                } else {
                    Button("Continue", action: choose)
                        .keyboardShortcut(.defaultAction)
                        .disabled(selection == nil || creator.isCheckingOpenedFile)
                        .accessibilityIdentifier("creator.continue")
                }
            }
            .padding()
        }
        .alert(
            "The machine could not be created",
            isPresented: Binding(get: { creator.failure != nil }, set: { if !$0 { creator.failure = nil } })
        ) {
            Button("OK") {}
        } message: {
            Text(verbatim: creator.failure.map { Explanation($0).description } ?? "")
        }
    }

    private func choose() {
        guard let choice = creator.choices.first(where: { $0.id == selection }) else { return }
        creator.choose(choice)
    }
}

// The public keys in ~/.ssh, which a Linux machine's account can log in with.
enum PublicKeys {
    static func available() -> [String] {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appending(
            path: ".ssh", directoryHint: .isDirectory)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "pub" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { try? String(contentsOf: $0, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    // The comment at a key's end, usually who and where it is for, else its type.
    static func label(of key: String) -> String {
        let fields = key.split(separator: " ")
        return fields.count > 2 ? fields.dropFirst(2).joined(separator: " ") : String(fields.first ?? "")
    }
}
