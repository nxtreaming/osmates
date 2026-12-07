import Foundation
import OSMatesDomain

// Creations (ADR-0047).
extension MachineLibrary {
    public func creations() async throws -> [MachineCreation] {
        try await storing { try await store.creations() }
    }

    // By identifier, host name or name (ADR-0235 point 7).
    public func creation(named name: String) async throws -> MachineCreation? {
        MachineReference(name).resolve(try await creations(), id: \.id, name: \.name, hostName: { $0.hostName })
    }

    // Checks the request, its name and the space it needs, then records the creation, with a macOS or Windows password
    // in the Keychain, and a Linux password's hash and the user-data in the staging bundle, before anything is
    // downloaded or copied; a Linux password itself is never kept (ADR-0215). A disk image by URL without a checksum is
    // refused with the checksum file found beside it (ADR-0090). A Windows ISO is read first, and what Windows installs
    // resolved from it and the Mac, with the product key in the Keychain (ADR-0115).
    public func beginCreation(_ request: MachineRequest, source: HandedSource?) async throws -> MachineCreation {
        // The system an import's survey finds names its template (ADR-0147 point 1).
        if MachineTemplate.isImport(request.image) {
            return try await beginImport(request, source: source)
        }
        let candidate = try template(named: request.image)
        guard source.map({ $0.file != nil }) ?? true else {
            throw ServiceError.invalidSpecification("\(candidate.title) is made from one file.")
        }
        var file = source?.file
        if let file, candidate.source == .diskImage, store.isInLibrary(file) {
            throw ServiceError.importRefused(.librarySource)
        }
        var request = request
        request.installationFileName = file?.name
        request.volume = try await resolvedVolume(of: request)
        let template: MachineTemplate
        do {
            template = try validate(request)
        } catch ServiceError.imageChecksumRequired(offered: nil) {
            guard let url = request.imageURL else { throw ServiceError.imageChecksumRequired(offered: nil) }
            throw ServiceError.imageChecksumRequired(offered: await images.offeredChecksum(for: url))
        }
        if file != nil, template.source == .cloudImage {
            throw ServiceError.invalidSpecification("\(template.title) is made from its image, not from a file.")
        }
        // The handed ISO is copied in only where Virtualization.framework could not clone it (ADR-0204).
        if template.needsDisc, let disc = request.disc {
            if await copiesDisc(disc, engine: template.engine, machineOn: request.volume) {
                guard file != nil else {
                    throw ServiceError.discUnavailable(disc: DiscFile.name(of: disc), reason: .otherVolume)
                }
            } else {
                file = nil
            }
            request.installationFileName = file?.name
        }
        var windowsSetup: WindowsSetup?
        if template.system == .windows, let file {
            windowsSetup = try await resolveWindows(request, media: try await windowsMedia(of: file, name: file.name))
        }
        let macOSLocale = template.system == .macOS ? try await resolveMacOSLocale(request) : nil
        // Refused before anything is recorded; the Xcode boot reads the app again (ADR-0179).
        if template.setsUpXcode {
            _ = try await xcodeApp(of: request)
        }
        let linuxLocale =
            template.system == .linux && template.takesLocale
            ? try await resolveLinuxLocale(request, languages: template.localeLanguages) : nil
        // The record holds the host name osmatesd made, so a resume and the machine take the same (ADR-0235).
        let names = try await self.names(
            request.name, hostName: request.hostName, system: template.system, windowsFromISO: template.namesWindowsPC)
        request.name = names.name
        request.hostName = names.hostName
        try await reserve(names)
        defer { releaseNames(names) }
        var info: InstallationFileInfo?
        if let file {
            info = InstallationFileInfo(name: file.name, size: try await examining { try await store.size(of: file) })
        }
        try await checkSpace(
            template, diskSize: request.diskSize, file: info, imageURL: request.imageURL, checksum: request.checksum,
            volume: request.volume)
        let creation = MachineCreation(
            request: request, phase: file == nil ? .download : .copy,
            installationFile: info.map { InstallationFileRecord(name: $0.name, size: $0.size) },
            windowsSetup: windowsSetup, macOSLocale: macOSLocale, linuxLocale: linuxLocale)
        try await storing {
            try await stagingBundle { outOfBackups in
                try await store.beginCreation(creation, outOfBackups: outOfBackups)
            }
        }
        do {
            if let userData = request.userData {
                try await store.writeUserData(userData, for: creation.id)
            }
            if let password = request.password, !password.isEmpty {
                if template.system == .linux {
                    if template.takesPassword {
                        try await store.writePasswordHash(LinuxPassword.crypt(password), for: creation.id)
                    }
                } else {
                    try secrets.store(password, for: creation.id.description)
                }
            }
            if windowsSetup?.usesProductKey == true, let key = request.productKey.flatMap(WindowsProductKey.normalized)
            {
                try secrets.store(key, for: Self.productKeyItem(of: creation.id))
            }
        } catch {
            await store.discardStaged(creation.id)
            try? secrets.removeSecret(for: creation.id.description)
            throw ServiceError.storageFailed(String(describing: error))
        }
        return creation
    }

    // The person's product key until the machine joins the library or the creation goes.
    static func productKeyItem(of id: VirtualMachineID) -> String {
        "\(id.description).product-key"
    }

    // In osmatesd's third child, through the descriptor, once the update gate allows a launch (ADR-0093 point 5).
    private func windowsMedia(of file: HandedFile, name: String, creation: String? = nil) async throws -> WindowsMedia {
        try await gate.allowLaunch()
        let reading = try await examining { try await images.windowsMedia(of: file) }
        do {
            return try reading.result()
        } catch {
            throw ServiceError.installationMediaRefused(creation: creation, file: name, error)
        }
    }

    // An agent's machine gets the US keyboard alone (ADR-0077 point 4).
    private func resolveWindows(_ request: MachineRequest, media: WindowsMedia) async throws -> WindowsSetup {
        do {
            return try WindowsSetup.resolve(
                request.windows ?? WindowsChoices(), locale: request.locale ?? LocaleChoices(),
                productKey: request.productKey, media: media, host: await hostLocale.current(),
                forAgent: request.creator != nil)
        } catch {
            throw error.problems.first.map(ServiceError.machineRequestRefused)
                ?? ServiceError.invalidSpecification("The Windows choices cannot be installed from this ISO.")
        }
    }

    // The Mac's values for what the request leaves out, once, so that a Resume does not follow a Mac that moved; the
    // request keeps what was given (ADR-0125).
    private func resolveMacOSLocale(_ request: MachineRequest) async throws -> MacOSLocale {
        do {
            return try MacOSLocale.resolve(
                request.locale, host: await hostLocale.current(),
                installed: await hostLocale.installedKeyboardLayouts(),
                forAgent: request.creator != nil)
        } catch {
            throw error.problems.first.map(ServiceError.machineRequestRefused)
                ?? ServiceError.invalidSpecification("macOS cannot take these languages, region, keyboards and zone.")
        }
    }

