import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Windows from Another App: the preparation in the old app, the machine osmatesd read, its name, identity, resources
// and password, and what stays behind (ADR-0117).
struct ImportFormView: View {
    @Bindable var creator: MachineCreatorModel
    @State private var explainsUUID = false

    var body: some View {
        Form {
            Section("Prepare the Old Machine") {
                ForEach(Array(ImportSurvey.preparationSteps.enumerated()), id: \.offset) { index, step in
                    Text(verbatim: "\(index + 1). \(step)")
                        .font(.callout)
                }
                LabeledContent {
                    Button("Save Preparation Disc…") { savePreparationDisc() }
                        .disabled(creator.isSavingDisc)
                        .accessibilityIdentifier("creator.import.saveDisc")
                } label: {
                    Text("The OSMATES disc holds OSMates' agent and the preparation.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                ForEach(creator.importPreparationNotes, id: \.self) { note in
                    switch note {
                    case .controller:
                        Label(note.text, systemImage: "exclamationmark.triangle")
                            .font(.callout)
                            .accessibilityIdentifier("creator.import.controller")
                    case .bitLocker:
                        Label(note.text, systemImage: "lock")
                            .font(.callout)
                            .accessibilityIdentifier("creator.import.bitLocker")
                    }
                }
                Text(ImportSurvey.helloOnlyText)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Section("Machine") {
                LabeledContent {
                    Button("Choose…") { ImportPanel.choose(open) }
                        .disabled(creator.isInspecting)
                        .accessibilityIdentifier("creator.import.choose")
                } label: {
                    if let location = creator.importLocation {
                        HStack {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: location.path))
                                .resizable()
                                .frame(width: 32, height: 32)
                            Text(verbatim: location.lastPathComponent)
                        }
                    } else {
                        Text("A folder or disk file of another app's Windows 11 for Arm")
                            .foregroundStyle(.secondary)
                    }
                }
                // Takes the drop before the library's, as the panel takes any folder or file (ADR-0117, ADR-0122).
                .dropDestination(for: URL.self) { urls, _ in
                    if let url = urls.first(where: \.isFileURL) {
                        open(url)
                    }
                }
                .dropConfiguration { _ in .oneFile }
                .accessibilityIdentifier("creator.import.source")
                if creator.isInspecting {
                    ProgressView("Reading the machine…")
                        .controlSize(.small)
                } else if let survey = creator.importSurvey {
                    Text(verbatim: survey.sourceLine)
                        .accessibilityIdentifier("creator.import.survey")
                } else if let refusal = creator.importRefusal {
                    Label(refusal.description, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("creator.import.refusal")
                }
                Problems(creator.problems(for: .installationFile))
            }

            if let survey = creator.importSurvey {
                Section {
                    TextField("Name", text: $creator.name, prompt: Text("Lowercase letters, digits and hyphens"))
                        .accessibilityIdentifier("creator.import.name")
                    Problems(creator.problems(for: .name))
                }

                Section("Identity") {
                    Picker("Identity", selection: $creator.identityChoice) {
                        Text("Keep Its Identity").tag(MachineCreatorModel.IdentityChoice.keep)
                        Text("New Identity").tag(MachineCreatorModel.IdentityChoice.new)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    .accessibilityIdentifier("creator.import.identity")
                    if creator.identityChoice == .keep {
                        if let uuid = survey.systemUUID {
                            LabeledContent("System UUID") {
                                Text(verbatim: uuid.uuidString)
                                    .textSelection(.enabled)
                            }
                            .accessibilityIdentifier("creator.import.uuid")
                        } else {
                            LabeledContent {
                                HStack {
                                    TextField(
                                        "System UUID", text: $creator.pastedUUID,
                                        prompt: Text(verbatim: "B6D43842-9000-753E-9406-B310EAFA2B1E")
                                    )
                                    .labelsHidden()
                                    .accessibilityIdentifier("creator.import.pastedUUID")
                                    Button {
                                        explainsUUID.toggle()
                                    } label: {
                                        Image(systemName: "info.circle")
                                    }
                                    .buttonStyle(.borderless)
                                    .help("Where the system UUID comes from")
                                    .popover(isPresented: $explainsUUID) {
                                        Text(verbatim: survey.identityLine)
                                            .padding()
                                            .frame(width: 280)
                                    }
                                }
                            } label: {
                                Text("System UUID")
                            }
                        }
                        Text("Windows sees the same PC, which its activation follows.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Windows sees a new PC and may ask to be activated again.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Problems(creator.problems(for: .identity))
                }

                Section("Resources") {
                    ValueStepper(
                        "CPUs", value: creator.cpuCount.formatted(), count: $creator.cpuCount, in: creator.cpuRange,
                        identifier: "creator.import.cpus")
                    Problems(creator.problems(for: .cpuCount))
                    ValueStepper(
                        "Memory", value: CreationText.size(creator.memorySize), count: memory, in: memoryRange,
                        identifier: "creator.import.memory")
                    Problems(creator.problems(for: .memorySize))
                    LabeledContent("Disk", value: CreationText.size(survey.disk.virtualSize))
                }

                Section("Windows Password") {
                    SecureField("Password", text: $creator.password)
                        .textContentType(.password)
                        .accessibilityIdentifier("creator.import.password")
                    Problems(creator.problems(for: .password))
                    SecureField("Confirm Password", text: $creator.passwordConfirmation)
                        .textContentType(.password)
                        .accessibilityIdentifier("creator.import.confirmation")
                    Problems(creator.problems(for: .passwordConfirmation))
                    Text("Optional. OSMates keeps it in your Keychain, and types it to sign in.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }

                Section("Stays Behind") {
                    ForEach(survey.leftBehindLines, id: \.self) { line in
                        Text(verbatim: line)
                            .font(.callout)
                    }
                }
                .accessibilityIdentifier("creator.import.staysBehind")
            }
        }
        .formStyle(.grouped)
    }

    // The app hands osmatesd the folder's descriptors; the library keeps where it was for a resume (ADR-0117).
    private func open(_ url: URL) {
        let opened = ChosenFiles.opened(url, as: [.machine])
        Task { await creator.open(opened) }
    }

    // The app opens the file for writing; osmatesd writes the disc into its descriptor.
    private func savePreparationDisc() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = WindowsAgentDisc.defaultSaveName
        panel.allowedContentTypes = [ChosenFiles.iso]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            creator.failure = POSIXError(.init(rawValue: errno) ?? .EIO)
            return
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        Task { await creator.savePreparationDisc(to: file) }
    }

    private var memory: Binding<Int> {
        Binding {
            Int(creator.memorySize >> 30)
        } set: {
            creator.memorySize = UInt64($0) << 30
        }
    }

    private var memoryRange: ClosedRange<Int> {
        let range = creator.memoryRange
        let lower = Int((range.lowerBound + (1 << 30) - 1) >> 30)
        return lower...max(lower, Int(range.upperBound >> 30))
    }
}

// An open panel that takes folders, packages and files, and does not open a package as a folder.
enum ImportPanel {
    @MainActor
    static func choose(_ chosen: (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = String(localized: "Choose the machine's folder, or one of its disk files.")
        panel.prompt = String(localized: "Choose")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        chosen(url)
    }
}

// The app is not sandboxed: a plain bookmark of where an import's source was, by its creation, which opens again
// without following a link inside the folder as the panel's choice did (ADR-0117).
@MainActor
final class BookmarkedImportSources: ImportSources {
    private static let prefix = "ImportSource."
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func keep(_ location: URL, for creation: VirtualMachineID) {
        defaults.set(try? location.bookmarkData(), forKey: Self.prefix + creation.description)
    }

    func reopen(_ creation: VirtualMachineID) -> HandedSource? {
        guard let data = defaults.data(forKey: Self.prefix + creation.description) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else { return nil }
        return try? ChosenFiles.openSource(url)
    }

    func forget(besides creations: Set<VirtualMachineID>) {
        let kept = Set(creations.map { Self.prefix + $0.description })
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(Self.prefix) && !kept.contains(key) {
            defaults.removeObject(forKey: key)
        }
    }
}
