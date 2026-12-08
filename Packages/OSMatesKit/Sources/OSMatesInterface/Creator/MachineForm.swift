import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// Errors keep Create disabled; warnings do not (ADR-0047).
struct MachineForm: View {
    @Bindable var creator: MachineCreatorModel
    let host: CreatorHost
    @State private var choosesFile = false
    @State private var choosesKey = false
    @State private var choosesUserData = false
    @FocusState private var focusesName: Bool

    var body: some View {
        Form {
            if let template = creator.chosenTemplate {
                NameSection(creator: creator, isFocused: $focusesName)
                TemplateSection(template: template)
                if creator.offersTemplateIdentity {
                    TemplateIdentitySection(creator: creator)
                }
            } else if let image = creator.chosenImage {
                NameSection(creator: creator, isFocused: $focusesName)
                ImageSection(image: image, progress: creator.pullProgress)
            } else if creator.isImport {
                importSections
            } else {
                if let draft = creator.draft {
                    DraftSection(draft: draft)
                }
                NameSection(creator: creator, isFocused: $focusesName)
                if let kind = creator.formFileKind {
                    InstallationFileSection(creator: creator, host: host, kind: kind, choosesFile: $choosesFile)
                }
                if creator.template?.system == .windows, creator.windowsMedia != nil {
                    WindowsSection(creator: creator)
                }
                if creator.template?.system == .macOS {
                    MacOSSection(creator: creator)
                }
                if creator.template?.system == .linux, creator.template?.takesLocale == true {
                    LinuxSection(creator: creator)
                }
                AccountSection(creator: creator, choosesKey: $choosesKey)
                ResourcesSection(creator: creator)
                DisplaySection(creator: creator, screen: host.screen)
                if creator.takesAcceleratedGraphics {
                    GraphicsSection(creator: creator)
                }
                StorageSection(creator: creator)
                if creator.template?.takesEngineChoice == true {
                    EngineSection(creator: creator)
                }
                NetworkAccessChoiceSection(creator: creator)
                SharesChoiceSection(creator: creator)
                if creator.engineTemplate?.takesSecureBoot == true {
                    SecureBootSection(creator: creator)
                }
                if creator.template?.takesUserData == true {
                    AdvancedSection(creator: creator, choosesUserData: $choosesUserData)
                }
            }
        }
        .formStyle(.grouped)
        .disabled(creator.isCreating)
        // Asked here once, since a grouped Form runs a row's onAppear again as it scrolls back in.
        .onAppear {
            if creator.chosenTemplate != nil || creator.chosenImage != nil || !creator.isImport
                || creator.importSurvey != nil
            {
                focusesName = true
            }
        }
        .fileImporter(isPresented: $choosesFile, allowedContentTypes: fileTypes) { result in
            guard case .success(let url) = result, let kind = creator.formFileKind else { return }
            let opened = host.opened(url, [kind])
            Task { await creator.chooseFile(opened) }
        }
        .fileImporter(isPresented: $choosesKey, allowedContentTypes: [.data]) { result in
            guard case .success(let url) = result, let line = host.publicKey(url) else { return }
            creator.addKey(line)
        }
        .fileImporter(isPresented: $choosesUserData, allowedContentTypes: [.data, .text]) { result in
            guard case .success(let url) = result else { return }
            do {
                if let data = try host.userData(url) {
                    creator.chooseUserData(data, named: url.lastPathComponent)
                } else {
                    creator.refuseOversizedUserData()
                }
            } catch {
                creator.failure = error
            }
        }
    }

    // The name comes with the machine osmatesd reads (ADR-0117).
    @ViewBuilder private var importSections: some View {
        if let survey = creator.importSurvey {
            NameSection(creator: creator, isFocused: $focusesName)
            ImportSourceSection(creator: creator, host: host)
            ImportAccountSection(creator: creator, system: survey.system)
            ResourcesSection(creator: creator, survey: survey)
            PreparationSection(creator: creator, host: host, survey: survey)
            IdentitySection(creator: creator, survey: survey)
            if !survey.otherDisks.isEmpty {
                OtherDisksSection(creator: creator, survey: survey)
            }
            StaysBehindSection(survey: survey)
        } else {
            ImportSourceSection(creator: creator, host: host)
            PreparationSection(creator: creator, host: host, survey: nil)
        }
    }

    private var fileTypes: [UTType] {
        guard let kind = creator.formFileKind else { return [] }
        return kind == .diskImage ? [.diskImage, .data] : [kind.contentType]
    }
}

private struct NameSection: View {
    @Bindable var creator: MachineCreatorModel
    let isFocused: FocusState<Bool>.Binding