    // The same for a Linux machine's cloud-init, within the locales of an image that cannot generate others (ADR-0165).
    private func resolveLinuxLocale(_ request: MachineRequest, languages: [String]?) async throws -> LinuxLocale {
        do {
            return try LinuxLocale.resolve(
                request.locale, host: await hostLocale.current(), forAgent: request.creator != nil,
                languages: languages)
        } catch {
            throw error.problems.first.map(ServiceError.machineRequestRefused)
                ?? ServiceError.invalidSpecification("Linux cannot take these language, region, keyboards and zone.")
        }
    }

    public func update(_ creation: MachineCreation) async throws {
        try await storing { try await store.updateCreation(creation) }
    }

    // Copies a handed file into the staging bundle, once the volume has the space for it.
    public func receiveInstallationFile(
        _ file: HandedFile, for creation: MachineCreation, progress: @escaping ImageProgress
    ) async throws -> MachineCreation {
        let template = try template(named: creation.request.image)
        var creation = creation
        // A file handed again installs the same edition and language, from wherever it holds them (ADR-0115).
        if template.system == .windows, let setup = creation.windowsSetup {
            let media = try await windowsMedia(of: file, name: file.name, creation: creation.name)
            guard let located = setup.located(in: media) else {
                throw ServiceError.installationMediaRefused(
                    creation: creation.name, file: file.name,
                    .lacksEdition(setup.imageEditionID, language: setup.language))
            }
            creation.windowsSetup = located
        }
        let size = try await examining { try await store.size(of: file) }
        try await checkSpace(
            template, diskSize: creation.request.diskSize, file: InstallationFileInfo(name: file.name, size: size),
            volume: creation.request.volume)
        creation.phase = .copy
        creation.mediaStaged = false
        creation.installationFile = InstallationFileRecord(name: file.name, size: size)
        creation.request.installationFileName = file.name
        try await update(creation)
        let bundle = store.stagingBundle(for: creation.id)
        let destination =
            template.needsDisc
            ? bundle.copiedDisc(named: file.name)
            : template.system == .windows ? bundle.installationMedia : bundle.restoreImage
        progress(.copyingInstallationFile(copied: 0, total: size))
        try await resumable(creation, file: installationFileKind(of: creation)) {
            try await examining {
                try await store.receive(file, at: destination) { copied, total in
                    progress(.copyingInstallationFile(copied: copied, total: total))
                }
            }
        }
        creation.mediaStaged = true
        creation.phase = .download
        try await update(creation)
        return creation
    }

    // A Linux machine from its cloud image, or from a disk image handed over as `media` or named by URL, which joins
    // the library. Its disk takes the image's size when the request's is smaller, and the space check runs again
    // with it (ADR-0090).
    public func finishLinuxCreation(
        _ creation: MachineCreation, media: HandedFile? = nil, progress: @escaping ImageProgress
    ) async throws -> MachineConfiguration {
        let template = try template(for: creation.request)
        var creation = creation
        let base: BaseImage
        let source: ImageSource
        if template.source == .diskImage {
            (creation, base) = try await diskImage(creation, file: media, template: template, progress: progress)
            source = ImageSource(
                image: template.id, digest: base.digest.description,
                location: creation.request.imageURL.map(ImageURL.shown) ?? creation.installationFile?.name,
                format: base.info.format, virtualSize: base.info.virtualSize)
        } else {
            (base, source) = try await cloudImage(of: creation, template: template, progress: progress)
        }
        progress(.finishing)
        let made = try await linuxMachine(for: creation, template: template, base: base, source: source)
        let seed = made.seed
        var machine = made.machine
        // The guest's first boot takes the password from this seed, which no start writes again until then (ADR-0215).
        machine.seedHoldsPassword = seed.password?.cryptHash == nil ? nil : true
        let firmware = try await linuxFirmware(for: machine)
        // The seed carries the guest agent of the bundle.
        try await gate.allowLaunch()
        try await storing {
            try await store.stage(machine, rootDiskFrom: base.url, seed: .cloudInit(seed), firmware: firmware)
        }
        try await storing { try await store.commitStaged(machine.id) }
        downloads[creation.id] = nil
        await joinedLibrary(machine)
        return machine
    }

    // A FreeBSD machine from its cloud image on the engine, with the engine's firmware and nuageinit's seed, which the
    // image reads at its first boot; it carries no guest agent (ADR-0207).
    public func finishFreeBSDCreation(_ creation: MachineCreation, progress: @escaping ImageProgress) async throws
        -> MachineConfiguration
    {
        let template = try template(for: creation.request)
        guard template.system == .freeBSD else {
            throw ServiceError.invalidSpecification("\(template.title) is not FreeBSD.")
        }
        let (base, source) = try await cloudImage(of: creation, template: template, progress: progress)
        progress(.finishing)
        var machine = try newMachine(for: creation, template: template)
        if let size = base.info.virtualSize {
            machine.diskSize = max(machine.diskSize, MachineRequest.diskSize(forImage: size))
        }
        try await checkSpace(
            template, diskSize: machine.diskSize, file: nil, imageInfo: base.info, cached: true,
            volume: creation.request.volume)
        machine.source = source
        guard let seed = freeBSDSeed(for: machine) else {
            throw ServiceError.invalidSpecification("A machine from an image needs a network.")
        }
        let firmware = try await fetching { try await images.firmware(.edk2) }
        try await gate.allowLaunch()
        try await storing {
            try await store.stage(machine, rootDiskFrom: base.url, seed: .nuageinit(seed), firmware: firmware)
        }
        try await storing { try await store.commitStaged(machine.id) }
        downloads[creation.id] = nil
        await joinedLibrary(machine)
        return machine
    }

    // No seed: a live system's or the installed system's cloud-init would apply it to the person's system; the agent
    // comes from the OSMATES disc (ADR-0204).
    public func finishLinuxISOCreation(_ creation: MachineCreation) async throws -> MachineConfiguration {
        let template = try template(for: creation.request)
        guard template.needsDisc, let disc = creation.request.disc else {
            throw ServiceError.invalidSpecification("\(template.title) is not installed from an ISO by hand.")
        }
        try checkDisc(disc)
        var machine = try newMachine(for: creation, template: template)
        // Drive 1 holds the copy the creation received in place of an ISO Virtualization.framework cannot clone.
        let copy = creation.installationFile.map { store.bundle(for: machine.id).copiedDisc(named: $0.name) }
        if copy != nil, !creation.mediaStaged {
            throw ServiceError.installationFileNeeded(
                file: DiscFile.name(of: disc), creation: creation.name, kind: .iso)
        }
        try await checkSpace(
            template, diskSize: machine.diskSize, file: nil, fileIsStaged: false, volume: creation.request.volume)
        machine.disc = copy ?? disc
        machine.source = ImageSource(image: template.id, location: DiscFile.name(of: disc))
        let firmware = try await linuxFirmware(for: machine)
        // The OSMATES disc carries the bundle's guest agent.
        try await gate.allowLaunch()
        try await storing { try await store.stageInstalledByHand(machine, firmware: firmware) }
        try await storing { try await store.commitStaged(machine.id) }
        await joinedLibrary(machine)
        return machine
    }

