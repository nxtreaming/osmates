import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesLanguageModel
import OSMatesPresentation
import SwiftUI

// `.form` is a fixed 470 x 400 sheet, so the creator takes its own size.
struct MachineCreatorSheet: View {
    // File > Import Machine… opens the import's form and its panel; a dropped machine comes as a file (ADR-0117).
    var importing = false
    @Environment(LibraryModel.self) private var library
    @Environment(WelcomeWindowModel.self) private var welcome
    @Environment(WindowRequests.self) private var requests
    @Environment(\.dismiss) private var dismiss
    @Environment(AccountModel.self) private var account
    @State private var creator: MachineCreatorModel?
    // Apple's on-device model drafts from the person's words; the sheet hides it while the model is unavailable
    // (ADR-0201).
    @State private var assistant: SetupAssistantModel?

    var body: some View {
        Group {
            if let creator {
                MachineCreatorView(
                    creator: creator, host: .app(for: creator), waitingFile: requests.creationFile?.name,
                    assistant: assistant
                ) { job in
                    // A file opened while the welcome shows makes its first machine (ADR-0236).
                    if let journey = welcome.journey, journey.machine.creations.isEmpty {
                        Task { await journey.machine.adopt(job, from: creator) }
                    } else {
                        Task { await library.handOff(job, from: creator) }
                    }
                    dismiss()
                } cancel: {
                    dismiss()
                } madeFromTemplate: { machine in
                    let starts = creator.startsWhenReady
                    Task { await library.madeFromTemplate(machine, starts: starts) }
                    dismiss()
                }
                .interactiveDismissDisabled(creator.isCreating)
            } else {
                ProgressView()
                    .accessibilityLabel(Text("Loading Systems"))
                    .frame(
                        minWidth: MachineCreatorView.minimumSize.width, idealWidth: MachineCreatorView.idealSize.width,
                        minHeight: MachineCreatorView.minimumSize.height,
                        idealHeight: MachineCreatorView.idealSize.height)
            }
        }
        .presentationSizing(.fitted)
        .task {
            guard creator == nil,
                let model = library.makeCreator(
                    defaultUser: GuestUserName.suggested(from: NSUserName()), availableKeys: PublicKeys.available())
            else { return }
            creator = model
            let account = account
            assistant = SetupAssistantModel(drafter: SystemLanguageModelDrafter()) { account.entitlement }
            if let id = requests.takeCreatorTemplate(),
                let template = model.templateMachines.first(where: { $0.id == id })
            {
                model.choose(template)
            } else if importing, let choice = model.importChoice {
                model.choose(choice)
                ImportPanel.choose { url in
                    let opened = ChosenFiles.opened(url, as: [.machine])
                    Task { await model.open(opened) }
                }
            }
            takeFile()
            await model.load()
        }
        // A machine made or deleted elsewhere while the form is open changes which names are taken.
        .onChange(of: library.nameIndex) { _, index in creator?.taken = index }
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

// The public keys in ~/.ssh, which a Linux machine's account can log in with.
enum PublicKeys {
    static func available() -> [String] {
        let folder = FileManager.default.homeDirectoryForCurrentUser.appending(
            path: ".ssh", directoryHint: .isDirectory)
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "pub" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap(read)
    }

    // A file chosen in the open panel, which may sit outside the app's reach without its scope.
    static func read(_ url: URL) -> String? {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing { url.stopAccessingSecurityScopedResource() }
        }
        let key = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return key?.isEmpty == false ? key : nil
    }
}
