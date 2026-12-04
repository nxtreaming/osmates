import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

extension VirtualMachineSpec {
    var signIn: ConsoleSignIn? {
        if case .signIn(let signIn)? = consoleInput { signIn } else { nil }
    }
}

// An Omarchy machine stages its empty disk beside the cached ISO and its answer disc, and boots once to install with
// the console sign-in that runs OSMates' set-up (ADR-0156). Ubuntu Server's answers are its autoinstall, and the
// console takes the installer's one question; Fedora Server's are its kickstart, and the console takes nothing
// (ADR-0173).
extension MachineLibraryTests {
    func stageOmarchy(name: String = "arch") async throws
        -> (MachineCreation, MachineConfiguration, VirtualMachineSpec)
    {
        var request = request(name, image: "omarchy")
        request.memorySize = 8 << 30
        request.diskSize = 64 << 30
        request.display = DisplaySpec(width: 1920, height: 1080)
        let creation = try await library.beginCreation(request, file: nil)
        return try await library.stageLinuxInstall(creation) { _ in }
    }

    @Test func anOmarchyMachineInstallsFromTheCachedISO() async throws {
        let (creation, machine, install) = try await stageOmarchy()
        let bundle = store.stagingBundle(for: machine.id)

        #expect(await images.requests == ["omarchy"])
        #expect(await store.installerMedia[machine.id] == URL(filePath: "/fake/Images/omarchy.img"))
        #expect(machine.source?.image == "omarchy")
        #expect(machine.display == DisplaySpec(width: 1920, height: 1080) && machine.diskSize == 64 << 30)
        #expect(creation.phase == .install)
        #expect(await store.records[creation.id]?.phase == .install)
        #expect(await store.staged[machine.id] == machine)
        #expect(await store.configurations[machine.id] == nil)
        #expect(install.disks.map(\.image) == [bundle.rootDisk], "the installer writes /dev/vda")
        #expect(
            install.discDrives == [
                DiscDrive(disc: bundle.installationMedia, isRequired: true),
                DiscDrive(disc: bundle.answerFile, isRequired: true),
            ])
        #expect(install.network != nil && install.suspension == nil && install.display == machine.display)
        #expect(install.serialConsoleLog == bundle.serialLog)
        #expect(throws: Never.self) { try install.validate() }
        // A library start has the seed, as every Linux machine of an image does.
        #expect(machine.spec(in: bundle).disks.map(\.image) == [bundle.rootDisk, bundle.seed])
    }

    @Test func theAnswersNameTheMachineAndItsAccount() async throws {
        let (_, machine, install) = try await stageOmarchy()
        guard case .omarchy(let answers) = try #require(await store.installerAnswers[machine.id]) else {
            Issue.record("Omarchy's answers")
            return
        }

        #expect(answers.hostname == "arch" && answers.user == "me" && answers.diskSize == 64 << 30)
        #expect(answers.authorizedKeys == ["ssh-ed25519 AAAA me@mac"])
        #expect(answers.rootPasswordHash.hasPrefix("$6$") && answers.userPasswordHash.hasPrefix("$6$"))
        #expect(answers.rootPasswordHash != answers.userPasswordHash)
        let signIn = try #require(install.signIn)
        #expect(signIn.prompt == "arch login:" && signIn.user == "root")
        #expect(signIn.command == InstallerAnswers.setUpCommand)
        let salt = String(answers.rootPasswordHash.split(separator: "$")[1])
        #expect(SHA512Crypt.hash(signIn.password, salt: salt) == answers.rootPasswordHash, "the console's password")
        #expect(await store.seeds[machine.id]?.desktop == nil, "Omarchy has no cloud-init desktop")
    }

    // On the engine, its default, the installation boot has EDK2, the root disk is the first NVMe namespace, and the
    // sign-in types into the engine's virtio console (ADR-0223); on Apple Virtualization, /dev/vda and no firmware.
    @Test func omarchyStagesForItsEngine() async throws {
        let floor = MachineLibrary.fake(store: store, images: images, host: .fakeOnTheFloor)
        var onTheEngine = request("arch", image: "omarchy")
        onTheEngine.memorySize = 8 << 30
        onTheEngine.diskSize = 64 << 30
        let (_, machine, install) = try await floor.stageLinuxInstall(
            try await floor.beginCreation(onTheEngine, file: nil)
        ) { _ in }
        #expect(machine.engine == .hypervisor)
        #expect(await store.stagedFirmware[machine.id] != nil, "EDK2 in the bundle")
        #expect(install.signIn != nil)
        guard case .omarchy(let answers) = try #require(await store.installerAnswers[machine.id]) else {
            Issue.record("Omarchy's answers")
            return
        }
        #expect(answers.disk == "/dev/nvme0n1")

        var request = request("framework", image: "omarchy")
        request.memorySize = 8 << 30
        request.diskSize = 64 << 30
        request.engine = .virtualization
        let creation = try await library.beginCreation(request, file: nil)
        let (_, other, _) = try await library.stageLinuxInstall(creation) { _ in }
        #expect(other.engine == .virtualization && other.sound != nil && other.chosenEngine == nil)
        #expect(await store.stagedFirmware[other.id] == nil)
        guard case .omarchy(let framework) = try #require(await store.installerAnswers[other.id]) else {
            Issue.record("Omarchy's answers")
            return
        }
        #expect(framework.disk == "/dev/vda")
    }

    @Test func fedoraWorkstationStagesForItsEngine() async throws {
        let floor = MachineLibrary.fake(store: store, images: images, host: .fakeOnTheFloor)
        let creation = try await floor.beginCreation(
            request("ws", image: MachineTemplate.fedoraWorkstationISOID), file: nil)
        let (_, machine, install) = try await floor.stageLinuxInstall(creation) { _ in }
        #expect(machine.engine == .hypervisor && install.consoleInput == nil)
        #expect(await store.stagedFirmware[machine.id] != nil)
        guard case .anaconda(let answers) = try #require(await store.installerAnswers[machine.id]) else {
            Issue.record("Fedora's answers")
            return
        }
        #expect(answers.disk == "nvme0n1" && answers.console == .pl011)
        let kickstart = try #require(answers.files[KickstartAnswers.kickstartName])
        #expect(kickstart.contains("ignoredisk --only-use='nvme0n1'"))
        #expect(kickstart.contains("bootloader --append='console=ttyAMA0 "))
    }

    @Test func eachStagingSignsInWithANewPassword() async throws {
        let (_, _, first) = try await stageOmarchy(name: "one")
        let (_, _, second) = try await stageOmarchy(name: "two")
        #expect(first.signIn?.password != second.signIn?.password)
    }

    func stageUbuntuServer(_ request: MachineRequest? = nil) async throws
        -> (MachineCreation, MachineConfiguration, VirtualMachineSpec)
    {
        let creation = try await library.beginCreation(
            request ?? self.request("srv", image: MachineTemplate.ubuntuServerISOID), file: nil)
        return try await library.stageLinuxInstall(creation) { _ in }
    }

    @Test func anUbuntuServerMachineInstallsFromTheCachedISOWithItsSeedsValues() async throws {
        var request = request("srv", image: MachineTemplate.ubuntuServerISOID)
        request.display = nil
        request.locale = LocaleChoices(languages: ["de"], keyboards: ["de"], timeZone: "Europe/Berlin")
        let (creation, machine, install) = try await stageUbuntuServer(request)
        let bundle = store.stagingBundle(for: machine.id)
        let given = LinuxLocale(locale: "de_DE.UTF-8", timeZone: "Europe/Berlin", keyboards: ["de"])

        #expect(await images.requests == [MachineTemplate.ubuntuServerISOID])
        #expect(machine.source?.image == MachineTemplate.ubuntuServerISOID)
        #expect(creation.linuxLocale == given && machine.source?.linuxLocale == given)
        #expect(machine.secureBoot == nil, "the installer's system takes no setting")
        #expect(install.disks.map(\.image) == [bundle.rootDisk], "the installer writes /dev/vda")
        #expect(
            install.discDrives == [
                DiscDrive(disc: bundle.installationMedia, isRequired: true),
                DiscDrive(disc: bundle.answerFile, isRequired: true),
            ])
        #expect(install.display == nil && install.serialConsoleLog == bundle.serialLog, "headless as asked")
        #expect(install.consoleInput == .answer(AutoinstallAnswers.confirmation))
        #expect(throws: Never.self) { try install.validate() }
        guard case .subiquity(let answers) = try #require(await store.installerAnswers[machine.id]) else {
            Issue.record("Ubuntu's answers")
            return
        }
        let seed = try #require(await store.seeds[machine.id])
        #expect(answers.seed == seed, "one set of values for the installer and the machine's seed")
        #expect(seed.hostname == "srv" && seed.user == "me" && seed.authorizedKeys == ["ssh-ed25519 AAAA me@mac"])
        #expect(seed.locale == given && answers.disk == "/dev/vda")
        #expect(machine.spec(in: bundle).disks.map(\.image) == [bundle.rootDisk, bundle.seed])
    }

    // The installer runs the creator's choices; ADR-0165's Mac defaults apply when none are given.
    @Test func anUbuntuServerMachineStartsAtTheMacsLocale() async throws {
        let (creation, machine, _) = try await stageUbuntuServer()
        #expect(creation.linuxLocale == Self.macLinuxLocale && machine.source?.linuxLocale == Self.macLinuxLocale)
    }

    // A server takes no user-data: the installed system's cloud-init runs the installer's, once.
    @Test func anUbuntuServerMachineRefusesUserData() async throws {
        var request = request("srv", image: MachineTemplate.ubuntuServerISOID)
        request.userData = try GuestUserData(Data("#cloud-config\npackages: [htop]\n".utf8))
        await #expect(throws: ServiceError.self) { try await library.beginCreation(request, file: nil) }
    }

    @Test func aFedoraServerMachineInstallsFromTheCachedISOWithItsSeedsValues() async throws {
        var request = request("srv", image: MachineTemplate.fedoraServerISOID)
        request.display = nil
        request.locale = LocaleChoices(languages: ["de"], keyboards: ["de"], timeZone: "Europe/Berlin")
        let creation = try await library.beginCreation(request, file: nil)
        let (_, machine, install) = try await library.stageLinuxInstall(creation) { _ in }
        let bundle = store.stagingBundle(for: machine.id)
        let given = LinuxLocale(locale: "de_DE.UTF-8", timeZone: "Europe/Berlin", keyboards: ["de"])

        #expect(await images.requests == [MachineTemplate.fedoraServerISOID])
        #expect(machine.source?.image == MachineTemplate.fedoraServerISOID && machine.source?.linuxLocale == given)
        #expect(machine.secureBoot == nil, "the installer's system takes no setting")
        #expect(install.disks.map(\.image) == [bundle.rootDisk], "Anaconda writes vda")
        #expect(
            install.discDrives == [
                DiscDrive(disc: bundle.installationMedia, isRequired: true),
                DiscDrive(disc: bundle.answerFile, isRequired: true),
            ])
        #expect(install.display == nil && install.serialConsoleLog == bundle.serialLog, "headless as asked")
        #expect(install.consoleInput == nil, "Anaconda asks nothing on the console")
        #expect(throws: Never.self) { try install.validate() }
        guard case .anaconda(let answers) = try #require(await store.installerAnswers[machine.id]) else {
            Issue.record("Fedora's answers")
            return
        }
        let seed = try #require(await store.seeds[machine.id])
        #expect(answers.seed == seed, "one set of values for the installer and the machine's seed")
        #expect(seed.hostname == "srv" && seed.user == "me" && seed.locale == given && answers.disk == "vda")
        #expect(machine.spec(in: bundle).disks.map(\.image) == [bundle.rootDisk, bundle.seed])
    }

    @Test func aFedoraServerMachineRefusesUserData() async throws {
        var request = request("srv", image: MachineTemplate.fedoraServerISOID)
        request.userData = try GuestUserData(Data("#cloud-config\npackages: [htop]\n".utf8))
        await #expect(throws: ServiceError.self) { try await library.beginCreation(request, file: nil) }
    }

    @Test func aCloudImageTemplateIsNotStagedAsAnInstaller() async throws {
        let creation = try await library.beginCreation(request("dev"), file: nil)
        await #expect(throws: ServiceError.self) { try await library.stageLinuxInstall(creation) { _ in } }
    }

    // The ISO's download, kept as downloaded and cloned into the staging bundle, then the installed system's disk
    // (ADR-0156).
    @Test func anOmarchyEstimateCountsTheISOAndTheInstall() async throws {
        let estimate = try await library.estimate(template: "omarchy", diskSize: 64 << 30, file: nil)
        let template = try #require(MachineTemplate.named("omarchy"))
        #expect(estimate.download == template.downloadSize && estimate.mediaCopy == 0)
        #expect(estimate.system == template.installedSize, "the ISO is not unpacked")
        await images.cache("omarchy")
        let cached = try await library.estimate(template: "omarchy", diskSize: 64 << 30, file: nil)
        #expect(cached.download == 0 && cached.mediaCopy == 0 && cached.needed == template.installedSize)
    }

    // A cache on another volume takes the download, and the staging bundle copies the ISO's 6 GB from it.
    @Test func anOmarchyEstimateCountsTheISOCopyFromAnotherVolume() async throws {
        let template = try #require(MachineTemplate.named("omarchy"))
        await store.placeOnAnotherVolume(images.directory)
        let downloading = try await library.estimate(template: "omarchy", diskSize: 64 << 30, file: nil)
        #expect(downloading.download == 0, "the cache's volume takes it")
        #expect(downloading.mediaCopy == template.downloadSize && downloading.system == template.installedSize)

        await images.cache("omarchy")
        let copied = try await library.estimate(template: "omarchy", diskSize: 64 << 30, file: nil)
        #expect(copied.download == 0 && copied.mediaCopy == template.downloadSize)
        #expect(copied.needed == template.downloadSize + template.installedSize)
        let debian = try await library.estimate(template: "debian-13", diskSize: 32 << 30, file: nil)
        #expect(debian.mediaCopy == 0, "a cloud image's disk is unpacked, not copied")
    }

    // Resume boots the ISO the staging bundle holds, which takes no second copy.
    @Test func aResumedOmarchyInstallationNeedsNoRoomForAnotherCopy() async throws {
        let template = try #require(MachineTemplate.named("omarchy"))
        await images.cache("omarchy")
        await store.placeOnAnotherVolume(images.directory)
        let (creation, _, _) = try await stageOmarchy()
        #expect(creation.mediaStaged)
        #expect(await store.records[creation.id]?.mediaStaged == true)

        let room = template.installedSize + (1 << 30)
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: room, free: room))
        try await library.checkSpace(for: creation)
        try await library.restage(creation)
        _ = try await library.stageLinuxInstall(creation) { _ in }

        var unstaged = creation
        unstaged.mediaStaged = false
        await #expect(throws: ServiceError.self) { try await library.checkSpace(for: unstaged) }
    }

    @Test func anOmarchyStagingNeedsRoomForTheISOCopy() async throws {
        let template = try #require(MachineTemplate.named("omarchy"))
        await images.cache("omarchy")
        let room = template.installedSize + (1 << 30)
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: room, free: room))
        _ = try await stageOmarchy(name: "cloned")

        await store.placeOnAnotherVolume(images.directory)
        let refusal = ServiceError.insufficientSpace(
            needed: template.downloadSize + template.installedSize, available: room, volume: "Macintosh HD",
            purpose: .creation)
        await #expect(throws: refusal) { try await stageOmarchy(name: "copied") }
        #expect(await store.installerMedia.count == 1)
    }

    // Without cloud-init the guest keeps its source's host name, so the clone leaves its own to the agent.
    @Test func anOmarchyCloneLeavesItsHostNameToItsAgent() async throws {
        let (_, machine, _) = try await stageOmarchy()
        try await store.commitStaged(machine.id)

        let clone = try await library.clone(
            machine, files: nil, snapshot: nil, as: "arch-2", isEphemeral: false, owner: nil)
        #expect(machine.guestHostName == nil && clone.guestHostName == "arch-2")
        #expect(throws: Never.self) { try clone.validate() }
        let again = try await library.clone(
            clone, files: nil, snapshot: nil, as: "arch-3", isEphemeral: false, owner: nil)
        #expect(again.guestHostName == "arch-3")

        try await library.recordGuestHostName("arch-9", of: clone.id)
        #expect(try await library.machine(named: "arch-2").guestHostName == "arch-2", "another name leaves it")
        try await library.recordGuestHostName("arch-2", of: clone.id)
        #expect(try await library.machine(named: "arch-2").guestHostName == nil)

        let debian = try await create(request("dev"))
        let plain = try await library.clone(
            debian, files: nil, snapshot: nil, as: "dev-2", isEphemeral: false, owner: nil)
        #expect(plain.guestHostName == nil, "cloud-init names it")
    }

    @Test func anOmarchyRequestTakesNoUserData() async throws {
        var request = request("arch", image: "omarchy")
        request.memorySize = 8 << 30
        request.diskSize = 64 << 30
        request.userData = try GuestUserData(Data("#cloud-config\nruncmd: [true]\n".utf8))
        await #expect(throws: ServiceError.self) { try await library.beginCreation(request, file: nil) }
    }
}