    // A desktop machine, or a template, in its staging bundle, and the spec of its set-up boot, which installs the
    // desktop or seals the template, and turns the machine off. The machine's image is the catalog's template, so that
    // its seed has the desktop (ADR-0136); only this seed seals (ADR-0162).
    public func stageLinuxSetUp(_ creation: MachineCreation, progress: @escaping ImageProgress) async throws
        -> (MachineCreation, MachineConfiguration, VirtualMachineSpec)
    {
        let template = try template(for: creation.request)
        let (base, source) = try await cloudImage(of: creation, template: template, progress: progress)
        let (machine, seed) = try await linuxMachine(for: creation, template: template, base: base, source: source)
        let firmware = try await linuxFirmware(for: machine)
        var creation = creation
        creation.phase = .install
        try await update(creation)
        try await gate.allowLaunch()
        try await storing {
            try await store.stage(machine, rootDiskFrom: base.url, seed: .cloudInit(seed), firmware: firmware)
        }
        var install = machine.spec(in: store.stagingBundle(for: machine.id))
        install.suspension = nil
        return (creation, machine, install)
    }

    // The root disk alone in the installation boot, which the answers name as the machine's engine does; the answers
    // come from the machine's seed, and the worker types what the installer asks on the console, when it asks
    // (ADR-0156, ADR-0173, ADR-0223).
    public func stageLinuxInstall(_ creation: MachineCreation, progress: @escaping ImageProgress) async throws
        -> (MachineCreation, MachineConfiguration, VirtualMachineSpec)
    {
        let template = try template(for: creation.request)
        guard let installer = template.installer else {
            throw ServiceError.invalidSpecification("\(template.title) is not installed from an ISO.")
        }
        let (base, source) = try await cloudImage(of: creation, template: template, progress: progress)
        var machine = try newMachine(for: creation, template: template)
        try await checkSpace(
            template, diskSize: machine.diskSize, file: nil, fileIsStaged: creation.mediaStaged,
            volume: creation.request.volume)
        machine.source = source
        machine.source?.linuxLocale = creation.linuxLocale
        let passwordHash = try await creationPasswordHash(of: creation, template: template)
        machine.account.hasPassword = passwordHash.map { _ in true }
        // The answer disc carries the hash, and leaves the bundle with the creation; the machine's seed never does
        // (ADR-0215).
        guard let seed = seed(for: machine, userData: nil) else {
            throw ServiceError.invalidSpecification("A machine from an image needs a network.")
        }
        var answering = seed
        answering.password = passwordHash.map(LinuxPassword.hash) ?? seed.password
        let disk = LinuxRootDisk(engine: machine.engine)
        let console = LinuxConsole(engine: machine.engine)
        let answers: InstallerAnswers
        let input: ConsoleInput?
        switch installer {
        case .omarchy:
            guard let passwordHash else {
                throw ServiceError.machineRequestRefused(MachineRequestProblem(.password, .passwordRequired))
            }
            let rootPassword = OmarchyAnswers.newPassword()
            answers = .omarchy(
                OmarchyAnswers(
                    hostname: machine.hostName, user: machine.account.user, uid: hostUserID,
                    authorizedKeys: machine.account.authorizedKeys, diskSize: machine.diskSize,
                    rootPasswordHash: SHA512Crypt.hash(rootPassword), userPasswordHash: passwordHash,
                    disk: disk.path))
            input = .signIn(OmarchyAnswers.signIn(hostname: machine.hostName, rootPassword: rootPassword))
        case .ubuntuServer:
            answers = .subiquity(AutoinstallAnswers(seed: answering, disk: disk.path))
            input = .answer(AutoinstallAnswers.confirmation)
        case .fedoraServer:
            answers = .anaconda(
                KickstartAnswers(seed: answering, product: .fedoraServer, disk: disk.name, console: console))
            input = nil
        case .fedoraWorkstation:
            answers = .anaconda(
                KickstartAnswers(seed: answering, product: .fedoraWorkstation, disk: disk.name, console: console))
            input = nil
        case .centOSStream:
            answers = .anaconda(
                KickstartAnswers(seed: answering, product: .centOSStream, disk: disk.name, console: console))
            input = nil
        case .openSUSELeap:
            answers = .agama(AgamaAnswers(seed: answering, disk: disk.path))
            input = nil
        }
        let firmware = try await linuxFirmware(for: machine)
        var creation = creation
        creation.phase = .install
        try await update(creation)
        // The answer disc and the seed carry the guest agent of the bundle.
        try await gate.allowLaunch()
        let bundle = try await storing {
            try await store.stageLinuxInstall(
                machine, media: base.url, answers: answers, seed: seed, firmware: firmware)
        }
        // A resumed installation reuses the staged ISO, so its space check leaves the copy out.
        if !creation.mediaStaged {
            creation.mediaStaged = true
            try await update(creation)
        }
        var install = machine.spec(in: bundle)
        install.suspension = nil
        install.disks = install.disks.filter { $0.image != bundle.seed }
        install.discDrives = [
            DiscDrive(disc: bundle.installationMedia, isRequired: true),
            DiscDrive(disc: bundle.answerFile, isRequired: true),
        ]
        install.consoleInput = input
        return (creation, machine, install)
    }

    // EDK2 for a Linux machine on the engine, which its bundle keeps; Apple Virtualization's store is made at its first
    // start (ADR-0187).
    private func linuxFirmware(for machine: MachineConfiguration) async throws -> UEFIFirmware? {
        guard let package = LinuxCreationPlan(engine: machine.engine, host: host).firmware else { return nil }
        return try await fetching { try await images.firmware(package) }
    }

    // The template's catalog image from the cache, downloaded first when it is not there.
    private func cloudImage(
        of creation: MachineCreation, template: MachineTemplate, progress: @escaping ImageProgress
    ) async throws -> (BaseImage, ImageSource) {
        guard let image = catalog.first(where: { $0.id == template.image }) else {
            throw ServiceError.unknownImage(template.image)
        }
        let limit = try await room(for: template, machineOn: creation.request.volume)
        let base = try await resumable(creation, file: nil) {
            try await fetching { try await images.baseImage(of: image, limit: limit, progress: progress) }
        }
        return (
            base, ImageSource(image: template.id, digest: base.digest.description, virtualSize: base.info.virtualSize)
        )
    }