    var body: some View {
        Section {
            TextField(text: $creator.name, prompt: Text("Required", bundle: .module)) {
                Text("Name", bundle: .module)
            }
            .focused(isFocused)
            .accessibilityIdentifier("creator.name")
            ProblemLabels(creator.problems(for: .name))
            // The host name follows the name until the person types one; emptied, it follows the name again (ADR-0235).
            TextField(
                text: Binding(get: { creator.hostName }, set: { creator.editHostName($0) }),
                prompt: Text("Lowercase letters, digits and hyphens", bundle: .module)
            ) {
                Text("Host Name", bundle: .module)
            }
            .accessibilityIdentifier("creator.hostName")
            ProblemLabels(creator.problems(for: .hostName))
        } header: {
            if let template = creator.chosenTemplate {
                Text(verbatim: CreatorWords.formTitle(of: template))
            } else if let image = creator.chosenImage {
                Text(verbatim: CreatorWords.formTitle(of: image))
            } else if let choice = creator.choice {
                Text(verbatim: CreatorWords.formTitle(of: choice))
            }
        } footer: {
            Text(
                verbatim: CreatorWords.hostNameFooter(
                    system: creator.system, hostName: creator.hostName, namesWindowsPC: creator.namesWindowsPC)
            )
            .foregroundStyle(.primary)
        }
    }
}

// What the new machine takes from the template: its system, disk and settings, at once and without copying the disk
// (ADR-0161).
private struct TemplateSection: View {
    let template: TemplateMachine

    var body: some View {
        Section {
            LabeledContent {
                Text(verbatim: LibraryWords.system(template.operatingSystem))
                    .foregroundStyle(.primary)
            } label: {
                Text("System", bundle: .module)
            }
            LabeledContent {
                Text(verbatim: Formats.size(template.diskSize))
                    .foregroundStyle(.primary)
            } label: {
                Text("Disk", bundle: .module)
            }
            LabeledContent {
                Text(verbatim: Formats.precise(template.since))
                    .foregroundStyle(.primary)
            } label: {
                Text("Template Since", bundle: .module)
            }
        } footer: {
            Text(
                "The new machine starts as the template is, with its settings, and shares its disk until either writes.",
                bundle: .module
            )
            .foregroundStyle(.primary)
        }
    }
}

// What the organization's image is, by its digest; the machine is made once its pull is checked (ADR-0197).
private struct ImageSection: View {
    let image: OrganizationImage
    let progress: JobProgress?

    var body: some View {
        Section {
            LabeledContent {
                Text(verbatim: image.repository + ":" + image.tag)
                    .foregroundStyle(.primary)
            } label: {
                Text("Image", bundle: .module)
            }
            LabeledContent {
                Text(verbatim: image.digest)
                    .monospaced()
                    .textSelection(.enabled)
                    .foregroundStyle(.primary)
            } label: {
                Text("Digest", bundle: .module)
            }
            if let publisher = image.publisher {
                LabeledContent {
                    Text(verbatim: publisher)
                        .foregroundStyle(.primary)
                } label: {
                    Text("Published By", bundle: .module)
                }
            }
            if let signature = CreatorWords.signature(of: image) {
                LabeledContent {
                    Text(verbatim: signature)
                        .foregroundStyle(.primary)
                } label: {
                    Text("Signature", bundle: .module)
                }
            }
            LabeledContent {
                Text(verbatim: LibraryWords.system(image.operatingSystem))
                    .foregroundStyle(.primary)
            } label: {
                Text("System", bundle: .module)
            }
            if image.template == nil {
                LabeledContent {
                    Text(verbatim: Formats.size(image.size))
                        .foregroundStyle(.primary)
                } label: {
                    Text("Download", bundle: .module)
                }
            }
            if let progress {
                ProgressView(value: progress.fraction ?? 0) {
                    Text(verbatim: progress.message.description)
                }
                .accessibilityIdentifier("creator.image.progress")
            }
        } footer: {
            if image.template == nil {
                Text(
                    "The image is downloaded and checked against its digest before the machine appears.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
            } else {
                Text("This image is in the library already, so the machine is made at once.", bundle: .module)
                    .foregroundStyle(.primary)
            }
        }
    }
}

// A macOS template's new machine keeps the template's machine identifier only when asked: only one machine with it
// runs at a time (ADR-0176).
private struct TemplateIdentitySection: View {
    @Bindable var creator: MachineCreatorModel

    var body: some View {
        Section {
            Picker(selection: $creator.templateIdentity) {
                Text("New Identity", bundle: .module).tag(MachineCreatorModel.IdentityChoice.new)
                Text("Keep Its Identifier", bundle: .module).tag(MachineCreatorModel.IdentityChoice.keep)
            } label: {
                Text("Identity", bundle: .module)
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            .accessibilityIdentifier("creator.template.identity")
        } header: {
            Text("Identity", bundle: .module)
        } footer: {
            if let note = creator.templateIdentityNote {
                Text(verbatim: note)
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("creator.template.identityNote")
            }
        }
    }
}

// osmatesd reads the file through the descriptor the app hands it (ADR-0047, ADR-0090, ADR-0115).
private struct InstallationFileSection: View {
    @Bindable var creator: MachineCreatorModel
    let host: CreatorHost
    let kind: InstallationFileKind
    @Binding var choosesFile: Bool

