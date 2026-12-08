import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The creator sheet's model: a system to choose, then a form checked by the domain's rule as it is filled in, with
// the space the machine needs, until Create hands the installation file over and starts the job (ADR-0047).
@MainActor
@Observable
public final class MachineCreatorModel {
    public enum Step: Hashable, Sendable {
        case chooseSystem, configure
    }

    // A row of the first step. macOS is there twice: from Apple, and from an IPSW file.
    public struct Choice: Identifiable, Hashable, Sendable {
        public var template: MachineTemplate
        public var takesFile: Bool

        public var id: String {
            if isImport { return MachineTemplate.importID }
            return takesFile && !template.needsInstallationFile && !template.needsDisc
                ? "\(template.id)-file" : template.id
        }

        // Another app's machine of any system, which takes its template from the survey.
        public var isImport: Bool { template.source == .otherApp }

        public var fileKind: InstallationFileKind? {
            switch template.source {
            case .restoreImage: takesFile ? .ipsw : nil
            case .installationMedia, .installerDisc: .iso
            case .diskImage: .diskImage
            case .otherApp: .machine
            case .cloudImage: nil
            }
        }
    }

    // What the first step says of a file opened with OSMates or dropped on it (ADR-0122).
    public enum OpenedFileState: Equatable, Sendable {
        case checking(String)
        case refused(Explanation)
    }

    public struct Timing: Sendable {
        // How long the form rests before the space it needs is asked again, and how long the image's URL rests before
        // osmatesd looks for a checksum file beside it.
        public var estimateDelay: Duration
        public var checksumOfferDelay: Duration

        public init(estimateDelay: Duration = .milliseconds(300), checksumOfferDelay: Duration = .milliseconds(500)) {
            self.estimateDelay = estimateDelay
            self.checksumOfferDelay = checksumOfferDelay
        }
    }

    // Where a Linux machine's disk image comes from: a file the app opens, or an https URL osmatesd downloads and
    // checks against its checksum (ADR-0090).
    public enum ImageInput: String, Hashable, Sendable, CaseIterable {
        case file, url
    }

    public struct ChosenUserData: Hashable, Sendable {
        public var name: String
        public var data: GuestUserData
    }

    // One row a key and its options, however many files or comments carry it. A line reads as sshd(8) reads
    // authorized_keys: a key, else options and then a key, its fields apart by spaces or tabs.
    public struct PublicKey: Identifiable, Hashable, Sendable {
        public var text: String
        public var id: String
        // What the key is restricted to, such as from= or no-pty; the same key with other options is another row.
        public var options: String?
        // The comment at the key's end, usually who and where it is for, else its type.
        public var label: String

        public init?(_ line: String) {
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.contains(where: \.isNewline) else { return nil }
            var options: Substring?
            var key = Self.key(text[...])
            if key == nil, let end = Self.endOfOptions(text[...]) {
                options = text[..<end]
                key = Self.key(text[end...])
            }
            guard let key else { return nil }
            self.text = text
            self.options = options.map(String.init)
            id = [options, key.type, key.blob].compactMap(\.self).joined(separator: " ")
            label = String(key.comment ?? key.type)
        }

        private static func isBlank(_ character: Character) -> Bool {
            character == " " || character == "\t"
        }

        private static func key(_ text: Substring) -> (type: Substring, blob: Substring, comment: Substring?)? {
            let fields = text.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: isBlank)
            guard fields.count >= 2, Data(base64Encoded: String(fields[1]))?.isEmpty == false else { return nil }
            let comment = fields.count > 2 ? fields[2].drop(while: isBlank) : nil
            return (fields[0], fields[1], comment.flatMap { $0.isEmpty ? nil : $0 })
        }