    private func linuxMachine(
        for creation: MachineCreation, template: MachineTemplate, base: BaseImage, source: ImageSource
    ) async throws -> (machine: MachineConfiguration, seed: CloudInitSeed) {
        var machine = try newMachine(for: creation, template: template)
        if let size = base.info.virtualSize {
            machine.diskSize = max(machine.diskSize, MachineRequest.diskSize(forImage: size))
        }
        try await checkSpace(
            template, diskSize: machine.diskSize, file: nil, imageInfo: base.info, cached: true,
            volume: creation.request.volume)
        machine.source = source
        machine.source?.linuxLocale = creation.linuxLocale
        // OSMates' own engine starts Linux without Secure Boot, and Apple Virtualization's needs macOS 27, which the
        // request's check refused to ask for.
        if LinuxCreationPlan(engine: machine.engine, host: host).setsSecureBoot {
            do {
                machine.secureBoot = try LinuxSecureBoot.forNewMachine(
                    requested: creation.request.secureBoot, signers: base.info.loaderSigners,
                    loader: base.info.bootLoader)
            } catch {
                throw ServiceError.secureBootNeedsSignedLoader(loader: base.info.bootLoader)
            }
        }
        let userData = try await storing { try await store.userData(of: creation.id) }
        let passwordHash = try await creationPasswordHash(of: creation, template: template)
        machine.account.hasPassword = passwordHash.map { _ in true }
        guard
            let seed = seed(
                for: machine, userData: userData, passwordHash: passwordHash, sealing: template.becomesTemplate)
        else {
            throw ServiceError.invalidSpecification("A machine from an image needs a network.")
        }
        return (machine, seed)
    }

    // A desktop's creation that lacks one, as one begun before desktops took a password, stops here (ADR-0215).
    private func creationPasswordHash(of creation: MachineCreation, template: MachineTemplate) async throws -> String? {
        let hash = try await storing { try await store.passwordHash(of: creation.id) }
        if hash == nil, template.needsPassword {
            throw ServiceError.machineRequestRefused(MachineRequestProblem(.password, .passwordRequired))
        }
        return hash
    }

    // A download resolves its digest once and records it, so that a resume fetches no checksum file again; a handed
    // file is hashed and unpacked through its descriptor, and its creation stays `copy` until the cache has it.
    private func diskImage(
        _ creation: MachineCreation, file: HandedFile?, template: MachineTemplate, progress: @escaping ImageProgress
    ) async throws -> (MachineCreation, BaseImage) {
        var creation = creation
        let limit = try await room(for: template, machineOn: creation.request.volume)
        if let url = creation.request.imageURL {
            guard let checksum = creation.request.checksum else {
                throw ServiceError.imageChecksumRequired(offered: await images.offeredChecksum(for: url))
            }
            let digest: FileDigest
            if let recorded = creation.imageDigest {
                digest = recorded
            } else {
                digest = try await fetching { try await images.resolveDigest(checksum, image: url) }
                creation.imageDigest = digest
                try await update(creation)
            }
            downloads[creation.id] = digest
            let base = try await resumable(creation, file: nil) {
                try await fetching {
                    try await images.diskImage(
                        .download(url, checksum: checksum), file: nil, digest: digest, limit: limit, progress: progress)
                }
            }
            return (creation, base)
        }
        let name = creation.installationFile?.name ?? creation.request.installationFileName ?? creation.name
        var known = creation.mediaStaged ? creation.imageDigest : nil
        if file == nil, let digest = known, await !images.isCached(digest) {
            // The cache lost the unpacked image, as when it was cleared: the creation needs its file again.
            known = nil
            creation.mediaStaged = false
            creation.phase = .copy
            try await update(creation)
        }
        guard file != nil || known != nil else {
            throw ServiceError.installationFileNeeded(file: name, creation: creation.name, kind: .diskImage)
        }
        let base: BaseImage
        do {
            base = try await resumable(creation, file: .diskImage) {
                try await examining {
                    try await images.diskImage(
                        .file(name: name), file: file, digest: known, limit: limit, progress: progress)
                }
            }
        } catch let needed as DiskImageFileNeeded {
            throw ServiceError.installationFileNeeded(file: needed.file, creation: creation.name, kind: .diskImage)
        }
        if !creation.mediaStaged || creation.imageDigest != base.digest {
            creation.imageDigest = base.digest
            creation.mediaStaged = true
            creation.phase = .download
            try await update(creation)
        }
        return (creation, base)
    }

    // What a creation's download and unpacked disk may take of the image cache's volume, the startup volume's: the room
    // left once its first boot has its own, when the machine is made there too.
    private func room(for template: MachineTemplate, machineOn volume: String?) async throws -> UInt64 {
        let space = try await libraryVolume(on: nil)
        let firstBoot = volume == nil ? template.installedSize : 0
        return space.available - min(space.available, firstBoot)
    }

    // What the unpacker reads of a handed disk image, before a creation (ADR-0090).
    public func inspectDiskImage(_ file: HandedFile) async throws -> DiskImageInfo {
        try await gate.allowLaunch()
        return try await examining { try await images.inspect(file) }
    }

    // A checksum file beside an https image that lists it, for the person to pass.
    public func offeredChecksum(for url: URL) async throws -> URL? {
        try Self.checkImageURL(url)
        return await images.offeredChecksum(for: url)
    }

    // A URL the Mac is asked to fetch from (ADR-0090).
    private static func checkImageURL(_ url: URL) throws {
        do {
            try ImageURL.check(url)
        } catch {
            throw ServiceError.machineRequestRefused(MachineRequestProblem(.image, error))
        }
    }