    var body: some View {
        Section {
            if kind == .diskImage {
                Picker(selection: $creator.imageInput) {
                    Text("File", bundle: .module).tag(MachineCreatorModel.ImageInput.file)
                    Text("URL", bundle: .module).tag(MachineCreatorModel.ImageInput.url)
                } label: {
                    Text("Source", bundle: .module)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("creator.imageInput")
            }
            if kind == .diskImage, creator.imageInput == .url {
                ImageURLRows(creator: creator)
            } else {
                fileRows
            }
            ProblemLabels(creator.problems(for: .installationFile) + creator.problems(for: .image))
            if creator.offersWindowsDownload {
                Link(destination: OSMatesLink.windowsArm64Download.url) {
                    Text("Download from Microsoft", bundle: .module)
                }
                .accessibilityIdentifier("creator.downloadWindows")
            }
        } header: {
            kind == .diskImage ? Text("Disk Image", bundle: .module) : Text("Installation File", bundle: .module)
        } footer: {
            // Nothing answers its installer, whose own questions make the account (ADR-0204).
            if creator.template?.needsDisc == true {
                Text(
                    "Install the system in the machine’s window. Its installer makes the account and its password.",
                    bundle: .module
                )
                .foregroundStyle(.primary)
            }
        }
    }

    @ViewBuilder private var fileRows: some View {
        LabeledContent {
            Button {
                choosesFile = true
            } label: {
                Text("Choose…", bundle: .module)
            }
            .disabled(creator.isInspecting)
            .accessibilityIdentifier("creator.chooseFile")
        } label: {
            if let file = creator.installationFile {
                Text(verbatim: file.name)
            } else {
                Text("None", bundle: .module)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            host.tookDrop(urls, "creator.fileRow")
            guard let url = urls.first(where: \.isFileURL) else { return }
            // A machine's folder is no installation file, and is not walked to be refused.
            let opened = host.opened(url, [kind])
            Task { await creator.chooseFile(opened) }
        }
        .dropConfiguration { _ in .oneFile }
        // A row's identifier would otherwise replace its Choose button's (ADR-0047 point 16).
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("creator.fileRow")
        if creator.isInspecting {
            ProgressView {
                kind == .diskImage
                    ? Text("Checking the image…", bundle: .module) : Text("Checking the file…", bundle: .module)
            }
            .controlSize(.small)
        } else if let info = fileInfo {
            Text(verbatim: info)
                .accessibilityIdentifier("creator.fileInfo")
        }
        if let problem = creator.imageProblem {
            ProblemLabel(problem, severity: .error)
        }
        if let refusal = creator.fileRowRefusal {
            ExplanationView(refusal)
                .accessibilityIdentifier("creator.fileRowRefusal")
        }
    }

    private var fileInfo: String? {
        if let image = creator.imageInfo { return CreatorWords.diskImage(image) }
        guard let info = creator.fileInfo else { return nil }
        if let media = info.windows?.media { return CreatorWords.windowsMedia(media, size: info.size) }
        if info.windows != nil { return nil }
        if creator.template?.needsDisc == true {
            return creator.copiesDisc ? CreatorWords.copiedIn(info.size) : CreatorWords.readInPlace(info.size)
        }
        return CreatorWords.copiedFirst(info.size, restoreImage: kind == .ipsw)
    }
}

// An https URL osmatesd downloads and checks against the checksum before it makes the machine; it offers a checksum
// file it finds beside the image, which the person checks is the vendor's (ADR-0090).
private struct ImageURLRows: View {
    @Bindable var creator: MachineCreatorModel

    var body: some View {
        TextField(text: $creator.imageURL, prompt: Text(verbatim: "https://")) {
            Text("URL", bundle: .module)
        }
        .accessibilityIdentifier("creator.imageURL")
        TextField(
            text: $creator.checksum,
            prompt: Text("sha256:… or the URL of the checksum file", bundle: .module)
        ) {
            Text("Checksum", bundle: .module)
        }
        .accessibilityIdentifier("creator.checksum")
        if let offer = creator.checksumOffer {
            LabeledContent {
                Button {
                    creator.useOfferedChecksum()
                } label: {
                    Text("Use Checksum File", bundle: .module)
                }
                .accessibilityIdentifier("creator.useChecksum")
            } label: {
                Text("Found “\(offer.lastPathComponent)” beside the image", bundle: .module)
                Text("Check that it is the vendor’s.", bundle: .module)
                    .foregroundStyle(.primary)
            }
        }
        Text(
            "OSMates downloads the image and checks it against the checksum before it makes the machine.",
            bundle: .module
        )
        .foregroundStyle(.primary)
    }
}

// Each choice starts at the ISO's and this Mac's (ADR-0115).
private struct WindowsSection: View {
    @Bindable var creator: MachineCreatorModel

    var body: some View {
        Section {
            Picker(selection: $creator.edition) {
                ForEach(creator.editions, id: \.editionID) { choice in
                    Text(verbatim: CreatorWords.edition(choice)).tag(String?.some(choice.editionID))
                }
            } label: {
                Text("Edition", bundle: .module)
            }
            .accessibilityIdentifier("creator.edition")
            if let chosen = creator.chosenEdition, chosen.isUpgrade {
                Text(
                    "Windows 11 Pro installs, and its first sign-in upgrades it to \(chosen.name) with Microsoft's setup key, which activates nothing. Enter a product key for it in Settings > System > Activation once Windows runs.",
                    bundle: .module)
            }
            ProblemLabels(creator.problems(for: .edition))
            if creator.takesProductKey {
                TextField(
                    text: $creator.productKey,
                    prompt: creator.needsProductKey
                        ? Text("Required", bundle: .module) : Text("Optional", bundle: .module)
                ) {
                    Text("Product Key", bundle: .module)
                }
                .accessibilityIdentifier("creator.productKey")
                ProblemLabels(creator.problems(for: .productKey))
            }
            if creator.languages.count > 1 {
                Picker(selection: $creator.language) {
                    ForEach(creator.languages, id: \.self) { tag in
                        Text(verbatim: CreatorWords.language(tag)).tag(String?.some(tag))
                    }
                } label: {
                    Text("Language", bundle: .module)
                }
                .accessibilityIdentifier("creator.language")
            } else {
                ReadableRow(Text("Language", bundle: .module)) {
                    Text(verbatim: CreatorWords.language(creator.language ?? ""))
                }
                .accessibilityIdentifier("creator.language")
            }
            ProblemLabels(creator.problems(for: .language))
            Picker(selection: $creator.region) {
                ForEach(creator.regions, id: \.self) { tag in
                    Text(verbatim: CreatorWords.region(tag)).tag(tag)
                }
            } label: {
                Text("Region", bundle: .module)
            }
            .accessibilityIdentifier("creator.region")
            if let reason = CreatorWords.regionReason(creator.regionSource) {
                Text(verbatim: reason)
            }
            ProblemLabels(creator.problems(for: .region))
            Picker(selection: $creator.keyboard) {
                Text("This Mac's Keyboards (\(CreatorWords.keyboards(creator.macKeyboards)))", bundle: .module)
                    .tag(MachineCreatorModel.KeyboardChoice.mac)
                Divider()
                ForEach(WindowsKeyboards.all, id: \.identifier) { keyboard in
                    Text(verbatim: keyboard.name).tag(MachineCreatorModel.KeyboardChoice.single(keyboard.identifier))
                }
            } label: {
                Text("Keyboard", bundle: .module)
            }
            .accessibilityIdentifier("creator.keyboard")
            if case .single(let identifier) = creator.keyboard,
                WindowsKeyboards.keyboard(identifier)?.isASCIICapable == false
            {
                Text("US comes first, so that OSMates can type the password at the sign-in screen.", bundle: .module)
            }
            ProblemLabels(creator.problems(for: .keyboard))
            Picker(selection: $creator.timeZone) {
                ForEach(creator.timeZones, id: \.self) { zone in
                    Text(verbatim: zone).tag(zone)
                }
            } label: {
                Text("Time Zone", bundle: .module)
            }
            .accessibilityIdentifier("creator.timeZone")
            if let reason = CreatorWords.timeZoneReason(creator.timeZoneSource) {
                Text(verbatim: reason)
            }
            ProblemLabels(creator.problems(for: .timeZone))
        } header: {
            Text("Windows", bundle: .module)
        } footer: {
            Text(
                "Region, keyboards and time zone start at this Mac's settings. Another display language needs Microsoft's ISO in that language.",
                bundle: .module
            )
            .foregroundStyle(.primary)
        }
    }
}

// Each pop-up starts at This Mac's, which sends nothing (ADR-0125); a Mac older than macOS 27 sets none (ADR-0221).
private struct MacOSSection: View {
    @Bindable var creator: MachineCreatorModel

    var body: some View {
        let mac = creator.hostLocale
        Section {
            Picker(selection: $creator.macLanguage) {
                Text(verbatim: CreatorWords.thisMacsLanguages(mac?.preferredLanguages ?? [])).tag(String?.none)
                Divider()
                ForEach(CreatorWords.byName(creator.macLanguageChoices, CreatorWords.language), id: \.self) { tag in
                    Text(verbatim: CreatorWords.language(tag)).tag(String?.some(tag))
                }
            } label: {
                Text("Language", bundle: .module)
            }
            .accessibilityIdentifier("creator.macLanguage")
            ProblemLabels(creator.problems(for: .language))
            Picker(selection: $creator.macRegion) {
                Text(verbatim: CreatorWords.thisMacsRegion(mac?.region)).tag(String?.none)
                Divider()
                ForEach(CreatorWords.byName(creator.macRegionChoices, CreatorWords.regionName), id: \.self) { code in
                    Text(verbatim: CreatorWords.regionName(code)).tag(String?.some(code))
                }
            } label: {
                Text("Region", bundle: .module)
            }
            .accessibilityIdentifier("creator.macRegion")
            ProblemLabels(creator.problems(for: .region))
            Picker(selection: $creator.macTimeZone) {
                Text(verbatim: CreatorWords.thisMacsTimeZone(mac?.timeZone)).tag(String?.none)
                ForEach(creator.macTimeZoneAreas, id: \.area) { area in
                    Section(area.area) {
                        ForEach(area.zones, id: \.self) { zone in
                            Text(verbatim: CreatorWords.zone(zone, in: area.area)).tag(String?.some(zone))
                        }
                    }
                }
            } label: {
                Text("Time Zone", bundle: .module)
            }
            .accessibilityIdentifier("creator.macTimeZone")
            ProblemLabels(creator.problems(for: .timeZone))
            Picker(selection: $creator.macKeyboard) {
                Text(verbatim: CreatorWords.thisMacsLayouts(mac?.keyboards ?? [])).tag(String?.none)
                Divider()
                ForEach(creator.macKeyboardChoices, id: \.id) { layout in
                    Text(verbatim: layout.name ?? layout.id).tag(String?.some(layout.id))
                }
            } label: {
                Text("Keyboard", bundle: .module)
            }
            .accessibilityIdentifier("creator.macKeyboard")
            ProblemLabels(creator.problems(for: .keyboard))
        } header: {
            Text("Language & Region", bundle: .module)
        } footer: {
            Group {
                if creator.setsUpMacOS {
                    Text(
                        "Starts at this Mac's settings. An IPSW older than macOS 27 asks in Setup Assistant.",
                        bundle: .module)
                } else {
                    Text(
                        "macOS asks for these in Setup Assistant. OSMates sets them up on a Mac with macOS 27 or later.",
                        bundle: .module)
                }
            }
            .foregroundStyle(.primary)
        }
        .disabled(!creator.setsUpMacOS)
    }
}

// Each pop-up starts at This Mac's, which sends nothing; cloud-init sets them at the first boot (ADR-0165).
private struct LinuxSection: View {
    @Bindable var creator: MachineCreatorModel

    var body: some View {
        let mac = creator.hostLocale
        let defaults = creator.linuxDefaults
        Section {
            Picker(selection: $creator.linuxLanguage) {
                Text(verbatim: CreatorWords.thisMacsLinuxLocale(defaults)).tag(String?.none)
                Divider()
                ForEach(CreatorWords.byName(creator.linuxLanguageChoices, CreatorWords.language), id: \.self) { code in
                    Text(verbatim: CreatorWords.language(code)).tag(String?.some(code))
                }
            } label: {
                Text("Language", bundle: .module)
            }
            .accessibilityIdentifier("creator.linuxLanguage")
            if creator.linuxLanguage == nil, creator.linuxRegion == nil,
                let reason = CreatorWords.linuxLocaleReason(defaults)
            {
                Text(verbatim: reason)
            }
            ProblemLabels(creator.problems(for: .language))
            Picker(selection: $creator.linuxRegion) {
                Text(verbatim: CreatorWords.thisMacsRegion(mac?.region)).tag(String?.none)
                Divider()
                ForEach(CreatorWords.byName(creator.macRegionChoices, CreatorWords.regionName), id: \.self) { code in
                    Text(verbatim: CreatorWords.regionName(code)).tag(String?.some(code))
                }
            } label: {
                Text("Region", bundle: .module)
            }
            .accessibilityIdentifier("creator.linuxRegion")
            ProblemLabels(creator.problems(for: .region))
            Picker(selection: $creator.linuxTimeZone) {
                Text(verbatim: CreatorWords.thisMacsTimeZone(mac?.timeZone)).tag(String?.none)
                ForEach(creator.macTimeZoneAreas, id: \.area) { area in
                    Section(area.area) {
                        ForEach(area.zones, id: \.self) { zone in
                            Text(verbatim: CreatorWords.zone(zone, in: area.area)).tag(String?.some(zone))
                        }
                    }
                }
            } label: {
                Text("Time Zone", bundle: .module)
            }
            .accessibilityIdentifier("creator.linuxTimeZone")
            ProblemLabels(creator.problems(for: .timeZone))
            Picker(selection: $creator.linuxKeyboard) {
                Text(verbatim: CreatorWords.thisMacsLinuxLayouts(defaults?.keyboards ?? [])).tag(String?.none)
                Divider()
                ForEach(creator.linuxKeyboardChoices, id: \.layout) { choice in
                    Text(verbatim: choice.name).tag(String?.some(choice.layout))
                }
            } label: {
                Text("Keyboard", bundle: .module)
            }
            .accessibilityIdentifier("creator.linuxKeyboard")
            ProblemLabels(creator.problems(for: .keyboard))
        } header: {
            Text("Language & Region", bundle: .module)
        } footer: {
            Text(
                "Starts at this Mac's settings. User data that sets locale, timezone or keyboard wins over these.",
                bundle: .module
            )
            .foregroundStyle(.primary)
        }
    }
}

private struct AccountSection: View {
    @Bindable var creator: MachineCreatorModel
    @Binding var choosesKey: Bool

    var body: some View {
        Section {
            TextField(text: $creator.user) {
                Text("User Name", bundle: .module)
            }
            .accessibilityIdentifier("creator.user")
            ProblemLabels(creator.problems(for: .user))
            if let template = creator.template, creator.takesPassword {
                PasswordFields(creator: creator, prompt: passwordPrompt(template))
                Text(passwordNote)
            } else if creator.template?.system == .macOS {
                ProblemLabel(CreatorWords.needsMacOS(.macGuestProvisioning), severity: .warning)
                    .accessibilityIdentifier("creator.macSetUpNote")
                Text(
                    "macOS asks for the account in Setup Assistant, and you install the guest agent from My Shared Files in the machine.",
                    bundle: .module)
            }
            if creator.template?.system == .macOS {
                Toggle(isOn: $creator.enablesRemoteLogin) {
                    Text("Remote Login", bundle: .module)
                    Text("Turns on SSH, which Open in Terminal and the command line use.", bundle: .module)
                        .foregroundStyle(.primary)
                }
                .accessibilityIdentifier("creator.remoteLogin")
            }
        } header: {
            Text("Account", bundle: .module)
        }
        if creator.template?.takesAuthorizedKeys == true {
            Section {
                ForEach(creator.keyChoices) { key in
                    Toggle(
                        isOn: Binding {
                            creator.chosenKeys.contains(key.id)
                        } set: {
                            creator.choose(key: key.id, $0)
                        }
                    ) {
                        Text(verbatim: key.label)
                        if let options = key.options {
                            Text(verbatim: options)
                                .foregroundStyle(.primary)
                        }
                    }
                    .accessibilityIdentifier("creator.key")
                }
                Button {
                    choosesKey = true
                } label: {
                    Text("Add Key…", bundle: .module)
                }
                .accessibilityIdentifier("creator.addKey")
            } header: {
                Text("Public Keys", bundle: .module)
            } footer: {
                linuxAccountNote
                    .foregroundStyle(.primary)
            }
        }
    }

    // SSH takes keys alone on every library Linux machine (ADR-0056, ADR-0215).
    private var linuxAccountNote: Text {
        Text(
            "SSH takes keys, never the password: these, and a key OSMates gives the machine for Open in Terminal and the command line.",
            bundle: .module)
    }

    // A Linux server's password is optional, as a product key is.
    private func passwordPrompt(_ template: MachineTemplate) -> Text? {
        guard template.system == .linux else { return nil }
        return template.needsPassword ? Text("Required", bundle: .module) : Text("Optional", bundle: .module)
    }

    // A Linux desktop still signs in by itself, and OSMates keeps no Linux password (ADR-0215).
    private var passwordNote: String {
        switch creator.template {
        case let template? where template.system == .windows:
            String(localized: "OSMates keeps the password in your Keychain, and types it to sign in.", bundle: .module)
        case let template? where template.system == .linux && template.needsPassword:
            String(
                localized:
                    "The desktop signs in by itself at each start. The password unlocks its screen and answers admin prompts, and OSMates doesn’t keep it.",
                bundle: .module)
        case let template? where template.system == .linux:
            String(
                localized:
                    "The password signs in at the console and answers admin prompts, and OSMates doesn’t keep it.",
                bundle: .module)
        default:
            String(
                localized:
                    "OSMates keeps it in your Keychain, creates your account with it and uses it once to install its guest agent. An IPSW older than macOS 27 runs Setup Assistant instead.",
                bundle: .module)
        }
    }
}

struct PasswordFields: View {
    @Bindable var creator: MachineCreatorModel
    var contentType: NSTextContentType = .newPassword
    var prompt: Text?

    var body: some View {
        SecureField(text: $creator.password, prompt: prompt) {
            Text("Password", bundle: .module)
        }
        .textContentType(contentType)
        .accessibilityIdentifier("creator.password")
        ProblemLabels(creator.problems(for: .password))
        SecureField(text: $creator.passwordConfirmation) {
            Text("Verify", bundle: .module)
        }
        .textContentType(contentType)
        .accessibilityIdentifier("creator.confirmation")
        ProblemLabels(creator.problems(for: .passwordConfirmation))
    }
}

// An import's disk is the one it brings.
struct ResourcesSection: View {
    @Bindable var creator: MachineCreatorModel
    var survey: ImportSurvey?

    var body: some View {
        Section {
            ResourceField(Text("CPUs", bundle: .module), processors: $creator.cpuCount, in: creator.cpuRange)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("creator.cpus")
            ProblemLabels(creator.problems(for: .cpuCount))
            if survey != nil, let note = creator.importCPUCountNote {
                Text(verbatim: note)
                    .accessibilityIdentifier("creator.import.cpus")
            }
            ResourceField(Text("Memory", bundle: .module), size: $creator.memorySize, in: creator.memoryRange)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("creator.memory")
            ProblemLabels(creator.problems(for: .memorySize))
            if let survey {
                ReadableRow(Text("Disk", bundle: .module)) {
                    if let size = survey.disk.virtualSize {
                        Text(verbatim: Formats.size(size))
                    } else {
                        Text("Known once converted", bundle: .module)
                    }
                }
            } else {
                ResourceField(
                    Text("Disk", bundle: .module), size: $creator.diskSize,
                    in: creator.minimumDiskSize...MachineConfiguration.maximumDiskSize, step: 8 << 30
                )
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("creator.disk")
                ProblemLabels(creator.problems(for: .diskSize))
            }
        } header: {
            Text("Resources", bundle: .module)
        }
    }
}

private struct DisplaySection: View {
    @Bindable var creator: MachineCreatorModel
    let screen: CreatorHost.Screen?

    var body: some View {
        Section {
            Picker(selection: $creator.display) {
                ForEach(displays, id: \.self) { display in
                    Text(verbatim: CreatorWords.display(display)).tag(display)
                }
            } label: {
                Text("Display", bundle: .module)
            }
            .accessibilityIdentifier("creator.display")
            ProblemLabels(creator.problems(for: .display))
            if creator.takesDiskImage, creator.display == nil {
                ProblemLabel(
                    String(localized: "An image without cloud-init needs a display to sign in.", bundle: .module),
                    severity: .warning)
            }
        }
    }

    private var displays: [DisplaySpec?] {
        var displays = creator.presets.map(\.display)
        if let template = creator.template, let screen,
            let preset = DisplayPreset.screen(
                width: screen.width, height: screen.height, backingScale: screen.backingScale, for: template),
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

// The only place to choose an engine: a machine never changes it (ADR-0187). The template's own comes first and
// stands for no choice (ADR-0223).
private struct EngineSection: View {
    @Bindable var creator: MachineCreatorModel

    var body: some View {
        Section {
            Picker(selection: $creator.engine) {
                ForEach(creator.template?.engines ?? [], id: \.self) { engine in
                    Text(verbatim: LibraryWords.engine(engine))
                        .tag(engine == creator.template?.engine ? VirtualMachineEngineKind?.none : engine)
                }
            } label: {
                Text("Engine", bundle: .module)
            }
            .accessibilityIdentifier("creator.engine")
            ProblemLabels(creator.problems(for: .engine))
        } footer: {
            if let note = creator.engineFacts.flatMap(LibraryWords.engineNote) {
                Text(verbatim: note)
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("creator.engineNote")
            }
        }
    }
}

// Automatic sends nothing: osmatesd decides from the loader's signers, which it reads when it unpacks the image; a
// handed image's inspection reads them before (ADR-0167).
private struct SecureBootSection: View {
    @Bindable var creator: MachineCreatorModel

    var body: some View {
        Section {
            Picker(selection: creator.offersSecureBoot ? $creator.secureBoot : .constant(Bool?.some(false))) {
                Text("Automatic", bundle: .module).tag(Bool?.none)
                Divider()
                Text("On", bundle: .module).tag(Bool?.some(true))
                Text("Off", bundle: .module).tag(Bool?.some(false))
            } label: {
                Text("Secure Boot", bundle: .module)
            }
            .disabled(!creator.offersSecureBoot)
            .accessibilityIdentifier("creator.secureBoot")
            ProblemLabels(creator.problems(for: .secureBoot))
            if creator.secureBootNeedsMacOS {
                ProblemLabel(CreatorWords.needsMacOS(.linuxSecureBootOnVirtualization), severity: .warning)
                    .accessibilityIdentifier("creator.secureBootRefusal")
            }
        } footer: {
            // What Automatic does, which this Mac can't do without macOS 27.
            if !creator.secureBootNeedsMacOS {
                note
                    .foregroundStyle(.primary)
                    .accessibilityIdentifier("creator.secureBootNote")
            }
        }
    }

    private var note: Text {
        switch creator.imageLoaderIsSigned {
        case true? where creator.automaticTurnsSecureBootOn:
            Text(
                "This image’s boot loader is signed with Apple’s default keys, so Automatic turns Secure Boot on. The firmware then starts only signed boot loaders, and most distributions load only signed kernel modules.",
                bundle: .module)
        case true?:
            Text(
                "This image’s boot loader is signed only with Microsoft’s 2023 key, which no image has started with on this firmware yet, so Automatic leaves Secure Boot off. Choose On to try it.",
                bundle: .module)
        case false?:
            Text(
                "This image’s boot loader isn’t signed with Apple’s default keys, so Automatic leaves the firmware as it is.",
                bundle: .module)
        case nil:
            Text(
                "Automatic turns it on when the image’s boot loader is signed with a key the firmware has started images with, as Debian’s and Ubuntu’s are. The firmware then starts only signed boot loaders, and most distributions load only signed kernel modules.",
                bundle: .module)
        }
    }
}

// cloud-init's user-data, which runs at the first start with OSMates' own (ADR-0090).
private struct AdvancedSection: View {
    let creator: MachineCreatorModel
    @Binding var choosesUserData: Bool

    var body: some View {
        Section {
            LabeledContent {
                HStack {
                    if creator.userData != nil {
                        Button {
                            creator.removeUserData()
                        } label: {
                            Text("Remove", bundle: .module)
                        }
                        .accessibilityIdentifier("creator.removeUserData")
                    }
                    Button {
                        choosesUserData = true
                    } label: {
                        Text("Choose…", bundle: .module)
                    }
                    .accessibilityIdentifier("creator.chooseUserData")
                }
            } label: {
                Text("User Data", bundle: .module)
                if let userData = creator.userData {
                    Text(verbatim: userData.name)
                        .foregroundStyle(.primary)
                } else {
                    Text("None", bundle: .module)
                        .foregroundStyle(.primary)
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("creator.userData")
            if let userData = creator.userData {
                ReadableRow(Text("Kind", bundle: .module)) {
                    Text(verbatim: CreatorWords.userData(userData.data.kind, compressed: userData.data.wasCompressed))
                }
                .accessibilityIdentifier("creator.userDataKind")
            }
            ProblemLabels(creator.problems(for: .userData))
        } header: {
            Text("Advanced", bundle: .module)
        } footer: {
            note
                .foregroundStyle(.primary)
        }
    }

    private var note: Text {
        creator.template?.isDesktop == true
            ? Text(
                "cloud-init applies it at the first start with OSMates’ account and agent, before the desktop is installed. Where both set a value, yours wins.",
                bundle: .module)
            : Text(
                "cloud-init applies it at the first start with OSMates’ account and agent. Where both set a value, yours wins.",
                bundle: .module)
    }
}

private struct StorageSection: View {
    let creator: MachineCreatorModel

    var body: some View {
        Section {
            // The startup volume is nil, the request's default (ADR-0159).
            if creator.volumes.count > 1 {
                Picker(selection: Bindable(creator).volume) {
                    ForEach(creator.volumes) { volume in
                        Text(verbatim: volume.name)
                            .tag(volume.isStartup ? nil : Optional(volume.id))
                            .selectionDisabled(volume.refusal != nil)
                    }
                } label: {
                    Text("Volume", bundle: .module)
                }
                .accessibilityIdentifier("creator.volume")
                if let note = creator.volumeNote {
                    ProblemLabel(note, severity: .warning)
                }
            }
            if let estimate = creator.estimate {
                ReadableRow(Text("Saved In", bundle: .module)) {
                    Text("Machines on “\(estimate.volumeName)”", bundle: .module)
                }
                ReadableRow(Text("Needed", bundle: .module)) {
                    Text(verbatim: Formats.fileSize(estimate.needed))
                }
                ReadableRow(Text("Available", bundle: .module)) {
                    Text(verbatim: Formats.fileSize(estimate.available))
                }
                if !estimate.isEnough {
                    ProblemLabel(
                        String(
                            localized:
                                "Not enough space. Free \(Formats.fileSize(estimate.needed - estimate.available)) to create this machine.",
                            bundle: .module),
                        severity: .error)
                }
            } else if let failure = creator.estimateFailure {
                LabeledContent {
                    Button {
                        creator.measureAgain()
                    } label: {
                        Text("Try Again", bundle: .module)
                    }
                    .accessibilityIdentifier("creator.measureAgain")
                } label: {
                    ProblemLabel(
                        String(
                            localized:
                                "OSMates could not measure the space it needs: \(Explanation(failure).description)",
                            bundle: .module),
                        severity: .error)
                }
            } else {
                ProgressView {
                    Text("Measuring the space it needs…", bundle: .module)
                }
                .controlSize(.small)
            }
        } header: {
            Text("Storage", bundle: .module)
        }
    }
}
