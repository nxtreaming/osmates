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
                DiskImageSection(creator: creator, choosesFile: $choosesFile) { open($0) }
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
                    .dropDestination(for: URL.self) { urls, _ in
                        guard let url = urls.first(where: \.isFileURL) else { return }
                        // A machine's folder is no installation file, and is not walked to be refused.
                        let opened = ChosenFiles.opened(url, as: [.iso, .ipsw])
                        Task { await creator.chooseDroppedFile(opened) }
                    }
                    .dropConfiguration { _ in .oneFile }
                    .accessibilityIdentifier("creator.fileRow")
                    if creator.template?.system == .windows {
                        Link("Download from Microsoft…", destination: OSMatesLink.windowsArm64Download.url)
                            .accessibilityIdentifier("creator.downloadWindows")
                    }
                    if creator.isInspecting {
                        ProgressView("Checking the file…")
                            .controlSize(.small)
                    } else if let info = creator.fileInfo {
                        FileInfoLine(info: info, isRestoreImage: creator.template?.source == .restoreImage)
                            .accessibilityIdentifier("creator.fileInfo")
                    }
                    Problems(creator.problems(for: .installationFile))
                    if let refusal = creator.fileRowRefusal {
                        Label(refusal.description, systemImage: "exclamationmark.circle")
                            .font(.callout)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("creator.fileRowRefusal")
                    }
                }
            }

            if creator.template?.system == .macOS {
                LanguageAndRegionSection(creator: creator)
            }
            if creator.template?.system == .windows, creator.windowsMedia != nil {
                WindowsSection(creator: creator)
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
                    Text(userDataNote)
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
                    Text(linuxAccountNote)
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

    private var userDataNote: String {
        creator.template?.isDesktop == true
            ? String(
                localized:
                    "cloud-init applies it at the first boot with OSMates' account and agent, before the desktop is installed; where both set a value, yours wins."
            )
            : String(
                localized:
                    "cloud-init applies it at the first boot with OSMates' account and agent; where both set a value, yours wins."
            )
    }

    // A desktop signs in by itself at its screen; SSH stays as on every library Linux machine (ADR-0136).
    private var linuxAccountNote: LocalizedStringKey {
        creator.template?.isDesktop == true
            ? "Signs in by itself at the screen; the account has no password. OSMates also gives the machine a key of its own, for `osmates ssh \(sshName)`."
            : "The account signs in with these SSH keys; it has no password. OSMates also gives the machine a key of its own, for `osmates ssh \(sshName)` and the library's Open in Terminal."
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
        return creator.choice?.fileKind.map { [ChosenFiles.type(of: $0)] } ?? []
    }

    // osmatesd reads the chosen file, or a disk image dropped, through the descriptor the app hands it (ADR-0047).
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
struct ValueStepper: View {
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

struct Problems: View {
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
            if let media = info.windows?.media {
                Text(verbatim: CreationText.windowsMedia(media, size: info.size))
            } else if info.windows != nil {
                EmptyView()
            } else if isRestoreImage {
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

// What a new macOS machine's set-up sets: each pop-up starts at This Mac's, which sends nothing (ADR-0125).
private struct LanguageAndRegionSection: View {
    @Bindable var creator: MachineCreatorModel

    var body: some View {
        let mac = creator.hostLocale
        Section {
            Picker("Language", selection: $creator.macLanguage) {
                Text(verbatim: CreationText.thisMacsLanguages(mac?.preferredLanguages ?? [])).tag(String?.none)
                Divider()
                ForEach(CreationText.byName(creator.macLanguageChoices, CreationText.language), id: \.self) { tag in
                    Text(verbatim: CreationText.language(tag)).tag(String?.some(tag))
                }
            }
            .accessibilityIdentifier("creator.macLanguage")
            Problems(creator.problems(for: .language))
            Picker("Region", selection: $creator.macRegion) {
                Text(verbatim: CreationText.thisMacsRegion(mac?.region)).tag(String?.none)
                Divider()
                ForEach(CreationText.byName(creator.macRegionChoices, CreationText.regionName), id: \.self) { code in
                    Text(verbatim: CreationText.regionName(code)).tag(String?.some(code))
                }
            }
            .accessibilityIdentifier("creator.macRegion")
            Problems(creator.problems(for: .region))
            // One submenu per area, as a Picker has none.
            LabeledContent("Time Zone") {
                let thisMacs = CreationText.thisMacsTimeZone(mac?.timeZone)
                Menu(creator.macTimeZone ?? thisMacs) {
                    Button(thisMacs) { creator.macTimeZone = nil }
                    Divider()
                    ForEach(creator.macTimeZoneAreas, id: \.area) { area in
                        Menu(area.area) {
                            ForEach(area.zones, id: \.self) { zone in
                                Button(zone) { creator.macTimeZone = zone }
                            }
                        }
                    }
                }
                .fixedSize()
            }
            .accessibilityIdentifier("creator.macTimeZone")
            Problems(creator.problems(for: .timeZone))
            Picker("Keyboard", selection: $creator.macKeyboard) {
                Text(verbatim: CreationText.thisMacsLayouts(mac?.keyboards ?? [])).tag(String?.none)
                Divider()
                ForEach(creator.macKeyboardChoices, id: \.id) { layout in
                    Text(verbatim: layout.name ?? layout.id).tag(String?.some(layout.id))
                }
            }
            .accessibilityIdentifier("creator.macKeyboard")
            Problems(creator.problems(for: .keyboard))
        } header: {
            Text("Language & Region")
        } footer: {
            Text("Starts at this Mac's settings. An IPSW older than macOS 27 asks in Setup Assistant.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

// What Windows installs: the edition and product key, the language, region, keyboards and time zone, each starting at
// the ISO's and this Mac's (ADR-0115).
private struct WindowsSection: View {
    @Bindable var creator: MachineCreatorModel

    var body: some View {
        Section {
            Picker("Edition", selection: $creator.edition) {
                ForEach(creator.editions, id: \.editionID) { choice in
                    Text(verbatim: CreationText.edition(choice)).tag(String?.some(choice.editionID))
                }
            }
            .accessibilityIdentifier("creator.edition")
            if let chosen = creator.chosenEdition, chosen.isUpgrade {
                Text(
                    "Windows 11 Pro installs, and its first sign-in upgrades it to \(chosen.name) with Microsoft's setup key, which activates nothing. Enter a product key for it in Settings > System > Activation once Windows runs."
                )
                .font(.callout)
                .foregroundStyle(.secondary)
            }
            Problems(creator.problems(for: .edition))
            if creator.takesProductKey {
                TextField(
                    "Product Key", text: $creator.productKey,
                    prompt: Text(creator.needsProductKey ? "Required" : "Optional")
                )
                .accessibilityIdentifier("creator.productKey")
                Problems(creator.problems(for: .productKey))
            }
            if creator.languages.count > 1 {
                Picker("Language", selection: $creator.language) {
                    ForEach(creator.languages, id: \.self) { tag in
                        Text(verbatim: CreationText.language(tag)).tag(String?.some(tag))
                    }
                }
                .accessibilityIdentifier("creator.language")
            } else {
                LabeledContent("Language", value: CreationText.language(creator.language ?? ""))
                    .accessibilityIdentifier("creator.language")
            }
            Problems(creator.problems(for: .language))
            Picker("Region", selection: $creator.region) {
                ForEach(creator.regions, id: \.self) { tag in
                    Text(verbatim: CreationText.region(tag)).tag(tag)
                }
            }
            .accessibilityIdentifier("creator.region")
            if let reason = CreationText.regionReason(creator.regionSource) {
                Text(verbatim: reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Problems(creator.problems(for: .region))
            Picker("Keyboard", selection: $creator.keyboard) {
                Text("This Mac's Keyboards (\(CreationText.keyboards(creator.macKeyboards)))")
                    .tag(MachineCreatorModel.KeyboardChoice.mac)
                Divider()
                ForEach(WindowsKeyboards.all, id: \.identifier) { keyboard in
                    Text(verbatim: keyboard.name).tag(MachineCreatorModel.KeyboardChoice.single(keyboard.identifier))
                }
            }
            .accessibilityIdentifier("creator.keyboard")
            if case .single(let identifier) = creator.keyboard,
                WindowsKeyboards.keyboard(identifier)?.isASCIICapable == false
            {
                Text("US comes first, so that OSMates can type the password at the sign-in screen.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Problems(creator.problems(for: .keyboard))
            Picker("Time Zone", selection: $creator.timeZone) {
                ForEach(creator.timeZones, id: \.self) { zone in
                    Text(verbatim: zone).tag(zone)
                }
            }
            .accessibilityIdentifier("creator.timeZone")
            if let reason = CreationText.timeZoneReason(creator.timeZoneSource) {
                Text(verbatim: reason)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Problems(creator.problems(for: .timeZone))
        } header: {
            Text("Windows")
        } footer: {
            Text(
                "Region, keyboards and time zone start at this Mac's settings. Another display language needs Microsoft's ISO in that language."
            )
            .font(.callout)
            .foregroundStyle(.secondary)
        }
    }
}