    // A macOS machine in its staging bundle, and the spec that installs macOS into it from the newest restore image
    // or the IPSW handed over, which the creation copied.
    public func stageMacOS(_ creation: MachineCreation, progress: @escaping ImageProgress) async throws
        -> (MachineCreation, MachineConfiguration, VirtualMachineSpec)
    {
        let template = try template(named: creation.request.image)
        var creation = creation
        let image: RestoreImage
        let file: URL
        if let handed = creation.installationFile {
            guard creation.mediaStaged else {
                throw ServiceError.installationFileNeeded(file: handed.name, creation: creation.name, kind: .ipsw)
            }
            file = store.stagingBundle(for: creation.id).restoreImage
            do {
                image = try await restoreImages.image(at: file)
            } catch let problem as RestoreImageProblem {
                throw ServiceError.restoreImageRefused(creation: creation.name, file: handed.name, problem)
            } catch {
                throw ServiceError.imageUnavailable("\(handed.name): \(error)")
            }
            if let problem = image.problem(on: host.macOS) {
                throw ServiceError.restoreImageRefused(creation: creation.name, file: handed.name, problem)
            }
            creation.restoreImage = image
        } else {
            if let known = creation.restoreImage {
                image = known
            } else {
                image = try await latestRestoreImage()
                creation.restoreImage = image
                try await update(creation)
            }
            // Before the download (ADR-0221).
            if let problem = image.problem(on: host.macOS) {
                throw ServiceError.restoreImageRefused(
                    creation: creation.name, file: image.url.lastPathComponent, problem)
            }
            file = try await resumable(creation, file: nil) {
                try await fetching { try await images.restoreImage(image, progress: progress) }
            }
        }
        // The record keeps no password: the Keychain does.
        var request = creation.request
        request.password = try password(ofCreation: creation.id)
        try validate(request, restoreImage: image)
        // Setup Assistant asks an image older than macOS 27, or on a Mac older than macOS 27, which a given value refused
        // above (ADR-0125, ADR-0221).
        if !image.providesAccount(on: host.macOS) {
            creation.macOSLocale = nil
        }
        var machine = try newMachine(for: creation, template: template)
        machine.source = ImageSource(
            image: template.id, build: image.build, version: image.version, installedOn: hostBuild,
            macOSLocale: creation.macOSLocale)
        machine.requirements = MachineRequirements(image)
        creation.phase = .install
        try await update(creation)
        let bundle = try await storing { try await store.stage(machine) }
        var install = machine.spec(in: bundle)
        install.suspension = nil
        install.boot = .macOS(
            MacOSBoot(
                hardwareModel: bundle.hardwareModel, auxiliaryStorage: bundle.auxiliaryStorage, restoreImage: file))
        install.network = nil
        // The installer's configuration has no USB controller (ADR-0152).
        install.discDrives = nil
        return (creation, machine, install)
    }

    // Every set-up boot carries the options: macOS reads them on its first boot only, and before 27 never (ADR-0080);
    // a Mac older than macOS 27 has none to give (ADR-0221).
    public func setUpSpec(for creation: MachineCreation, machine: MachineConfiguration) throws -> VirtualMachineSpec? {
        guard creation.restoreImage?.providesAccount(on: host.macOS) == true else { return nil }
        guard let password = try password(ofCreation: creation.id), !password.isEmpty else {
            throw ServiceError.invalidSpecification(MachineRequestProblem(.password, .passwordRequired).description)
        }
        var spec = machine.spec(in: store.stagingBundle(for: creation.id))
        spec.suspension = nil
        spec.discDrives = nil
        spec.provisioning = GuestProvisioning(
            fullName: machine.account.user, user: machine.account.user, password: password,
            enablesRemoteLogin: machine.account.enablesRemoteLogin, locale: creation.macOSLocale)
        return spec
    }

    // The Mac's Xcode as it is now, which the request named when the creation began (ADR-0179).
    public func xcodeApp(of creation: MachineCreation) async throws -> XcodeApp {
        try await xcodeApp(of: creation.request)
    }

    private func xcodeApp(of request: MachineRequest) async throws -> XcodeApp {
        let path = (request.xcode ?? XcodeRequest()).path
        do {
            return try await hostXcode.xcode(at: path)
        } catch let reason as MachineRequestProblem.Reason {
            throw ServiceError.machineRequestRefused(MachineRequestProblem(.xcode, reason))
        }
    }

    // The staged machine as the set-up left it, with Xcode's folder shared read-only for this boot alone and no
    // provisioning, which macOS read at its first boot (ADR-0179).
    public func xcodeSetUpSpec(for creation: MachineCreation, machine: MachineConfiguration, xcode: XcodeApp)
        -> VirtualMachineSpec
    {
        var spec = machine.spec(in: store.stagingBundle(for: creation.id))
        spec.suspension = nil
        spec.discDrives = nil
        spec.provisioning = nil
        spec.shares = (spec.shares ?? []) + [XcodeSetUp.share(of: xcode)]
        return spec
    }

    // Resume then runs the Xcode boot again, never the installation or the set-up.
    public func beginXcodeSetUp(_ creation: MachineCreation) async throws -> MachineCreation {
        var creation = creation
        creation.phase = .xcode
        try await update(creation)
        return creation
    }

    // The Xcode that was copied, which the template and every machine made from it name.
    public func recordXcode(_ xcode: XcodeApp, of id: VirtualMachineID) async throws {
        var machine = try await storing { try await store.stagedConfiguration(of: id) }
        machine.source?.xcode = xcode
        try await storing { [machine] in try await store.updateStaged(machine) }
    }

    // What the guest did not set, of the values its set-up was given, which the staged machine keeps (ADR-0125).
    public func recordSetUp(_ notSet: MacOSLocale.NotSet, of id: VirtualMachineID) async throws {
        var machine = try await storing { try await store.stagedConfiguration(of: id) }
        guard var locale = machine.source?.macOSLocale else { return }
        locale.notSet = locale.notSet(among: notSet)
        machine.source?.macOSLocale = locale
        try await storing { try await store.updateStaged(machine) }
    }

    public func stagedMachine(of creation: MachineCreation) async throws -> MachineConfiguration {
        try await storing { try await store.stagedConfiguration(of: creation.id) }
    }

    // Resume then runs the set-up again without installing again.
    public func beginSetUp(_ creation: MachineCreation) async throws -> MachineCreation {
        var creation = creation
        creation.phase = .setUp
        try await update(creation)
        return creation
    }

