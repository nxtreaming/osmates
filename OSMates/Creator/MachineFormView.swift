import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// The second step: the machine's name, installation file, resources, display, account and where it is saved. Errors
// show under their field and keep Create disabled; warnings show and do not (ADR-0047).
struct MachineFormView: View {
    @Bindable var creator: MachineCreatorModel
    @State private var choosesFile = false
    @State private var choosesKey = false
    @State private var choosesUserData = false

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $creator.name, prompt: Text("Lowercase letters, digits and hyphens"))
                    .accessibilityIdentifier("creator.name")
                Problems(creator.problems(for: .name))
            } header: {
                Text(verbatim: creator.template?.title ?? "")
            }

            if creator.takesDiskImage {
                DiskImageSection(creator: creator, choosesFile: $choosesFile, open: open)
            }

            if creator.choice?.takesFile == true {
                Section("Installation File") {
                    LabeledContent {
                        Button("Choose…") { choosesFile = true }
                            .disabled(creator.isInspecting)
                            .accessibilityIdentifier("creator.chooseFile")
                    } label: {
                        Text(creator.installationFile?.name ?? String(localized: "None"))
                            .foregroundStyle(creator.installationFile == nil ? .secondary : .primary)
                    }
                    if creator.isInspecting {
                        ProgressView("Checking the file…")
                            .controlSize(.small)
                    } else if let info = creator.fileInfo {
                        FileInfoLine(info: info, isRestoreImage: creator.template?.source == .restoreImage)
                            .accessibilityIdentifier("creator.fileInfo")
                    }
                    Problems(creator.problems(for: .installationFile))
                }
            }

            Section("Resources") {
                ValueStepper(
                    "CPUs", value: creator.cpuCount.formatted(), count: $creator.cpuCount, in: creator.cpuRange,
                    identifier: "creator.cpus")
                Problems(creator.problems(for: .cpuCount))
                ValueStepper(
                    "Memory", value: CreationText.size(creator.memorySize), count: memory, in: memoryRange,
                    identifier: "creator.memory")
                Problems(creator.problems(for: .memorySize))
                ValueStepper(
                    "Disk", value: CreationText.size(creator.diskSize), count: disk, in: diskRange, step: 8,
                    identifier: "creator.disk")
                Problems(creator.problems(for: .diskSize))
                Picker("Display", selection: $creator.display) {
                    ForEach(displays, id: \.self) { display in
                        Text(CreationText.display(display)).tag(display)
                    }
                }
                .accessibilityIdentifier("creator.display")
                Problems(creator.problems(for: .display))
                if creator.takesDiskImage, creator.display == nil {
                    Text("An image without cloud-init needs a display to sign in.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            if creator.template?.takesUserData == true {
                Section("User Data") {
                    LabeledContent {
                        HStack {
                            if creator.userData != nil {
                                Button("Remove") { creator.removeUserData() }
                                    .accessibilityIdentifier("creator.removeUserData")
                            }
                            Button("Choose…") { choosesUserData = true }
                                .accessibilityIdentifier("creator.chooseUserData")
                        }
                    } label: {
                        if let userData = creator.userData {
                            Text(verbatim: userData.name)
                            Text(CreationText.userData(userData.data.kind, compressed: userData.data.wasCompressed))
                        } else {
                            Text("None")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Problems(creator.problems(for: .userData))
                    Text(
                        "cloud-init applies it at the first boot with OSMates' account and agent; where both set a value, yours wins."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
            }

            Section("Account") {
                TextField("User Name", text: $creator.user)
                    .accessibilityIdentifier("creator.user")
                Problems(creator.problems(for: .user))
                if creator.template?.takesPassword == true {
                    SecureField("Password", text: $creator.password)
                        .textContentType(.newPassword)
                        .accessibilityIdentifier("creator.password")
                    Problems(creator.problems(for: .password))
                    SecureField("Confirm Password", text: $creator.passwordConfirmation)
                        .textContentType(.newPassword)
                        .accessibilityIdentifier("creator.confirmation")
                    Problems(creator.problems(for: .passwordConfirmation))
                    Text(passwordNote)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if creator.template?.system == .macOS {
                    Toggle(isOn: $creator.enablesRemoteLogin) {
                        Text("Remote Login (SSH)")
                        Text("Turns on SSH for `osmates ssh \(sshName)`.")
                    }
                }
                if creator.template?.system == .linux {
                    ForEach(keyChoices, id: \.self) { key in
                        Toggle(PublicKeys.label(of: key), isOn: keyBinding(key))
                    }
                    Button("Add Key…") { choosesKey = true }
                    Text(
                        "The account signs in with these SSH keys; it has no password. OSMates also gives the machine a key of its own, for `osmates ssh \(sshName)` and the library's Open in Terminal."
                    )
                    .font(.callout)
                    .foregroundStyle(.secondary)
                }
            }

            Section("Storage") {
                if let estimate = creator.estimate {
                    LabeledContent("Saved In", value: String(localized: "Machines on “\(estimate.volumeName)”"))
                    LabeledContent("Space Needed") {
                        Text(
                            "\(CreationText.bytes(estimate.needed)), \(CreationText.bytes(estimate.available)) available"
                        )
                        .foregroundStyle(estimate.isEnough ? Color.secondary : Color.red)
                    }
                    if !estimate.isEnough {
                        Label(
                            "Free \(CreationText.bytes(estimate.needed - estimate.available)) to create this machine.",
                            systemImage: "exclamationmark.circle"
                        )
                        .foregroundStyle(.red)
                    }
                } else if let failure = creator.estimateFailure {
                    LabeledContent {
                        Button("Try Again") { creator.measureAgain() }
                            .accessibilityIdentifier("creator.measureAgain")
                    } label: {
                        Label(
                            "OSMates could not measure the space it needs: \(Explanation(failure).description)",
                            systemImage: "exclamationmark.circle"
                        )
                        .foregroundStyle(.red)
                    }
                } else {
                    ProgressView("Measuring the space it needs…")
                        .controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
        .fileImporter(isPresented: $choosesFile, allowedContentTypes: fileTypes) { result in
            guard case .success(let url) = result else { return }
            open(url)
        }
        .fileImporter(isPresented: $choosesUserData, allowedContentTypes: [.data, .text]) { result in
            guard case .success(let url) = result else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            defer {
                if accessing { url.stopAccessingSecurityScopedResource() }
            }
            do {
                let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= GuestUserData.largestFile else {
                    creator.refuseOversizedUserData()
                    return
                }
                creator.chooseUserData(try Data(contentsOf: url), named: url.lastPathComponent)
            } catch {
                creator.failure = error
            }
        }
        .fileImporter(isPresented: $choosesKey, allowedContentTypes: [.data]) { result in
            guard case .success(let url) = result else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            defer {
                if accessing { url.stopAccessingSecurityScopedResource() }
            }
            if let key = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
                !key.isEmpty
            {
                addedKeys.append(key)
                creator.authorizedKeys.append(key)
            }
        }
    }

    @State private var addedKeys: [String] = []

    private var sshName: String {
        creator.name.isEmpty ? String(localized: "<name>") : creator.name
    }

    private var keyChoices: [String] {
        creator.availableKeys + addedKeys.filter { !creator.availableKeys.contains($0) }
    }

    private func keyBinding(_ key: String) -> Binding<Bool> {
        Binding {
            creator.authorizedKeys.contains(key)
        } set: { isOn in
            creator.authorizedKeys.removeAll { $0 == key }
            if isOn { creator.authorizedKeys.append(key) }
        }
    }

    private var passwordNote: String {
        creator.template?.system == .windows
            ? String(localized: "OSMates keeps the password in your Keychain, and types it to sign in.")
            : String(
                localized:
                    "OSMates keeps it in your Keychain, creates your account with it and uses it once to install its guest agent. An IPSW older than macOS 27 runs Setup Assistant instead."
            )
    }

    private var fileTypes: [UTType] {
        if creator.takesDiskImage { return [.diskImage, .data] }
        return [creator.template?.system == .windows ? ChosenFiles.iso : ChosenFiles.ipsw]
    }

    // osmatesd reads the chosen file through the descriptor the app hands it (ADR-0047).
    private func open(_ url: URL) {
        do {
            let file = try ChosenFiles.open(url)
            Task { await creator.chooseFile(file) }
        } catch {
            creator.failure = error
        }
    }

    // Steppers count whole gibibytes.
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

    private var disk: Binding<Int> {
        Binding {
            Int(creator.diskSize >> 30)
        } set: {
            creator.diskSize = UInt64($0) << 30
        }
    }

    private var diskRange: ClosedRange<Int> {
        Int((creator.minimumDiskSize + (1 << 30) - 1) >> 30)...Int(MachineConfiguration.maximumDiskSize >> 30)
    }

    // The template's presets, and this Mac's screen when the system's rule takes it.
    private var displays: [DisplaySpec?] {
        var displays = creator.presets.map(\.display)
        if let template = creator.template, let screen = NSScreen.main,
            let preset = DisplayPreset.screen(
                width: Int(screen.frame.width), height: Int(screen.frame.height),
                backingScale: Int(screen.backingScaleFactor), for: template),
            !displays.contains(preset.display)
        {
            displays.append(preset.display)
        }
        if !displays.contains(creator.display) {
            displays.append(creator.display)
        }
        return displays
    }
}

// A Linux machine's disk image: a file chosen or dropped, which osmatesd inspects, or an https URL with its checksum,
// which osmatesd may find beside it (ADR-0090).
private struct DiskImageSection: View {
    @Bindable var creator: MachineCreatorModel
    @Binding var choosesFile: Bool
    let open: (URL) -> Void

    var body: some View {
        Section("Image") {
            Picker("Image", selection: $creator.imageInput) {
                Text("File").tag(MachineCreatorModel.ImageInput.file)
                Text("URL").tag(MachineCreatorModel.ImageInput.url)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("creator.imageInput")
            switch creator.imageInput {
            case .file:
                LabeledContent {
                    Button("Choose…") { choosesFile = true }
                        .disabled(creator.isInspecting)
                        .accessibilityIdentifier("creator.chooseImage")
                } label: {
                    Text(creator.installationFile?.name ?? String(localized: "None"))
                        .foregroundStyle(creator.installationFile == nil ? .secondary : .primary)
                }
                .dropDestination(for: URL.self) { urls, _ in
                    guard let url = urls.first, url.isFileURL else { return false }
                    open(url)
                    return true
                }
                if creator.isInspecting {
                    ProgressView("Checking the image…")
                        .controlSize(.small)
                } else if let info = creator.imageInfo {
                    Text(CreationText.diskImage(info))
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("creator.imageInfo")
                } else if let problem = creator.imageProblem {
                    Label(problem, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
            case .url:
                TextField("URL", text: $creator.imageURL, prompt: Text(verbatim: "https://"))
                    .accessibilityIdentifier("creator.imageURL")
                TextField(
                    "Checksum", text: $creator.checksum,
                    prompt: Text("sha256:… or the URL of the vendor's checksum file")
                )
                .accessibilityIdentifier("creator.checksum")
                if let offer = creator.checksumOffer {
                    LabeledContent {
                        Button("Use") { creator.useOfferedChecksum() }
                            .accessibilityIdentifier("creator.useChecksum")
                    } label: {
                        Text("Found \(offer.lastPathComponent) beside the image")
                    }
                }
            }
            Problems(creator.problems(for: .image))
        }
    }
}

// The value sits before the arrows at the row's trailing edge, and VoiceOver reads it with its unit.
private struct ValueStepper: View {
    let title: LocalizedStringKey
    let value: String
    @Binding var count: Int
    let range: ClosedRange<Int>
    let step: Int
    let identifier: String

    init(
        _ title: LocalizedStringKey, value: String, count: Binding<Int>, in range: ClosedRange<Int>, step: Int = 1,
        identifier: String
    ) {
        self.title = title
        self.value = value
        _count = count
        self.range = range
        self.step = step
        self.identifier = identifier
    }

    var body: some View {
        LabeledContent(title) {
            HStack(spacing: 4) {
                Text(value)
                    .foregroundStyle(.primary)
                    .accessibilityHidden(true)
                Stepper(title, value: $count, in: range, step: step)
                    .labelsHidden()
                    .accessibilityValue(Text(value))
                    .accessibilityIdentifier(identifier)
            }
        }
    }
}

private struct Problems: View {
    let problems: [MachineRequestProblem]

    init(_ problems: [MachineRequestProblem]) {
        self.problems = problems
    }

    var body: some View {
        ForEach(problems, id: \.self) { problem in
            Label(
                CreationText.problem(problem),
                systemImage: problem.severity == .error ? "exclamationmark.circle" : "exclamationmark.triangle"
            )
            .font(.callout)
            .foregroundStyle(problem.severity == .error ? Color.red : Color.secondary)
        }
    }
}

// The chosen file's size. OSMates copies it first, and only then can check an IPSW's version and needs.
private struct FileInfoLine: View {
    let info: InstallationFileInfo
    let isRestoreImage: Bool

    var body: some View {
        Group {
            if isRestoreImage {
                Text(
                    "\(CreationText.bytes(info.size)), copied first. OSMates checks that this Mac can run it before it installs."
                )
            } else {
                Text("\(CreationText.bytes(info.size)), copied first.")
            }
        }
        .foregroundStyle(.secondary)
    }
}