        // As sshd skips options: up to a space or tab outside double quotes, where \" is a quote.
        private static func endOfOptions(_ text: Substring) -> Substring.Index? {
            var quoted = false
            var index = text.startIndex
            while index < text.endIndex, quoted || !isBlank(text[index]) {
                let next = text.index(after: index)
                if text[index] == "\\", next < text.endIndex, text[next] == "\"" {
                    index = next
                } else if text[index] == "\"" {
                    quoted.toggle()
                }
                index = text.index(after: index)
            }
            return quoted || index == text.endIndex ? nil : index
        }
    }

    public let choices: [Choice]
    // The template for agents, which the first step leaves out and the welcome opens by its id (ADR-0162, ADR-0236).
    private let unlistedChoices: [Choice]
    // The library's templates, which the first step offers before the images; a clone of one is made at once, without
    // a job (ADR-0161).
    public let templateMachines: [TemplateMachine]
    // What each template was installed from, which says whether iCloud in its machines may ask (ADR-0132).
    private let templateSources: [VirtualMachineID: ImageSource]
    public private(set) var step = Step.chooseSystem
    public private(set) var choice: Choice?
    public private(set) var chosenTemplate: TemplateMachine?
    // The organization's images, which the first step offers after the library's templates; one not pulled yet is
    // pulled by its digest, and its machine made once the pull is checked (ADR-0197).
    public private(set) var organizationImages: [OrganizationImage] = []
    public private(set) var organizationImageProblems: [ImageRepositoryProblem] = []
    public private(set) var organizationImagesFailure: (any Error)?
    public private(set) var chosenImage: OrganizationImage?
    // The pull Create waits for, and how far it is.
    public private(set) var pullProgress: JobProgress?
    private var pullJob: JobID?
    private let images: (any OrganizationImageService)?
    private let logins: Logins?
    // The newest macOS from Apple, or why Apple did not answer.
    public private(set) var latestRestoreImage: RestoreImage?
    public private(set) var latestRestoreImageProblem: (any Error)?
    // What each cloud image downloads: zero once it is in the cache.
    public private(set) var downloadSizes: [String: UInt64] = [:]
    // The volumes a machine can go on, and the one chosen; nil is the startup volume (ADR-0159).
    public private(set) var volumes: [MachineVolume] = []
    public var volume: MachineVolume.ID? { didSet { refresh() } }

    // The name people read; the host name follows it until the person edits it (ADR-0235).
    public var name = "" {
        didSet {
            if !hostNameEdited { hostName = derivedHostName }
            refresh()
        }
    }
    public private(set) var hostName = ""
    private var hostNameEdited = false
    public var cpuCount = 4 { didSet { refresh() } }
    public var memorySize: UInt64 = 4 << 30 { didSet { refresh() } }
    public var diskSize: UInt64 = 32 << 30 { didSet { refresh() } }
    public var display: DisplaySpec? { didSet { refresh() } }
    public var user = "" { didSet { refresh() } }
    public var password = "" { didSet { refresh() } }
    public var passwordConfirmation = "" { didSet { refresh() } }
    public var enablesRemoteLogin = false
    // osmatesd starts the machine once it is made, also after OSMates quits; a template's clone, made at once, the
    // library starts (ADR-0233).
    public var startsWhenReady = true
    public private(set) var keyChoices: [PublicKey] = []
    public private(set) var chosenKeys: Set<PublicKey.ID> = []

    public private(set) var installationFile: HandedFile?
    public private(set) var fileInfo: InstallationFileInfo?
    public private(set) var isInspecting = false
    public private(set) var openedFile: OpenedFileState?
    // A file of another kind dropped on the form's file row, which keeps the file it had (ADR-0122).
    public private(set) var fileRowRefusal: Explanation?
    // A Windows ISO's editions and languages, and what the creation installs: the ISO's and the Mac's until the person
    // changes them (ADR-0115).
    public var edition: String? { didSet { editionChanged() } }
    public var productKey = "" { didSet { refresh() } }
    public var language: String? { didSet { refresh() } }
    public var region = "" { didSet { refresh() } }
    public var keyboard = KeyboardChoice.mac { didSet { refresh() } }
    public var timeZone = "" { didSet { refresh() } }

    public enum KeyboardChoice: Hashable, Sendable {
        // The keyboards osmatesd mapped from the Mac's enabled layouts.
        case mac
        // One keyboard by its KLID.
        case single(String)
    }
    // A macOS machine's language, region, time zone and keyboard layout; nil is This Mac's, which sends nothing, so
    // osmatesd takes the Mac's when the creation begins (ADR-0125).
    public var macLanguage: String? { didSet { refresh() } }
    public var macRegion: String? { didSet { refresh() } }
    public var macTimeZone: String? { didSet { refresh() } }
    public var macKeyboard: String? { didSet { refresh() } }
    // A Linux machine's language, region, time zone and keyboard layout for its cloud-init; nil is This Mac's, which
    // sends nothing (ADR-0165).
    public var linuxLanguage: String? { didSet { refresh() } }
    public var linuxRegion: String? { didSet { refresh() } }
    public var linuxTimeZone: String? { didSet { refresh() } }
    public var linuxKeyboard: String? { didSet { refresh() } }
    // A Linux machine's Secure Boot; nil leaves it to osmatesd's rule for the image's loader (ADR-0167).
    public var secureBoot: Bool? { didSet { refresh() } }
    // A Linux server's engine; nil is the template's own, Virtualization.framework (ADR-0187).
    public var engine: VirtualMachineEngineKind? { didSet { refresh() } }
    // 3D acceleration of a Linux machine with a display; nil is the template's own (ADR-0157).
    public var acceleratedGraphics: Bool? { didSet { refresh() } }
    // What the machine may reach from its first boot; open sends nothing (ADR-0086).
    public var egress = EgressPolicy.open
    // Folders of the Mac it shares from its first start; a suggested one waits for the person's folder (ADR-0201).
    public private(set) var shares: [ShareChoice] = [] { didSet { refreshProblems() } }
    // The setup assistant's draft this form was filled from, with what fitting changed, until another system is
    // chosen (ADR-0201).
    public private(set) var draft: FittedDraft?

    public struct ShareChoice: Identifiable, Hashable, Sendable {
        public var name: String
        public var folder: URL?
        public var readOnly: Bool
        // What the assistant suggested it for; empty for a folder the person added.
        public var purpose: String

        public var id: String { name.lowercased() }
    }
    // The Mac's locale and installed Apple layouts, which the form's This Mac's items name.
    public private(set) var hostLocale: HostLocale?
    public private(set) var installedLayouts: [HostKeyboardLayout] = []
    // A disk image: the file above or a URL with its checksum, what inspection found or why it refused the file, and
    // the checksum file osmatesd found beside the URL. A disk image the unpacker refuses stays chosen with the reason
    // (ADR-0090).
    public var imageInput = ImageInput.file { didSet { refresh() } }
    public var imageURL = "" { didSet { urlChanged() } }
    public var checksum = "" { didSet { refresh() } }
    public private(set) var checksumOffer: URL?
    public private(set) var imageInfo: DiskImageInfo?
    public private(set) var imageProblem: String?
    // The person's cloud-init user-data for a Linux machine, or why the file chosen is not taken.
    public private(set) var userData: ChosenUserData?
    public private(set) var userDataProblem: MachineRequestProblem?
    public private(set) var estimate: StorageEstimate?
    // Why osmatesd could not measure the space, until a change or `measureAgain()` asks again.
    public private(set) var estimateFailure: (any Error)?
    public private(set) var problems: [MachineRequestProblem] = []
    public private(set) var isCreating = false
    public var failure: (any Error)?

    // Another app's machine (ADR-0117, ADR-0147): what the person chose, what osmatesd read of it or why it was
    // refused, the identity it gets and whether its other disks come along.
    public enum IdentityChoice: Hashable, Sendable {
        case keep, new
    }

    public var bringsOtherDisks = true { didSet { refresh() } }

    // A macOS template's new machine gets a new machine identifier unless the person keeps the template's, which
    // Xcode's provisioning UDID comes from (ADR-0176).
    public var templateIdentity = IdentityChoice.new

    public var offersTemplateIdentity: Bool {
        chosenTemplate?.operatingSystem == .macOS
    }

    public var templateIdentityNote: String? {
        guard let chosenTemplate, chosenTemplate.operatingSystem == .macOS else { return nil }
        let hasICloud = MacICloud.hasICloud(templateSources[chosenTemplate.id])
        guard templateIdentity == .keep else {
            return hasICloud ? MacICloud.cloneNote(name: name.isEmpty ? "the new machine" : name) : nil
        }
        return MacICloud.copyNote(
            name: name.isEmpty ? "The new machine" : name, source: chosenTemplate.name, hasICloud: hasICloud)
    }

    public private(set) var importSource: HandedSource?
    public private(set) var importLocation: URL?
    public private(set) var importSurvey: ImportSurvey?
    public private(set) var importRefusal: Explanation?
    public var identityChoice = IdentityChoice.keep { didSet { refresh() } }
    public var pastedUUID = "" { didSet { refresh() } }
    public private(set) var isSavingDisc = false

    private let service: any VirtualMachineService
    private let jobs: any JobService
    private let hostLocaleSource: (any HostLocaleSource)?
    private let host: HostCapacity
    // The view gives them again as the library changes while the form is open.
    public var taken: MachineNameIndex { didSet { refreshProblems() } }
    private let defaultUser: String
    private let timing: Timing
    // HostDiscImages.chosen in the app, as for a disc inserted from the library or the window (ADR-0152).
    private let discChoice: @Sendable (URL) throws -> URL
    // The UUID of the volume a chosen ISO is on, as MachineVolume names volumes; nil when it cannot be read.
    private let discVolume: @Sendable (URL) -> String?
    private var estimating: Task<Void, Never>?
    private var offering: Task<Void, Never>?
    // Create waits for an estimate of the form as it is.
    private var measured: EstimateQuery?
    // Counts the files chosen, so that an older file's inspection that ends late changes nothing.
    private var inspections = 0

    public init(
        service: any VirtualMachineService, jobs: any JobService, templates: [MachineTemplate], host: HostCapacity,
        taken: MachineNameIndex, defaultUser: String, availableKeys: [String] = [], timing: Timing = Timing(),
        hostLocaleSource: (any HostLocaleSource)? = nil, templateMachines: [TemplateMachine] = [],
        templateSources: [VirtualMachineID: ImageSource] = [:],
        organizationImages: (any OrganizationImageService)? = nil, logins: Logins? = nil,
        discChoice: @escaping @Sendable (URL) throws -> URL = { $0 },
        discVolume: @escaping @Sendable (URL) -> String? = {
            try? $0.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        }
    ) {
        self.discChoice = discChoice
        self.discVolume = discVolume
        images = organizationImages
        self.logins = logins
        self.templateMachines = templateMachines
        self.templateSources = templateSources
        self.service = service
        self.jobs = jobs
        self.hostLocaleSource = hostLocaleSource
        self.host = host
        self.taken = taken
        self.defaultUser = defaultUser
        keyChoices = Self.unique(availableKeys.compactMap(PublicKey.init))
        self.timing = timing
        unlistedChoices = templates.filter { $0.source == .cloudImage && $0.becomesTemplate }.map {
            Choice(template: $0, takesFile: false)
        }
        choices = templates.flatMap { template -> [Choice] in
            switch template.source {
            // The template for agents is made where a request first needs it; once made, it is among the library's
            // templates (ADR-0162).
            case .cloudImage where template.becomesTemplate:
                []
            case .cloudImage, .installationMedia, .diskImage, .installerDisc:
                [Choice(template: template, takesFile: template.needsInstallationFile || template.needsDisc)]
            // One choice for every system, carried by the first import template: the survey says which template the
            // import takes (ADR-0147 point 1).
            case .otherApp:
                template.id == MachineTemplate.imports.first?.id ? [Choice(template: template, takesFile: false)] : []
            // The template for Xcode work is made with `osmates vm create` (ADR-0179).
            case .restoreImage where template.setsUpXcode:
                []
            case .restoreImage:
                [Choice(template: template, takesFile: false), Choice(template: template, takesFile: true)]
            }
        }
    }

    // What the first step shows beside each system, and the Mac's locale the macOS form starts at.
    public func load() async {
        // The registries answer while the rest loads.
        async let organization: Void = loadOrganizationImages()
        if let hostLocaleSource {
            hostLocale = await hostLocaleSource.current()
            installedLayouts = await hostLocaleSource.installedKeyboardLayouts()
        }
        await loadRestoreImage()
        await loadVolumes()
        for choice in choices where choice.template.source == .cloudImage {
            let template = choice.template
            downloadSizes[template.id] =
                try? await service.storageEstimate(
                    template: template.id, diskSize: template.defaults.diskSize, file: nil
                ).download
        }
        await organization
    }

    // Apple's newest image for this Mac, asked alone where nothing else of `load()` is wanted, as by the welcome once
    // the person picks macOS (ADR-0236).
    public func loadRestoreImage() async {
        do {
            latestRestoreImage = try await service.latestRestoreImage()
            latestRestoreImageProblem = nil
        } catch {
            latestRestoreImageProblem = error
        }
        refreshProblems()
    }

    public var template: MachineTemplate? { choice?.template }

    // The template on the engine the form chose, whose sections the form shows (ADR-0187).
    public var engineTemplate: MachineTemplate? {
        guard let template else { return nil }
        return engine.flatMap(template.on) ?? template
    }

    // What the chosen engine gives this template on this Mac, against its other engine (ADR-0223).
    public var engineFacts: EngineFacts? {
        guard let template = engineTemplate, template.takesEngineChoice else { return nil }
        return EngineFacts(template: template, host: host).distinguishing(for: template, host: host)
    }

    // Attached volumes only; a volume a machine can't go on stays listed with why (ADR-0159).
    public func loadVolumes() async {
        guard let listing = try? await service.library(includingSpace: false) else { return }
        volumes = listing.volumes.filter(\.isAttached)
        if let volume, !volumes.contains(where: { $0.id == volume && $0.refusal == nil }) {
            self.volume = nil
        }
    }

    public var chosenVolume: MachineVolume? {
        volumes.first { $0.id == volume } ?? volumes.first(where: \.isStartup)
    }

    // Apple Virtualization reads a clone of the disc in the machine's bundle, which another volume cannot hold, so
    // osmatesd copies such an ISO in, and the room counts it (ADR-0204). An ISO whose volume is unknown counts too.
    public var copiesDisc: Bool {
        guard template?.needsDisc == true, engineTemplate?.engine == .virtualization, let iso = installationFile?.url
        else { return false }
        guard let chosenVolume, let volume = discVolume(iso) else { return true }
        return volume != chosenVolume.id
    }

    // ADR-0132 point 6's sentence, for a macOS machine made on a volume that can leave the Mac.
    public var volumeNote: String? {
        guard template?.system == .macOS, let chosenVolume, chosenVolume.canLeaveTheMac else { return nil }
        return MacICloud.moveNote(name: name.isEmpty ? "the machine" : name, to: chosenVolume)
    }

    // The template the form checks against: an import has one only once its survey says its system.
    private var formTemplate: MachineTemplate? {
        guard let template, template.source == .otherApp else { return engineTemplate }
        return importSurvey.flatMap { MachineTemplate.imported(for: $0.system) }
    }

    // A Linux disk handed alone may also make a Linux machine from a Disk Image, set up anew with cloud-init.
    public var offersDiskImage: Bool {
        importSurvey?.system == .linux && importSurvey?.layout == .disk && importSource?.file != nil
    }

    // The first step's rows share one selection: an image's choice by its id, a template by `id(of:)`.
    public static func id(of template: TemplateMachine) -> String {
        "template:\(template.id)"
    }

    public func choose(id: String) {
        if let template = templateMachines.first(where: { Self.id(of: $0) == id }) {
            choose(template)
        } else if let image = organizationImages.first(where: { Self.id(of: $0) == id }) {
            choose(image)
        } else if let choice = (choices + unlistedChoices).first(where: { $0.id == id }) {
            choose(choice)
        }
    }

    public func choose(_ template: TemplateMachine) {
        guard !isCreating else { return }
        choice = nil
        chosenImage = nil
        chosenTemplate = template
        templateIdentity = .new
        draft = nil
        inspections += 1
        isInspecting = false
        openedFile = nil
        installationFile = nil
        forgetImport()
        estimating?.cancel()
        estimate = nil
        estimateFailure = nil
        suggest(taken.suggestion(for: template.name, system: template.operatingSystem))
        step = .configure
        refresh()
    }

    // MARK: - The organization's images (ADR-0197)

    // The person's registry logins for the repositories named, read where the app runs.
    public typealias Logins = @Sendable ([String]) async -> [String: RegistryCredential]

    public static func id(of image: OrganizationImage) -> String {
        "image:\(image.id)"
    }

    public var hasOrganizationSection: Bool {
        !organizationImages.isEmpty || !organizationImageProblems.isEmpty || organizationImagesFailure != nil
    }

    // Nothing shows without a repository; a listing refused, as on an edition without it, shows why.
    public func loadOrganizationImages() async {
        guard let images else { return }
        do {
            let list = try await images.imageRepositories()
            guard !list.repositories.isEmpty else { return }
            let listing = try await images.organizationImages(credentials: await logins?(list.repositories) ?? [:])
            organizationImages = listing.images
            organizationImageProblems = listing.problems
            organizationImagesFailure = nil
        } catch {
            organizationImagesFailure = error
        }
    }

    // An image whose signature doesn't hold can't be pulled, so it isn't chosen.
    public func choose(_ image: OrganizationImage) {
        guard !isCreating, image.isPullable else { return }
        choice = nil
        chosenTemplate = nil
        chosenImage = image
        inspections += 1
        isInspecting = false
        openedFile = nil
        installationFile = nil
        forgetImport()
        estimating?.cancel()
        estimate = nil
        estimateFailure = nil
        suggest(taken.suggestion(for: image.suggestedName, system: .linux))
        step = .configure
        refresh()
    }

    // The image's template, pulled by its digest when the library has none, then the machine cloned from it: nothing
    // appears before the pull's checks pass. Nil after a failure or a cancel, which `failure` holds.
    public func createFromImage() async -> MachineDetails? {
        guard canCreate, let image = chosenImage else { return nil }
        isCreating = true
        defer {
            pullJob = nil
            pullProgress = nil
        }
        do {
            let template: String
            if let pulled = image.template {
                template = pulled
            } else {
                template = try await pull(image)
            }
            return try await service.cloneMachine(CloneRequest(source: template, name: name, hostName: hostName))
        } catch {
            isCreating = false
            failure = error
            return nil
        }
    }

    private func pull(_ image: OrganizationImage) async throws -> String {
        let reference = try RegistryReference(parsing: image.reference)
        var taken = taken
        taken.add(MachineNameIndex.Entry(.reserved, name: name, hostName: hostName))
        let template = taken.suggestion(for: image.suggestedName, system: .linux).name
        let credential = await logins?([image.repository])[reference.registry]
        var status = try await jobs.startJob(
            .pullTemplate(ImagePullRequest(reference: reference, name: template, credential: credential)), media: nil)
        pullJob = status.id
        pullProgress = status.progress
        while !status.state.isFinal {
            status = try await jobs.job(status.id, waiting: .seconds(1))
            pullProgress = status.progress
        }
        if let failure = status.failure { throw failure }
        guard case .pulled(let result) = status.result else { throw CancellationError() }
        return result.template.name
    }

    // A pull under way stops, and keeps what it received for the next one.
    public func cancelPull() async {
        guard let pullJob else { return }
        try? await jobs.cancelJob(pullJob)
    }

    // Made at once from the template, as `vm clone` makes it; nil after a failure, which `failure` holds.
    public func createFromTemplate() async -> MachineDetails? {
        guard canCreate, let chosenTemplate else { return nil }
        isCreating = true
        do {
            let machine = try await service.cloneMachine(
                CloneRequest(
                    source: chosenTemplate.id.description, name: name, hostName: hostName,
                    keepsIdentifier: offersTemplateIdentity && templateIdentity == .keep))
            return machine
        } catch {
            isCreating = false
            failure = error
            return nil
        }
    }

    public func choose(_ choice: Choice) {
        guard !isCreating else { return }
        chosenTemplate = nil
        chosenImage = nil
        self.choice = choice
        let template = choice.template
        // A check of an earlier file that ends later changes nothing.
        inspections += 1
        isInspecting = false
        openedFile = nil
        fileRowRefusal = nil
        installationFile = nil
        forgetImport()
        fileInfo = nil
        resetWindows()
        macLanguage = nil
        macRegion = nil
        macTimeZone = nil
        macKeyboard = nil
        offering?.cancel()
        imageInput = .file
        imageURL = ""
        checksum = ""
        checksumOffer = nil
        linuxLanguage = nil
        linuxRegion = nil
        linuxTimeZone = nil
        linuxKeyboard = nil
        secureBoot = nil
        engine = nil
        acceleratedGraphics = nil
        egress = .open
        shares = []
        draft = nil
        imageInfo = nil
        imageProblem = nil
        if !template.takesUserData {
            userData = nil
            userDataProblem = nil
        }
        estimate = nil
        estimateFailure = nil
        password = ""
        passwordConfirmation = ""
        cpuCount = template.defaults.cpuCount
        memorySize = template.defaults.memorySize
        diskSize = template.defaults.diskSize
        display = template.display
        user = defaultUser
        enablesRemoteLogin = false
        chosenKeys = template.takesAuthorizedKeys ? Set(keyChoices.map(\.id)) : []
        suggest(taken.suggestion(for: template))
        step = .configure
        refresh()
    }

    // A request in flight keeps the form: its job may still start (ADR-0047).
    public func back() {
        guard !isCreating else { return }
        step = .chooseSystem
        chosenTemplate = nil
        chosenImage = nil
        estimating?.cancel()
        offering?.cancel()
    }

    public var authorizedKeys: [String] {
        keyChoices.filter { chosenKeys.contains($0.id) }.map(\.text)
    }

    public func choose(key: PublicKey.ID, _ isChosen: Bool) {
        if isChosen {
            chosenKeys.insert(key)
        } else {
            chosenKeys.remove(key)
        }
    }

    @discardableResult
    public func addKey(_ line: String) -> PublicKey? {
        guard let key = PublicKey(line) else { return nil }
        if !keyChoices.contains(where: { $0.id == key.id }) {
            keyChoices.append(key)
        }
        chosenKeys.insert(key.id)
        return key
    }

    private static func unique(_ keys: [PublicKey]) -> [PublicKey] {
        var seen = Set<PublicKey.ID>()
        return keys.filter { seen.insert($0.id).inserted }
    }

    public var takesDiskImage: Bool {
        template?.source == .diskImage
    }

    public var formFileKind: InstallationFileKind? {
        if takesDiskImage { return .diskImage }
        return choice?.takesFile == true && !isImport ? choice?.fileKind : nil
    }

    // Linux from an ISO takes an ISO too, but none from Microsoft.
    public var offersWindowsDownload: Bool {
        formFileKind == .iso && template?.system == .windows
    }

    public var isImport: Bool {
        template?.source == .otherApp
    }

    // A creation that ends as a template doesn't start; its clones do.
    public var offersStartWhenReady: Bool {
        chosenTemplate != nil || chosenImage != nil || formTemplate?.becomesTemplate == false
    }

    // The import's choice, as the creator shows it.
    public var importChoice: Choice? {
        choices.first { $0.template.source == .otherApp }
    }

    public var presets: [DisplayPreset] {
        formTemplate.map(DisplayPreset.presets(for:)) ?? []
    }

    // What the steppers allow: the rule osmatesd checks the request and the machine's later changes with (ADR-0079).
    public var cpuRange: ClosedRange<Int> {
        guard let template = formTemplate else { return 1...1 }
        return ResourceLimits(of: template, restoreImage: restoreImage, host: host).cpuCounts
    }

    public var memoryRange: ClosedRange<UInt64> {
        guard let template = formTemplate else { return 1...1 }
        return ResourceLimits(of: template, restoreImage: restoreImage, host: host).memorySizes
    }

    public var minimumDiskSize: UInt64 {
        formTemplate?.minimums.diskSize ?? MachineConfiguration.minimumDiskSize
    }

    // Apple's newest for macOS from Apple. An IPSW is checked once its creation has copied it, so its form takes
    // macOS's template minimums.
    public var restoreImage: RestoreImage? {
        choice?.takesFile == false && template?.source == .restoreImage ? latestRestoreImage : nil
    }

    public var request: MachineRequest? {
        guard let template = formTemplate else { return nil }
        if template.source == .otherApp {
            return importRequest(template)
        }
        var request = MachineRequest(template: template, name: name, hostName: hostName)
        request.cpuCount = cpuCount
        request.memorySize = memorySize
        request.diskSize = diskSize
        request.display = display
        request.volume = volume
        request.user = user.isEmpty ? nil : user
        request.authorizedKeys = template.takesAuthorizedKeys ? authorizedKeys : []
        request.password = takesPassword && !password.isEmpty ? password : nil
        request.enablesRemoteLogin = template.system == .macOS && enablesRemoteLogin
        request.start = startsWhenReady && !template.becomesTemplate ? CreationStart() : nil
        request.installationFileName = installationFile?.name
        // The drive opens the ISO by the path the disc check gave, or osmatesd's copy of it (ADR-0204).
        if template.needsDisc {
            request.installationFileName = nil
            request.disc = installationFile?.url
        }
        if template.source == .diskImage, imageInput == .url {
            request.installationFileName = nil
            request.imageURL = enteredURL
            request.checksum = try? ImageChecksum(parsing: checksum)
        }
        request.userData = template.takesUserData ? userData?.data : nil
        request.engine = template.takesEngineChoice ? engine : nil
        request.acceleratedGraphics = takesAcceleratedGraphics && offersAcceleratedGraphics ? acceleratedGraphics : nil
        request.egress = egress == .open ? nil : egress
        let folders = shares.compactMap { share in
            share.folder.map { SharedFolder(name: share.name, folder: $0, readOnly: share.readOnly) }
        }
        request.shares = folders.isEmpty ? nil : folders
        request.secureBoot = request.template(from: template).takesSecureBoot && offersSecureBoot ? secureBoot : nil
        if template.system == .macOS, setsUpMacOS {
            let locale = LocaleChoices(
                languages: macLanguage.map { [$0] }, region: macRegion, keyboards: macKeyboard.map { [$0] },
                timeZone: macTimeZone)
            request.locale = locale.isEmpty ? nil : locale
        }
        if template.system == .linux, template.takesLocale {
            let locale = LocaleChoices(
                languages: linuxLanguage.map { [$0] }, region: linuxRegion, keyboards: linuxKeyboard.map { [$0] },
                timeZone: linuxTimeZone)
            request.locale = locale.isEmpty ? nil : locale
        }
        if template.system == .windows, let defaults = windowsDefaults {
            request.windows = WindowsChoices(edition: edition ?? defaults.edition)
            request.locale = LocaleChoices(
                languages: [language ?? defaults.language], region: region.isEmpty ? defaults.region : region,
                keyboards: keyboardEntries(defaults), timeZone: timeZone.isEmpty ? defaults.timeZone : timeZone)
            let key = productKey.trimmingCharacters(in: .whitespaces)
            request.productKey = takesProductKey && !key.isEmpty ? key : nil
        }
        return request
    }

    // MARK: - 3D, network access and shares (ADR-0201)

    // A Linux machine with a display, on an engine that draws 3D, as osmatesd checks the request.
    public var takesAcceleratedGraphics: Bool {
        guard let template = engineTemplate, template.source != .otherApp else { return false }
        return template.system == .linux && display != nil && template.engine.has(.acceleratedGraphics, for: .linux)
    }

    // Apple Virtualization's 3D needs macOS 27 on this Mac (ADR-0221).
    public var offersAcceleratedGraphics: Bool {
        guard let template = engineTemplate else { return false }
        return host.offers(.acceleratedGraphics, engine: template.engine, system: template.system)
    }

    public var hasAcceleratedGraphics: Bool {
        get {
            takesAcceleratedGraphics && offersAcceleratedGraphics
                && (acceleratedGraphics ?? engineTemplate?.acceleratedGraphics ?? false)
        }
        set { acceleratedGraphics = newValue }
    }

    // The switch stays off on this Mac, and the line under it says why.
    public var acceleratedGraphicsNeedsMacOS: Bool {
        takesAcceleratedGraphics && !offersAcceleratedGraphics
    }

    // Apple Virtualization's Secure Boot needs macOS 27 on this Mac (ADR-0221).
    public var offersSecureBoot: Bool {
        guard let template = engineTemplate else { return false }
        return host.offers(.secureBoot, engine: template.engine, system: template.system)
    }

    public var secureBootNeedsMacOS: Bool {
        engineTemplate?.takesSecureBoot == true && !offersSecureBoot
    }

    // macOS sets up its account and locale on a Mac with macOS 27 or later; before it, Setup Assistant asks
    // (ADR-0221).
    public var setsUpMacOS: Bool {
        host.macOS.has(.macGuestProvisioning)
    }

    public var takesPassword: Bool {
        guard let template else { return false }
        return template.takesPassword && (template.system != .macOS || setsUpMacOS)
    }

    // Apple's newest image needs a later macOS on this Mac, which the creation would refuse before its download
    // (ADR-0221).
    public var latestRestoreImageNeedsMacOS: Explanation? {
        guard let problem = latestRestoreImage?.problem(on: host.macOS) else { return nil }
        let explained = problem.explanation(file: "", creation: "")
        return Explanation(problem: explained.problem, suggestion: explained.suggestion, kind: explained.kind)
    }

    public func usesPreset(_ preset: EgressPreset) -> Bool {
        egress.rules.contains { $0.destination == .preset(preset) }
    }

    public func setPreset(_ preset: EgressPreset, on: Bool) {
        guard let rule = try? EgressRule(destination: .preset(preset)) else { return }
        let rules = egress.rules.filter { $0 != rule }
        egress = EgressPolicy(mode: egress.mode, rules: on ? rules + [rule] : rules)
    }

    public var egressMode: EgressMode {
        get { egress.mode }
        set { egress = EgressPolicy(mode: newValue, rules: egress.rules) }
    }

    // The folder's name, made unique among the form's shares.
    public func addShare(folder: URL) {
        guard !isCreating else { return }
        let base = folder.lastPathComponent.isEmpty ? "Share" : folder.lastPathComponent
        let taken = Set(shares.map(\.id))
        var name = base
        var number = 2
        while taken.contains(name.lowercased()) {
            name = "\(base) \(number)"
            number += 1
        }
        shares.append(ShareChoice(name: name, folder: folder, readOnly: false, purpose: ""))
    }

    public func chooseFolder(_ folder: URL, for share: ShareChoice.ID) {
        guard !isCreating, let index = shares.firstIndex(where: { $0.id == share }) else { return }
        shares[index].folder = folder
    }

    public func setReadOnly(_ readOnly: Bool, of share: ShareChoice.ID) {
        guard let index = shares.firstIndex(where: { $0.id == share }) else { return }
        shares[index].readOnly = readOnly
    }

    public func removeShare(_ share: ShareChoice.ID) {
        guard !isCreating else { return }
        shares.removeAll { $0.id == share }
    }

    // MARK: - The setup assistant's draft (ADR-0201)

    // What the assistant's tools answer from: the systems this form offers, and this Mac.
    public func draftFacts() -> MachineDraftFacts {
        var seen = Set<String>()
        let templates = choices.map(\.template).filter { seen.insert($0.id).inserted }
        return MachineDraftFacts(templates: templates, host: host)
    }

    // The form as the draft fills it, which the person changes and creates; the system's own choice for the rest, as
    // choosing the system on the first step gives. macOS is Apple's newest, not an IPSW.
    public func apply(_ fitted: FittedDraft) {
        guard !isCreating,
            let choice = choices.first(where: {
                $0.template.id == fitted.template.id && !$0.isImport && $0.fileKind != .ipsw
            })
        else { return }
        choose(choice)
        let draft = fitted.draft
        engine = draft.engine
        cpuCount = draft.cpuCount
        memorySize = draft.memorySize
        diskSize = draft.diskSize
        acceleratedGraphics = draft.acceleratedGraphics
        egress = draft.egress
        shares = draft.shares.map {
            ShareChoice(name: $0.name, folder: nil, readOnly: $0.readOnly, purpose: $0.purpose)
        }
        self.draft = fitted
        refresh()
    }

    // MARK: - Imports (ADR-0117)

    // Windows: the UUID the settings give, the one pasted, or a new one; nil while none is usable. Linux and macOS keep
    // their identity or take a new one (ADR-0147 point 5).
    public var importIdentity: ImportIdentity? {
        switch identityChoice {
        case .new:
            return .new
        case .keep:
            if importSurvey?.systemUUID != nil || importSurvey.map({ $0.system != .windows }) == true { return .keep }
            let text = pastedUUID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let uuid = UUID(uuidString: text), uuid.isUsableSystemUUID else { return nil }
            return .systemUUID(uuid)
        }
    }

    // A pasted UUID that does not read as one.
    public var pastedUUIDIsInvalid: Bool {
        guard identityChoice == .keep, importSurvey?.system == .windows, importSurvey?.systemUUID == nil else {
            return false
        }
        let text = pastedUUID.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && importIdentity == nil
    }

    // Checked against the system's template here; osmatesd takes that template from its own survey.
    private func importRequest(_ template: MachineTemplate) -> MachineRequest {
        var request = MachineRequest(template: template, name: name, hostName: hostName)
        request.cpuCount = cpuCount
        request.memorySize = memorySize
        request.diskSize = max(importSurvey?.disk.virtualSize ?? 0, MachineConfiguration.minimumDiskSize)
        request.display = display
        request.password = template.takesPassword && !password.isEmpty ? password : nil
        request.user = template.system != .windows && !user.isEmpty ? user : nil
        request.installationFileName = importSource?.name
        request.importIdentity = importIdentity
        request.importOtherDisks = bringsOtherDisks ? nil : false
        request.volume = volume
        request.start = startsWhenReady ? CreationStart() : nil
        return request
    }

    // The folder or file the person chose, which osmatesd reads in its import child before anything is recorded. One
    // chosen while another is read replaces it; a refusal stays with its explanation.
    public func chooseImport(_ source: HandedSource, at location: URL?) async {
        guard !isCreating else {
            source.closeAll()
            return
        }
        if template?.source != .otherApp, let importChoice {
            choose(importChoice)
        }
        forgetImport()
        // A password typed for another machine is not this one's.
        password = ""
        passwordConfirmation = ""
        inspections += 1
        let inspection = inspections
        importSource = source
        importLocation = location
        isInspecting = true
        do {
            let survey = try await service.surveyImport(source)
            guard inspection == inspections else { return }
            importSurvey = survey
            suggest(taken.suggestion(for: survey.suggestedName, system: survey.system))
            if let template = formTemplate {
                let limits = ResourceLimits(of: template, host: host)
                cpuCount = survey.importedCPUCount(default: template.defaults.cpuCount, within: limits.cpuCounts)
                let memory =
                    (survey.memorySize ?? template.defaults.memorySize) / ResourceLimits.mebibyte
                    * ResourceLimits.mebibyte
                memorySize = min(max(memory, limits.memorySizes.lowerBound), limits.memorySizes.upperBound)
            }
            identityChoice = .keep
            bringsOtherDisks = true
            user = ""
            display = MachineTemplate.imported(for: survey.system)?.display
        } catch {
            guard inspection == inspections else { return }
            importRefusal = Explanation(error)
        }
        isInspecting = false
        refresh()
    }

    // The Linux disk handed alone, as Linux from a Disk Image takes it: set up anew with cloud-init (ADR-0147 point 1).
    public func useAsDiskImage() async {
        guard offersDiskImage, let file = importSource?.file,
            let linux = choices.first(where: { $0.template.id == MachineTemplate.linuxImage.id })
        else { return }
        // The descriptor goes on to the disk image's check.
        importSource = nil
        forgetImport()
        choose(linux)
        await chooseFile(file)
    }

    // What the preparation does for the machine read beyond its steps, as every surface words it.
    public var importPreparationNotes: [ImportSurvey.PreparationNote] {
        importSurvey?.preparationNotes ?? []
    }

    // Why the CPUs are more than its app gave it, while they are what the import raised them to (ADR-0147 point 5).
    public var importCPUCountNote: String? {
        guard cpuCount == ImportSurvey.leastMacOSCPUCount else { return nil }
        return importSurvey?.raisedCPUCountLine
    }

    private func forgetImport() {
        importSource?.closeAll()
        importSource = nil
        importLocation = nil
        importSurvey = nil
        importRefusal = nil
        identityChoice = .keep
        pastedUUID = ""
    }

    // The app replaces the file the person chose only when this succeeds.
    @discardableResult
    public func savePreparationDisc(to file: FileHandle) async -> Bool {
        isSavingDisc = true
        defer { isSavingDisc = false }
        do {
            try await service.writePreparationDisc(into: file)
            return true
        } catch {
            failure = error
            return false
        }
    }

    // MARK: - Windows (ADR-0115)

    public var windowsMedia: WindowsMedia? { fileInfo?.windows?.media }
    public var windowsDefaults: WindowsSetup? { fileInfo?.windowsDefaults }

    // Pro first; Home needs a key, and the upgrade editions install Pro and upgrade at the first sign-in.
    public var editions: [WindowsEditionChoice] {
        windowsMedia.map(WindowsEdition.choices(in:)) ?? []
    }

    public var chosenEdition: WindowsEditionChoice? {
        editions.first { $0.editionID == edition } ?? editions.first { $0.editionID == windowsDefaults?.edition }
    }

    // The languages of the chosen edition's image.
    public var languages: [String] {
        guard let image = chosenEdition?.image else { return [] }
        return windowsMedia?.installable.first { $0.index == image }?.languages ?? []
    }

    // A person's key installs an edition whose image the ISO holds; for an upgrade it goes in Settings once Windows
    // runs.
    public var takesProductKey: Bool { chosenEdition.map { !$0.isUpgrade } ?? false }
    public var needsProductKey: Bool { chosenEdition?.needsProductKey ?? false }

    // The Mac's keyboards as osmatesd mapped them, by name.
    public var macKeyboards: [WindowsKeyboard] {
        (windowsDefaults?.keyboards ?? []).compactMap {
            WindowsKeyboards.keyboard(WindowsKeyboards.keyboardIdentifier(of: $0))
        }
    }

    public var regions: [String] { WindowsLocales.tags.map(\.tag).sorted() }
    public var timeZones: [String] { WindowsTimeZones.zones.keys.sorted() }

    // Why the region is what it is, when it is not the Mac's own locale.
    public var regionSource: WindowsSetup.RegionSource? {
        guard let defaults = windowsDefaults, region.isEmpty || region == defaults.region else { return .chosen }
        return defaults.regionSource
    }

    // Why the time zone is UTC, when CLDR maps no Windows zone to the Mac's.
    public var timeZoneSource: WindowsSetup.TimeZoneSource? {
        guard let defaults = windowsDefaults, timeZone.isEmpty || timeZone == defaults.timeZone else { return .chosen }
        return defaults.timeZoneSource
    }

    private func keyboardEntries(_ defaults: WindowsSetup) -> [String] {
        switch keyboard {
        case .mac: defaults.keyboards
        case .single(let identifier): [identifier]
        }
    }

    private func resetWindows() {
        edition = nil
        productKey = ""
        language = nil
        region = ""
        keyboard = .mac
        timeZone = ""
    }

    // The reading's defaults fill the choices once the file is read.
    private func fillWindows() {
        guard let defaults = windowsDefaults else {
            resetWindows()
            return
        }
        edition = defaults.edition
        language = defaults.language
        region = defaults.region
        keyboard = .mac
        timeZone = defaults.timeZone
    }

    // Another edition's image may not hold the language chosen, and an upgrade takes no key.
    private func editionChanged() {
        if let language, !languages.contains(language) {
            self.language = languages.first
        }
        if !takesProductKey {
            productKey = ""
        }
        refresh()
    }

    // MARK: - macOS (ADR-0125)

    // The languages macOS shows its menus in, by tag; the view names and orders them.
    public var macLanguageChoices: [String] {
        Locale.Language.systemLanguages.map(\.minimalIdentifier)
    }

    // ISO 3166 codes.
    public var macRegionChoices: [String] {
        Locale.Region.isoRegions.map(\.identifier).filter { $0.count == 2 }
    }

    // Zones by their area, the part before the first slash.
    public var macTimeZoneAreas: [(area: String, zones: [String])] {
        let zones = TimeZone.knownTimeZoneIdentifiers.filter { $0.contains("/") }
        let areas = Dictionary(grouping: zones) { String($0.prefix { $0 != "/" }) }
        return areas.keys.sorted().map { (area: $0, zones: areas[$0, default: []].sorted()) }
    }

    // By the Mac's names for them.
    public var macKeyboardChoices: [HostKeyboardLayout] {
        installedLayouts.sorted { ($0.name ?? $0.id).localizedStandardCompare($1.name ?? $1.id) == .orderedAscending }
    }

    // MARK: - Linux (ADR-0165)

    // What the Mac gives a Linux machine, which the form's This Mac's items name.
    public var linuxDefaults: LinuxLocale? {
        hostLocale.flatMap {
            try? LinuxLocale.resolve(nil, host: $0, forAgent: false, languages: formTemplate?.localeLanguages)
        }
    }

    // The languages glibc has a UTF-8 locale of, or the image's where it holds only some, by code; the view names and
    // orders them.
    public var linuxLanguageChoices: [String] {
        formTemplate?.localeLanguages ?? Array(Set(LinuxLocales.supported.map { String($0.prefix { $0 != "_" }) }))
    }

    public var linuxKeyboardChoices: [(layout: String, name: String)] {
        LinuxKeyboards.all
    }

    public func problems(for field: MachineRequestProblem.Field) -> [MachineRequestProblem] {
        problems.filter { $0.field == field }
    }

    // Whether the handed image's loader is signed with Apple's default keys, once its inspection read it; a catalog's
    // image and a URL are read only when the creation unpacks them (ADR-0167).
    public var imageLoaderIsSigned: Bool? {
        guard template?.source == .diskImage, imageInput == .file, let signers = imageInfo?.loaderSigners else {
            return nil
        }
        return !signers.isEmpty
    }

    // A signed loader may still be one Automatic leaves off, as Fedora 44's shim under the 2023 CA alone.
    public var automaticTurnsSecureBootOn: Bool {
        LinuxSecureBoot.startsByDefault(imageInfo?.loaderSigners)
    }

    public var hasErrors: Bool {
        problems.contains { $0.severity == .error }
    }

    public var canCreate: Bool {
        if chosenTemplate != nil || chosenImage != nil {
            return step == .configure && !hasErrors && !isCreating
        }
        if isImport {
            return step == .configure && !hasErrors && !isCreating && !isInspecting && importSurvey != nil
                && importRefusal == nil && importIdentity != nil
        }
        return step == .configure && !hasErrors && !isCreating && !isInspecting
            && (choice?.takesFile != true || installationFile != nil)
            && estimate?.isEnough == true && isEstimateCurrent
    }

    public var isEstimateCurrent: Bool {
        estimate != nil && measured != nil && measured == estimateQuery
    }

    private func refresh() {
        refreshProblems()
        scheduleEstimate()
    }

    private func refreshProblems() {
        if let chosenTemplate {
            problems = Self.nameProblems(name, hostName: hostName, system: chosenTemplate.operatingSystem, taken: taken)
            return
        }
        if chosenImage != nil {
            problems = Self.nameProblems(name, hostName: hostName, system: .linux, taken: taken)
            return
        }
        guard let template = formTemplate, let request else {
            problems = []
            return
        }
        var found = request.problems(
            template: template, host: host, media: fileInfo?.windows, restoreImage: restoreImage,
            freeSpace: estimate?.available, taken: taken,
            imageSize: imageInput == .file ? imageInfo?.virtualSize : nil,
            keyboardLayouts: installedLayouts.isEmpty ? nil : installedLayouts)
        if template.source == .diskImage, imageInput == .url {
            if !imageURL.trimmingCharacters(in: .whitespaces).isEmpty, enteredURL == nil {
                found.append(MachineRequestProblem(.image, .imageNotHTTPS))
            }
            if !checksum.trimmingCharacters(in: .whitespaces).isEmpty, request.checksum == nil {
                found.removeAll { $0.reason == .checksumRequired(offered: nil) }
                found.append(MachineRequestProblem(.image, .checksumInvalid))
            }
        }
        if template.source == .diskImage, imageInput == .file, imageProblem != nil {
            found.append(MachineRequestProblem(.image, .imageRequired))
        }
        if secureBoot == true, imageLoaderIsSigned == false {
            found.append(MachineRequestProblem(.secureBoot, .secureBootNeedsSignedLoader))
        }
        if let userDataProblem, template.takesUserData {
            found.append(userDataProblem)
        }
        // A region given with this Mac's language needs a locale of glibc's in it, which only the Mac's language tells.
        if template.system == .linux, template.takesLocale, let hostLocale {
            let fields: Set<MachineRequestProblem.Field> = [.language, .region, .keyboard, .timeZone]
            found.removeAll { fields.contains($0.field) }
            do {
                _ = try LinuxLocale.resolve(
                    request.locale, host: hostLocale, forAgent: false, languages: template.localeLanguages)
            } catch {
                found += error.problems
            }
        }
        // An IPSW's version is known once its creation has copied it, so its password stays optional here (ADR-0080).
        if choice?.takesFile == true, template.system == .macOS {
            found.removeAll { $0.reason == .passwordRequired }
        }
        if takesPassword, password != passwordConfirmation {
            found.append(MachineRequestProblem(.passwordConfirmation, .passwordsDiffer))
        }
        for share in shares where share.folder == nil {
            found.append(MachineRequestProblem(.shares, .shareNeedsFolder(share.name)))
        }
        if template.source == .otherApp {
            found.removeAll { $0.reason == .identityRequired }
            if importSurvey == nil {
                found.append(MachineRequestProblem(.installationFile, .machineRequired))
            } else if importIdentity == nil {
                found.append(
                    MachineRequestProblem(.identity, pastedUUIDIsInvalid ? .systemUUIDNotUsable : .identityRequired))
            }
        } else if choice?.takesFile == true, installationFile == nil,
            !found.contains(where: { $0.field == .installationFile })
        {
            found.append(MachineRequestProblem(.installationFile, .installationFileRequired))
        }
        problems = found
    }

    // The file chosen in the open panel, which osmatesd checks through its descriptor. A file chosen while another is
    // checked replaces it. A disk image the unpacker refuses stays chosen with the reason (ADR-0090).
    public func chooseFile(_ file: HandedFile) async {
        guard let template, !isCreating else { return }
        // A file chosen or dropped while the form asks for a URL is the image.
        if template.source == .diskImage, imageInput == .url {
            imageInput = .file
        }
        guard let file = template.needsDisc ? checkedDisc(file) : file else { return }
        let inspection = beginInspection(of: file)
        guard template.source == .diskImage else {
            accept(await reading(file, for: template.id), inspection: inspection)
            return
        }
        do {
            let info = try await service.inspectDiskImage(file)
            guard inspection == inspections else { return }
            imageInfo = info
            if let size = info.virtualSize, size > diskSize {
                diskSize = MachineRequest.diskSize(forImage: size)
            }
        } catch {
            guard inspection == inspections else { return }
            if case ServiceError.unsupportedImage(let problem) = error {
                imageProblem = problem.description
            } else {
                installationFile = nil
                failure = error
            }
        }
        isInspecting = false
        refresh()
    }

    private func beginInspection(of file: HandedFile) -> Int {
        inspections += 1
        installationFile = file
        fileInfo = nil
        resetWindows()
        imageInfo = nil
        imageProblem = nil
        fileRowRefusal = nil
        isInspecting = true
        return inspections
    }

    // The worker opens this path at each start without following a link, so it is checked as a disc's (ADR-0204).
    private func checkedDisc(_ file: HandedFile) -> HandedFile? {
        guard let url = file.url else { return file }
        do {
            return HandedFile(handle: file.handle, name: file.name, url: try discChoice(url))
        } catch {
            fileRowRefusal = Explanation(error)
            return nil
        }
    }

    private func reading(_ file: HandedFile, for template: String) async -> Result<InstallationFileInfo, any Error> {
        do {
            return .success(try await service.inspectInstallationFile(file, for: template))
        } catch {
            return .failure(error)
        }
    }

    // What osmatesd read of the file, applied once, whether it was chosen on the form or opened on the first step.
    private func accept(_ result: Result<InstallationFileInfo, any Error>, inspection: Int) {
        guard inspection == inspections else { return }
        switch result {
        case .success(let info):
            fileInfo = info
            fillWindows()
        case .failure(let error):
            installationFile = nil
            failure = error
        }
        isInspecting = false
        refresh()
    }

    // Another kind is refused under the row, which keeps its file and what was typed (ADR-0115, ADR-0122).
    public func chooseFile(_ opened: OpenedFile) async {
        guard step == .configure, !isCreating, let kind = formFileKind else { return }
        switch opened.content {
        case .installationFile(let file, kind):
            await chooseFile(file)
        case .unreadable(let error):
            failure = error
        case .machine(let source, _):
            source.closeAll()
            fileRowRefusal = OpenedFileProblem.wrongKind(kind).explanation(file: opened.name)
        case .installationFile, .otherKind:
            fileRowRefusal = OpenedFileProblem.wrongKind(kind).explanation(file: opened.name)
        }
    }

    // MARK: - A file opened with OSMates or dropped on it (ADR-0122)

    public var isCheckingOpenedFile: Bool {
        if case .checking = openedFile { true } else { false }
    }

    public func takes(_ opened: OpenedFile) -> Bool {
        guard !isCreating else { return false }
        switch step {
        case .chooseSystem: return true
        case .configure: return opened.installationKind.map { $0 == choice?.fileKind } ?? false
        }
    }

    // An ISO opens Windows' form only once osmatesd's reading finds Windows in it, without a second read.
    public func open(_ opened: OpenedFile) async {
        guard takes(opened) else { return }
        // Another app's machine opens the import's form, which reads it (ADR-0117).
        if case .machine(let source, let location) = opened.content {
            await chooseImport(source, at: location)
            return
        }
        if step == .configure, case .installationFile(let file, _) = opened.content {
            await chooseFile(file)
            return
        }
        inspections += 1
        let inspection = inspections
        openedFile = nil
        switch opened.content {
        case .installationFile(let file, let kind):
            guard kind == .iso else {
                guard let choice = choices.first(where: { $0.fileKind == kind }) else { return }
                choose(choice)
                await chooseFile(file)
                return
            }
            guard let windows = choices.first(where: { $0.fileKind == kind && $0.template.needsInstallationFile })
            else { return }
            openedFile = .checking(opened.name)
            let result = await reading(file, for: windows.template.id)
            guard inspection == inspections else { return }
            switch result {
            case .success(let info) where Self.holdsNoWindows(info):
                await openLinux(file, named: opened.name, inspection: inspection)
            case .success:
                openedFile = nil
                choose(windows)
                accept(result, inspection: beginInspection(of: file))
            case .failure(let error):
                openedFile = nil
                failure = error
            }
        case .otherKind:
            openedFile = .refused(OpenedFileProblem.notInstallationFile.explanation(file: opened.name))
        case .unreadable(let error):
            failure = error
        case .machine:
            break
        }
    }

    // An ISO without Windows that the firmware boots on an arm64 loader opens Linux from an ISO with that reading;
    // any other is refused with the reading's reason (ADR-0122 point 11, ADR-0204).
    private func openLinux(_ file: HandedFile, named name: String, inspection: Int) async {
        guard let linux = choices.first(where: { $0.template.needsDisc }) else {
            openedFile = .refused(OpenedFileProblem.notWindowsMedia.explanation(file: name))
            return
        }
        let result = await reading(file, for: linux.template.id)
        guard inspection == inspections else { return }
        openedFile = nil
        switch result {
        case .success(let info) where info.linuxLoader != nil:
            choose(linux)
            guard let disc = checkedDisc(file) else { return }
            accept(result, inspection: beginInspection(of: disc))
        case .success:
            openedFile = .refused(OpenedFileProblem.notWindowsMedia.explanation(file: name))
        case .failure(ServiceError.unsupportedImage(let problem)):
            openedFile = .refused(OpenedFileProblem.notBootableISO(problem.description).explanation(file: name))
        case .failure(let error):
            failure = error
        }
    }

    // A Windows ISO that cannot install still opens Windows' form with its reason; this is media without Windows.
    private static func holdsNoWindows(_ info: InstallationFileInfo) -> Bool {
        if case .unsuitable(let problem)? = info.windows { !problem.holdsWindows } else { false }
    }

    // MARK: - A disk image's URL and the user-data (ADR-0090)

    private var enteredURL: URL? {
        let text = imageURL.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : URL(string: text)
    }

    // The checksum file osmatesd found beside the image's URL, once the URL rests.
    public func useOfferedChecksum() {
        guard let checksumOffer else { return }
        checksum = checksumOffer.absoluteString
    }

    private func urlChanged() {
        offering?.cancel()
        checksumOffer = nil
        refresh()
        guard let url = enteredURL, (try? ImageURL.check(url)) != nil else { return }
        offering = Task {
            try? await Task.sleep(for: timing.checksumOfferDelay)
            guard !Task.isCancelled else { return }
            let offer = try? await service.offeredChecksum(for: url)
            guard !Task.isCancelled, enteredURL == url else { return }
            checksumOffer = offer
        }
    }

    // A user-data file the person chose, checked as cloud-init reads it; gzip is decompressed here.
    public func chooseUserData(_ data: Data, named name: String) {
        guard !isCreating else { return }
        do {
            userData = ChosenUserData(name: name, data: try GuestUserData(data))
            userDataProblem = nil
        } catch {
            userData = nil
            userDataProblem = MachineRequestProblem(.userData, error)
        }
        refresh()
    }

    // A file larger than any user-data's gzip, refused before it is read.
    public func refuseOversizedUserData() {
        guard !isCreating else { return }
        userData = nil
        userDataProblem = MachineRequestProblem(
            .userData, .userDataTooLarge(maximum: UInt64(GuestUserData.maximumSize)))
        refresh()
    }

    public func removeUserData() {
        guard !isCreating else { return }
        userData = nil
        userDataProblem = nil
        refresh()
    }

    // What the estimate is asked for: the form as it is now.
    private struct EstimateQuery: Equatable, Sendable {
        var template: String
        var diskSize: UInt64
        var file: InstallationFileInfo?
        var imageURL: URL?
        var image: DiskImageInfo?
        var volume: MachineVolume.ID?
    }

    private var estimateQuery: EstimateQuery? {
        guard let template else { return nil }
        var query = EstimateQuery(template: template.id, diskSize: diskSize, file: fileInfo, volume: volume)
        if template.needsDisc, !copiesDisc {
            query.file = nil
        }
        if template.source == .diskImage {
            switch imageInput {
            case .file:
                query.image = imageInfo
                query.file = installationFile.map {
                    InstallationFileInfo(name: $0.name, size: imageInfo?.fileSize ?? 0)
                }
            case .url:
                query.file = nil
                query.imageURL = request?.imageURL
            }
        }
        return query
    }

    private func scheduleEstimate() {
        estimating?.cancel()
        // An import's room is checked by osmatesd against what its disk holds (ADR-0117).
        guard !isImport, let query = estimateQuery else { return }
        estimating = Task {
            try? await Task.sleep(for: timing.estimateDelay)
            guard !Task.isCancelled else { return }
            await updateEstimate(query)
        }
    }

    // The welcome's Create asks at once, without the form's rest (ADR-0236).
    public func estimateNow() async {
        estimating?.cancel()
        estimating = nil
        guard let query = estimateQuery else { return }
        await updateEstimate(query)
        refreshProblems()
    }

    // Asks for the space again after it could not be measured.
    public func measureAgain() {
        estimateFailure = nil
        scheduleEstimate()
    }

    // The form's inputs are the query's, so only its problems change with the room.
    private func updateEstimate(_ query: EstimateQuery) async {
        let estimate: StorageEstimate
        do {
            estimate = try await service.storageEstimate(
                template: query.template, diskSize: query.diskSize, file: query.file, imageURL: query.imageURL,
                image: query.image, volume: query.volume)
        } catch {
            guard !Task.isCancelled else { return }
            self.estimate = nil
            measured = nil
            estimateFailure = error
            return
        }
        guard !Task.isCancelled else { return }
        estimateFailure = nil
        measured = query
        let changedSpace = self.estimate?.available != estimate.available
        self.estimate = estimate
        if changedSpace {
            refreshProblems()
        }
    }

    // Starts the creation's job and forgets the password, which only osmatesd keeps, in the Keychain.
    public func create() async -> JobStatus? {
        guard canCreate, let request else { return nil }
        isCreating = true
        do {
            if isImport {
                let job = try await jobs.startJob(.createMachine(request), media: importSource)
                // osmatesd holds its own copies of the descriptors now.
                importSource?.closeAll()
                importSource = nil
                password = ""
                passwordConfirmation = ""
                return job
            }
            // osmatesd downloads an image given by its URL. It opens an ISO to install by hand by its path, and copies
            // it only where Apple Virtualization cannot clone it (ADR-0204).
            let media = takesDiskImage && imageInput == .url ? nil : installationFile
            let job = try await jobs.startJob(.createMachine(request), media: media.map(HandedSource.init))
            password = ""
            passwordConfirmation = ""
            // The sheet closes: neither a second Create nor a waiting file reaches this form (ADR-0122).
            return job
        } catch {
            isCreating = false
            failure = error
            return nil
        }
    }

    // The template's family name, numbered past the names in use with its host name: "Ubuntu 2" and ubuntu-2
    // (ADR-0235 point 6).
    public static func suggestedName(for template: MachineTemplate, avoiding taken: MachineNameIndex) -> MachineNames {
        taken.suggestion(for: template)
    }

    // A clone's names follow a creation's rule (ADR-0033, ADR-0235).
    static func nameProblems(
        _ name: String, hostName: String, system: GuestOperatingSystem, taken: MachineNameIndex
    ) -> [MachineRequestProblem] {
        MachineRequest.nameProblems(
            names: MachineNames(name: name, hostName: hostName), template: nil, taken: taken)
    }

    // A suggestion takes the name and the host name made with it, which follows the name from then on.
    private func suggest(_ names: MachineNames) {
        hostNameEdited = false
        name = names.name
        hostName = names.hostName
    }

    // The host name field: what the person types stays; an emptied field follows the name again.
    public func editHostName(_ text: String) {
        guard !isCreating else { return }
        if text.isEmpty {
            hostNameEdited = false
            hostName = derivedHostName
        } else {
            hostNameEdited = true
            hostName = text
        }
        refresh()
    }

    // Unnumbered: osmatesd checks the host name with the names in use, which the form's problems show.
    private var derivedHostName: String {
        HostName.base(
            from: MachineName.normalized(name), system: system ?? .linux,
            windowsFromISO: formTemplate?.namesWindowsPC ?? false)
    }

    // The system the form makes, which the host name's words and rules follow.
    public var system: GuestOperatingSystem? {
        chosenTemplate?.operatingSystem ?? (chosenImage != nil ? .linux : nil) ?? formTemplate?.system
    }

    // Windows set up from an ISO, which takes the host name as its computer name.
    public var namesWindowsPC: Bool {
        chosenTemplate == nil && chosenImage == nil && formTemplate?.namesWindowsPC == true
    }
}