    // A Windows machine in its staging bundle beside the installation media it copied, and the spec that runs Setup:
    // the answer disc, which boots it, in the first drive, port 4, and the media in the second, both OSMates' own
    // (ADR-0152).
    public func stageWindows(_ creation: MachineCreation) async throws
        -> (MachineCreation, MachineConfiguration, VirtualMachineSpec)
    {
        let template = try template(named: creation.request.image)
        guard creation.mediaStaged else {
            throw ServiceError.installationFileNeeded(
                file: creation.installationFile?.name ?? "the ISO image", creation: creation.name, kind: .iso)
        }
        guard let password = try password(ofCreation: creation.id), !password.isEmpty else {
            throw ServiceError.invalidSpecification("A Windows machine needs a password for its account.")
        }
        guard let setup = creation.windowsSetup else {
            throw ServiceError.invalidSpecification("\(creation.name) has no Windows setup recorded.")
        }
        let productKey =
            setup.usesProductKey
            ? try mapStorageErrors {
                try secrets.secret(for: Self.productKeyItem(of: creation.id))
            } : nil
        if setup.usesProductKey, productKey == nil {
            throw ServiceError.invalidSpecification("The product key of \(creation.name) is no longer in the Keychain.")
        }
        let firmware = try await fetching { try await images.firmware(.edk2SecureBoot) }
        // The answer disc carries the bundle's drivers and agent.
        try await gate.allowLaunch()
        var machine = try newMachine(for: creation, template: template)
        machine.source = ImageSource(image: WindowsInstallation.catalogID, build: setup.build, windows: setup)
        // The first logon installs the app's driver set from the answer disc (ADR-0114).
        machine.windowsDrivers = .setup(of: .current)
        machine.firmware = try await firmwareRecord(of: firmware)
        let answers = WindowsAnswerFile(
            computerName: machine.hostName.uppercased(), user: machine.account.user, password: password,
            scale: machine.display?.scale ?? 1, setup: setup, productKey: productKey)
        // Local time in the zone the answer file installs, at staging, daylight saving included (ADR-0065).
        let clock = setup.clockOffset(at: .now) ?? RealTimeClockOffset(seconds: 0)
        var creation = creation
        creation.phase = .install
        try await update(creation)
        let bundle: MachineBundle
        do {
            bundle = try await storing {
                try await store.stageWindows(machine, firmware: firmware, answerFile: answers, clock: clock)
            }
        } catch let problem as WindowsMediaProblem {
            throw ServiceError.installationMediaRefused(
                creation: creation.name, file: creation.installationFile?.name ?? "the ISO image", problem)
        }
        var install = machine.spec(in: bundle)
        install.suspension = nil
        install.discDrives = [
            DiscDrive(disc: bundle.answerFile, isRequired: true),
            DiscDrive(disc: bundle.installationMedia, isRequired: true),
        ]
        // Setup installs what the media holds, and asks for no account of Microsoft's, without a network.
        install.network = nil
        return (creation, machine, install)
    }

    // An installation starts over on a fresh disk, TPM and variable store, from the files the creation staged.
    public func restage(_ creation: MachineCreation) async throws {
        try await storing { try await store.restageInstall(creation.id) }
    }

    // A handed file that cannot install its system goes with what was staged from it; the creation keeps its name,
    // request and Keychain password, and waits for another file (ADR-0104).
    public func refuseInstallationFile(_ creation: MachineCreation, explanation: Explanation) async {
        try? await store.discardInstallationFile(creation.id)
        var refused = creation
        refused.mediaStaged = false
        refused.phase = .copy
        refused.restoreImage = nil
        refused.failure = explanation
        try? await update(refused)
    }

    public nonisolated func installationFileKind(of creation: MachineCreation) -> InstallationFileKind? {
        guard let template = try? template(named: creation.request.image) else { return nil }
        return switch template.source {
        case .diskImage: .diskImage
        case .cloudImage: nil
        case .installerDisc: creation.installationFile == nil ? nil : .iso
        case .restoreImage: .ipsw
        case .installationMedia: .iso
        case .otherApp: .machine
        }
    }

    public func commitStaged(_ machine: MachineConfiguration) async throws {
        try await storing { try await store.commitStaged(machine.id) }
        try? secrets.removeSecret(for: Self.productKeyItem(of: machine.id))
        await dropPasswordHash(of: machine)
        await joinedLibrary(machine)
    }

    // A template's creation joins the library as a template once its set-up boot has sealed it (ADR-0162).
    public func commitStagedTemplate(_ id: VirtualMachineID, at date: Date = .now) async throws
        -> MachineConfiguration
    {
        var machine = try await storing { try await store.stagedConfiguration(of: id) }
        machine.templateSince = MachineConfiguration.wholeSeconds(date)
        try await storing { [machine] in try await store.updateStaged(machine) }
        try await storing { try await store.commitStaged(id) }
        await joinedLibrary(machine)
        return machine
    }

    // The machine an installation a previous osmatesd started made.
    public func commitCreation(_ id: VirtualMachineID) async throws -> MachineConfiguration {
        try await storing { try await store.commitStaged(id) }
        try? secrets.removeSecret(for: Self.productKeyItem(of: id))
        guard let machine = try await machines().first(where: { $0.id == id }) else {
            throw ServiceError.unknownMachine(id)
        }
        await dropPasswordHash(of: machine)
        await joinedLibrary(machine)
        return machine
    }

    // The lock an installation's worker holds on the staging bundle, and the process that holds it (ADR-0063).
    public nonisolated func workerLock(of id: VirtualMachineID) -> URL {
        store.stagingBundle(for: id).workerLock
    }

    // The lock the worker of a library machine holds on its bundle, and its holder (ADR-0093 point 14).
    public nonisolated func machineLock(of id: VirtualMachineID) -> URL {
        store.bundle(for: id).workerLock
    }

    public func holder(of id: VirtualMachineID) async -> WorkerLock? {
        guard let holder = await bundleLock.holder(at: machineLock(of: id)), holder.pid > 0 else { return nil }
        return holder
    }

    public func installWorker(of id: VirtualMachineID) async -> Int32? {
        guard let pid = await bundleLock.holder(at: workerLock(of: id))?.pid, pid > 0 else { return nil }
        return pid
    }

    // A creation's staging bundle goes, its record with it, and its password. False when it had no record, as when
    // the creation joined the library meanwhile, whose password stays the machine's. A delete also removes its disk
    // image download's partial file, unless another creation fetches the same (ADR-0090).
    @discardableResult
    public func discardCreation(_ id: VirtualMachineID, removingPartial: Bool = false) async -> Bool {
        let creations = (try? await store.creations()) ?? []
        let record = creations.first { $0.id == id }
        let digest = downloads.removeValue(forKey: id) ?? record.flatMap(Self.downloadDigest)
        guard await store.discardStaged(id) else { return false }
        try? secrets.removeSecret(for: id.description)
        try? secrets.removeSecret(for: Self.productKeyItem(of: id))
        if removingPartial, let digest,
            !creations.contains(where: { $0.id != id && Self.downloadDigest(of: $0) == digest })
        {
            await images.removePartial(digest)
        }
        return true
    }

    private static func downloadDigest(of creation: MachineCreation) -> FileDigest? {
        guard creation.request.imageURL != nil else { return nil }
        if let digest = creation.imageDigest { return digest }
        if case .digest(let digest) = creation.request.checksum { return digest }
        return nil
    }

    // What a file handed over for a template is, before a creation copies or unpacks it. An IPSW is loaded only from
    // its copy: the framework takes a path, and osmatesd has none to the person's file. A Windows ISO is read, and
    // comes with what its creation would install by default for the person (ADR-0115).
    public func inspect(_ file: HandedFile, for templateID: String) async throws -> InstallationFileInfo {
        let template = try template(named: templateID)
        guard template.source != .cloudImage else {
            throw ServiceError.invalidSpecification("\(template.title) is made from its image, not from a file.")
        }
        var info = InstallationFileInfo(
            name: file.name, size: try await examining { try await store.size(of: file) })
        if template.source == .installerDisc {
            try await gate.allowLaunch()
            info.linuxLoader = try await examining { try await images.installerDisc(of: file) }.bootLoader
            return info
        }
        guard template.system == .windows else { return info }
        try await gate.allowLaunch()
        let reading = try await examining { try await images.windowsMedia(of: file) }
        info.windows = reading
        if let media = reading.media {
            let host = await hostLocale.current()
            info.windowsDefaults = try? WindowsSetup.resolve(
                WindowsChoices(), productKey: nil, media: media, host: host, forAgent: false, requiringKey: false)
        }
        return info
    }

    // A disk image's estimate takes the server's size for a URL, or the file's, until inspection knows what its disk
    // allocates (ADR-0090).
    public func estimate(
        template id: String, diskSize: UInt64, file: InstallationFileInfo?, imageURL: URL? = nil,
        image: DiskImageInfo? = nil, volume: String? = nil
    ) async throws -> StorageEstimate {
        if let imageURL {
            try Self.checkImageURL(imageURL)
        }
        var target: MachineVolume?
        if let volume {
            target = try await self.volume(named: volume)
        }
        return try await estimate(
            template(named: id), diskSize: diskSize, file: file, restoreImage: nil, imageURL: imageURL,
            imageInfo: image, volume: target?.isStartup == false ? target?.id : nil
        ).machine
    }

    // The estimate of the machine's volume, and on another volume the image cache's: what the download and the
    // unpacked image take there, when the cache is on the startup volume (ADR-0159).
    private struct CreationRoom {
        var machine: StorageEstimate
        var cache: StorageEstimate?

        var shortfall: StorageEstimate? {
            [cache, machine].compactMap(\.self).first { !$0.isEnough }
        }
    }

    // A macOS creation without a file downloads `restoreImage`, or else Apple's newest. A download counts only what
    // an earlier attempt did not keep. A disk image unpacks to about four times its download, at most its disk.
    // `fileIsStaged` leaves out the copy of a handed file or an installer's ISO that the staging bundle holds. The
    // download and the unpacked image go to the image cache. On the startup volume they count against the machine's
    // volume; on another one, which gets a copy of the unpacked image, against the cache's when that is the startup
    // volume, and a cache elsewhere stops its download with its volume's name when it fills (ADR-0104, ADR-0159).
    private func estimate(
        _ template: MachineTemplate, diskSize: UInt64, file: InstallationFileInfo?, restoreImage: RestoreImage?,
        fileIsStaged: Bool = false, imageURL: URL? = nil, checksum: ImageChecksum? = nil, digest: FileDigest? = nil,
        imageInfo: DiskImageInfo? = nil, cached: Bool = false, volume target: String? = nil
    ) async throws -> CreationRoom {
        let volume = try await libraryVolume(on: target)
        var download: UInt64 = 0
        let system = template.installedSize
        var mediaCopy = fileIsStaged ? 0 : file?.size ?? 0
        // The unpacked image the cache gains, and the copy another volume takes of one the cache has.
        var unpacked: UInt64 = 0
        var copy: UInt64 = 0
        switch template.source {
        case .diskImage:
            mediaCopy = 0
            var known = digest
            if known == nil, case .digest(let given) = checksum {
                known = given
            }
            var isCached = cached
            if !isCached, let known {
                isCached = await images.isCached(known)
            }
            guard !isCached else {
                copy = imageInfo?.unpackedSize(disk: diskSize) ?? 0
                break
            }
            if let imageURL {
                let size = await downloadSize(of: imageURL) ?? 0
                var kept: UInt64 = 0
                if let known {
                    kept = await images.downloadedPart(of: known)
                }
                download = size - min(size, kept)
                unpacked = (imageInfo ?? DiskImageInfo(format: .raw, fileSize: size)).unpackedSize(disk: diskSize)
            } else if let file {
                var info = imageInfo ?? DiskImageInfo(format: .raw)
                info.fileSize = info.fileSize ?? file.size
                unpacked = info.unpackedSize(disk: diskSize)
            }
        case .cloudImage where template.installer != nil:
            // An installer's ISO is kept as downloaded, and the staging bundle clones it from a cache on the library's
            // volume, or copies it unless an earlier attempt did. A cache on another volume than the startup library's
            // takes the download, which stops with that volume's name when it fills (ADR-0156).
            guard let image = catalog.first(where: { $0.id == template.image }) else { break }
            let cached = await images.isCached(image)
            let cacheIsHere = target == nil ? await store.isOnLibraryVolume(images.directory, on: nil) : false
            if !cached, cacheIsHere || target != nil {
                let size = await downloadSize(of: image.url) ?? template.downloadSize
                download = size - min(size, await images.downloadedPart(of: image))
            }
            if !cacheIsHere, !fileIsStaged {
                mediaCopy = cached ? template.downloadSize : await downloadSize(of: image.url) ?? template.downloadSize
            }
        case .cloudImage:
            guard let image = catalog.first(where: { $0.id == template.image }) else { break }
            if await images.isCached(image) {
                copy = template.unpackedSize
            } else {
                let size = await downloadSize(of: image.url) ?? template.downloadSize
                let kept = await images.downloadedPart(of: image)
                download = size - min(size, kept)
                unpacked = template.unpackedSize
            }
        case .restoreImage where file == nil:
            var image = restoreImage
            if image == nil {
                image = try? await latestRestoreImage()
            }
            if let image {
                if await !images.isCached(image) {
                    let size = await downloadSize(of: image.url) ?? template.downloadSize
                    let kept = await images.downloadedPart(of: image)
                    download = size - min(size, kept)
                }
            } else {
                download = template.downloadSize
            }
        case .restoreImage, .installationMedia, .otherApp, .installerDisc:
            break
        }
        guard target != nil else {
            return CreationRoom(
                machine: StorageEstimate(
                    volumeName: volume.name, available: volume.available, download: download, mediaCopy: mediaCopy,
                    system: system + unpacked, diskSize: diskSize))
        }
        let machine = StorageEstimate(
            volumeName: volume.name, available: volume.available, download: 0, mediaCopy: mediaCopy,
            system: system + unpacked + copy, diskSize: diskSize)
        guard download + unpacked > 0, await store.isOnLibraryVolume(images.directory, on: nil) else {
            return CreationRoom(machine: machine)
        }
        let cache = try await libraryVolume(on: nil)
        return CreationRoom(
            machine: machine,
            cache: StorageEstimate(
                volumeName: cache.name, available: cache.available, download: download, mediaCopy: 0,
                system: unpacked, diskSize: 0))
    }

    // Before a resumed creation goes on, from its record: a file it was handed is staged, or is handed again and
    // checked as it is received, an installer's ISO is copied again only when it is not staged, and a macOS download
    // goes on with the image it began.
    public func checkSpace(for creation: MachineCreation) async throws {
        // Its system is on its disk already.
        guard creation.phase != .setUp else { return }
        if let survey = creation.importSurvey {
            return try await checkImportRoom(
                survey, otherDisks: creation.request.importOtherDisks != false, volume: creation.request.volume)
        }
        let staged = creation.installationFile.map { InstallationFileInfo(name: $0.name, size: $0.size) }
        try await checkSpace(
            template(named: creation.request.image), diskSize: creation.request.diskSize, file: staged,
            restoreImage: creation.restoreImage, fileIsStaged: staged != nil || creation.mediaStaged,
            imageURL: creation.request.imageURL, checksum: creation.request.checksum, digest: creation.imageDigest,
            volume: creation.request.volume)
    }

    private func checkSpace(
        _ template: MachineTemplate, diskSize: UInt64, file: InstallationFileInfo?, restoreImage: RestoreImage? = nil,
        fileIsStaged: Bool = false, imageURL: URL? = nil, checksum: ImageChecksum? = nil, digest: FileDigest? = nil,
        imageInfo: DiskImageInfo? = nil, cached: Bool = false, volume: String? = nil
    ) async throws {
        func measure() async throws -> CreationRoom {
            try await self.estimate(
                template, diskSize: diskSize, file: file, restoreImage: restoreImage, fileIsStaged: fileIsStaged,
                imageURL: imageURL, checksum: checksum, digest: digest, imageInfo: imageInfo, cached: cached,
                volume: volume)
        }
        var room = try await measure()
        if room.shortfall != nil, await store.settleDeletes(within: Self.deleteWait) {
            room = try await measure()
        }
        if let short = room.shortfall {
            throw ServiceError.insufficientSpace(
                needed: short.needed, available: short.available, volume: short.volumeName, purpose: .creation)
        }
    }

    // A check that comes up short right after a delete waits this long for the space to come back (ADR-0053).
    static let deleteWait = Duration.seconds(120)

    // Before a library machine starts, is cloned or has a snapshot taken, on either engine: the room a
    // Virtualization.framework machine continues at, free now, so that it does not pause at once and so that the
    // writes a clone or a snapshot makes take new room (ADR-0073). A snapshot with memory, `.memory`, also needs the
    // room to save it (ADR-0064). A check that comes up short waits for the trash first, as a creation's does.
    // A growth also needs `needing` of the space for important use, as a creation needs its whole disk (ADR-0088).
    public func checkRoom(_ purpose: SpacePurpose, for machine: MachineConfiguration, needing: UInt64 = 0)
        async throws
    {
        var volume = try await libraryVolume(of: machine)
        let toRun = roomToRun()
        if Self.shortfall(of: volume, for: purpose, memorySize: machine.memorySize, needing: needing, toRun: toRun)
            != nil, await store.settleDeletes(within: Self.deleteWait)
        {
            volume = try await libraryVolume(of: machine)
        }
        if let refusal = Self.shortfall(
            of: volume, for: purpose, memorySize: machine.memorySize, needing: needing, toRun: toRun)
        {
            throw refusal
        }
    }

    private static func shortfall(
        of volume: LibraryVolume, for purpose: SpacePurpose, memorySize: UInt64, needing: UInt64, toRun: UInt64
    ) -> ServiceError? {
        if volume.free < toRun {
            return .insufficientSpace(
                needed: toRun, available: volume.free, volume: volume.name,
                purpose: purpose == .memory ? .snapshot : purpose)
        }
        let memory = SavedStateFiles.spaceNeeded(forMemory: memorySize)
        if purpose == .memory, volume.available < memory {
            return .insufficientSpace(
                needed: memory, available: volume.available, volume: volume.name, purpose: .memory)
        }
        if volume.available < needing {
            return .insufficientSpace(
                needed: needing, available: volume.available, volume: volume.name, purpose: purpose)
        }
        return nil
    }

    private func downloadSize(of url: URL) async -> UInt64? {
        if let known = downloadSizes[url] { return known }
        let size = await images.downloadSize(of: url)
        downloadSizes[url] = size
        return size
    }

    private func password(ofCreation id: VirtualMachineID) throws -> String? {
        try mapStorageErrors { try secrets.secret(for: id.description) }
    }

    private func newMachine(for creation: MachineCreation, template: MachineTemplate) throws -> MachineConfiguration {
        let request = creation.request
        let user = request.user ?? defaultUser
        var machine = MachineConfiguration(
            id: creation.id,
            name: request.name,
            hostName: creation.hostName,
            operatingSystem: template.system,
            cpuCount: request.cpuCount,
            memorySize: request.memorySize,
            diskSize: request.diskSize,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: request.display ?? template.display,
            account: GuestAccount(
                user: user, authorizedKeys: request.authorizedKeys, enablesRemoteLogin: request.enablesRemoteLogin),
            engine: template.engine,
            clipboard: request.clipboard ?? .standard(for: template.system),
            creator: request.creator,
            lastBuild: appBuild,
            egress: request.egress.flatMap { $0 == .open ? nil : $0 }
        )
        if template.sound {
            machine.sound = Self.newSound(muted: request.creator != nil)
        }
        if let shares = request.shares, !shares.isEmpty {
            try checkShares(shares)
            machine.shares = shares
        }
        // A request that asks for it where it can't be is refused by the check below; a template's default needs this
        // Mac to offer it (ADR-0221). Windows has it unless the request turns it off (ADR-0193).
        let offersGraphics = host.offers(.acceleratedGraphics, engine: machine.engine, system: machine.operatingSystem)
        if let asked = request.acceleratedGraphics {
            MachineSettingChange.acceleratedGraphics(asked).apply(to: &machine)
        } else if template.acceleratedGraphics, machine.takesAcceleratedGraphics, offersGraphics {
            machine.acceleratedGraphics = true
        }
        do {
            try machine.validate()
            try GuestUserName.validate(user)
        } catch {
            throw ServiceError.invalidSpecification(String(describing: error))
        }
        return machine
    }

    // A machine's sound, with the microphone off whoever makes it (ADR-0099, ADR-0144).
    static func newSound(muted: Bool) -> SoundSettings {
        SoundSettings(muted: muted, microphone: false)
    }

    // A name belongs to a machine, to a creation, or to one being checked, cloned, pulled or renamed, in either form
    // (ADR-0235 point 4). An offline machine keeps its names, so that it finds them free when its volume is back
    // (ADR-0159). The index is read whole before the names are held, with no wait in between.
    func reserve(_ names: MachineNames) async throws {
        let index = try await nameIndex()
        if let (field, entry) = index.conflict(with: names) {
            let text = field == .name ? names.name : names.hostName
            if case .creation = entry.holder { throw ServiceError.creationExists(text, interrupted: true) }
            throw ServiceError.machineExists(text)
        }
        reservedNames.append(names)
    }
}
