import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// Fedora Workstation and CentOS Stream install from a kickstart of their own, openSUSE Leap from an Agama profile,
// each from the seed's values with nothing typed on the console; Linux from an ISO stages an empty disk and the OSMATES
// disc, no seed, copies nothing, and puts the person's ISO in the DVD drive by its path (ADR-0204).
extension MachineLibraryTests {
    func stage(_ image: String) async throws -> (MachineConfiguration, VirtualMachineSpec, InstallerAnswers) {
        var request = request("srv", image: image)
        request.display = MachineTemplate.named(image)?.display
        let creation = try await library.beginCreation(request, file: nil)
        let (_, machine, install) = try await library.stageLinuxInstall(creation) { _ in }
        return (machine, install, try #require(await store.installerAnswers[machine.id]))
    }

    @Test(arguments: [
        (MachineTemplate.fedoraWorkstationISOID, KickstartAnswers.Product.fedoraWorkstation),
        (MachineTemplate.centOSStreamISOID, .centOSStream),
    ])
    func anAnacondaISOInstallsItsOwnProductFromTheSeed(_ image: String, _ product: KickstartAnswers.Product)
        async throws
    {
        let (machine, install, disc) = try await stage(image)
        let bundle = store.stagingBundle(for: machine.id)
        #expect(await images.requests == [image] + (machine.engine == .hypervisor ? [FirmwarePackage.edk2.id] : []))
        guard case .anaconda(let answers) = disc else {
            Issue.record("\(image)'s answers")
            return
        }
        #expect(answers.product == product && disc.volumeName == "OEMDRV")
        // The answers carry the password's hash, and the machine's seed only that the account has one (ADR-0215).
        var seed = try #require(await store.seeds[machine.id])
        #expect(seed.password == (product == .fedoraWorkstation ? .kept : nil))
        #expect(answers.seed.password?.cryptHash != nil || product != .fedoraWorkstation)
        seed.password = answers.seed.password
        #expect(answers.seed == seed)
        #expect(install.consoleInput == nil, "Anaconda asks nothing on the console")
        #expect(
            install.discDrives == [
                DiscDrive(disc: bundle.installationMedia, isRequired: true),
                DiscDrive(disc: bundle.answerFile, isRequired: true),
            ])
        #expect(install.disks.map(\.image) == [bundle.rootDisk])
    }

    @Test func anOpenSUSELeapMachineInstallsFromAnAgamaProfile() async throws {
        let (machine, install, disc) = try await stage(MachineTemplate.openSUSELeapISOID)
        guard case .agama(let answers) = disc else {
            Issue.record("openSUSE's answers")
            return
        }
        let seed = try #require(await store.seeds[machine.id])
        #expect(answers.seed == seed && answers.disk == "/dev/vda")
        #expect(seed.hostname == "srv" && seed.user == "me" && disc.volumeName == "OEMDRV")
        #expect(install.consoleInput == nil && install.display == nil)
        #expect(machine.source?.image == MachineTemplate.openSUSELeapISOID && machine.secureBoot == nil)
    }

    // MARK: - Linux from an ISO

    static let iso = URL(filePath: "/Users/me/Downloads/fedora-kde-aarch64.iso")

    func anyISORequest(_ name: String = "kde") -> MachineRequest {
        var request = MachineRequest(template: .linuxISO, name: name)
        request.authorizedKeys = ["ssh-ed25519 AAAA me@mac"]
        request.disc = Self.iso
        return request
    }

    @Test func linuxFromAnISOStagesAnEmptyDiskWithItsDiscInTheDrive() async throws {
        let creation = try await library.beginCreation(anyISORequest(), file: nil)
        #expect(creation.installationFile == nil && !creation.mediaStaged, "nothing to copy")
        let machine = try await library.finishLinuxISOCreation(creation)

        #expect(machine.disc == Self.iso && machine.operatingSystem == .linux)
        #expect(machine.display == DisplaySpec(width: 1280, height: 800) && machine.diskSize == 64 << 30)
        #expect(machine.secureBoot == nil)
        #expect(machine.source == ImageSource(image: MachineTemplate.linuxISOID, location: "fedora-kde-aarch64.iso"))
        #expect(await store.configurations[machine.id] == machine)
        #expect(await store.staged[machine.id] == nil)
        #expect(await store.baseImages[machine.id] == nil, "an empty disk")
        #expect(await store.stagedByHand == [machine.id])
        #expect(await store.seeds[machine.id] == nil)
        // On the engine, its default, the bundle keeps EDK2, and the OSMATES disc is a second drive (ADR-0223).
        #expect(machine.engine == .hypervisor)
        #expect(await images.requests == [FirmwarePackage.edk2.id])
        #expect(await store.stagedFirmware[machine.id] != nil)
        let bundle = store.bundle(for: machine.id)
        let spec = machine.spec(in: bundle)
        #expect(
            spec.discDrives == [DiscDrive(disc: Self.iso), DiscDrive(disc: bundle.agentDisc, isRequired: true)],
            "the person's, which an eject takes out, then the OSMATES disc")
        #expect(spec.guestToolsDisc == bundle.agentDisc && spec.guestTools == true)
        #expect(spec.disks.map(\.image) == [bundle.rootDisk], "no seed for a live system's cloud-init")
        #expect(machine.takesAgentFromDisc && machine.carriesGuestTools)
        try await library.refreshSeed(of: machine)
        #expect(await store.rewrittenSeeds[machine.id] == nil)
    }

    // A clone is a plain Linux machine, as a clone of an imported one is: a seed, and no OSMATES disc (ADR-0147
    // point 2).
    @Test func aCloneOfLinuxFromAnISOGetsASeed() async throws {
        let creation = try await library.beginCreation(anyISORequest(), file: nil)
        let machine = try await library.finishLinuxISOCreation(creation)

        let clone = try await library.clone(
            machine, files: nil, snapshot: nil, as: "kde-2", isEphemeral: false, owner: nil)

        #expect(!clone.takesAgentFromDisc && clone.source?.image == MachineTemplate.linuxISOID)
        let seed = try #require(await store.seeds[clone.id])
        #expect(seed.hostname == "kde-2" && seed.user == "me")
        let bundle = store.bundle(for: clone.id)
        let spec = clone.spec(in: bundle)
        #expect(spec.disks.map(\.image) == [bundle.rootDisk, bundle.seed] && spec.guestToolsDisc == nil)
    }

    @Test func linuxFromAnISORefusesADiscInTheLibraryOrNone() async throws {
        var inside = anyISORequest()
        inside.disc = library.protectedFolders[0].appending(path: "x.osmate/install.iso")
        let creation = try await library.beginCreation(inside, file: nil)
        await #expect(throws: ServiceError.self) { try await library.finishLinuxISOCreation(creation) }
        #expect(await store.configurations.isEmpty)

        var none = anyISORequest("none")
        none.disc = nil
        await #expect(throws: ServiceError.self) { try await library.beginCreation(none, file: nil) }
    }

    // Virtualization.framework reads a clone of the ISO in the bundle, which another volume cannot hold: the creation
    // copies the ISO in from its descriptor, counts its size and puts the copy in the drive (ADR-0204). The engine
    // opens the ISO where it is.
    static let external = URL(filePath: "/Volumes/T7/ubuntu-26.04.1-desktop-arm64.iso")

    func externalRequest(engine: VirtualMachineEngineKind? = .virtualization) async -> MachineRequest {
        await store.placeOnAnotherVolume(URL(filePath: "/Volumes/T7"))
        var request = anyISORequest()
        request.disc = Self.external
        request.engine = engine
        return request
    }

    func copiedMachine() async throws -> MachineConfiguration {
        let iso = try FakeHandedFiles.make(Data("ISO".utf8), named: Self.external.lastPathComponent)
        var creation = try await library.beginCreation(await externalRequest(), file: iso)
        creation = try await library.receiveInstallationFile(iso, for: creation) { _ in }
        return try await library.finishLinuxISOCreation(creation)
    }

    @Test func linuxFromAnISOOnAppleVirtualizationCopiesAnISOFromAnotherVolume() async throws {
        let iso = try FakeHandedFiles.make(Data("ISO".utf8), named: Self.external.lastPathComponent)
        var creation = try await library.beginCreation(await externalRequest(), file: iso)
        #expect(creation.phase == .copy && creation.installationFile?.size == 3 && creation.needsInstallationFile)
        #expect(library.installationFileKind(of: creation) == .iso, "a resume asks for the ISO again")

        creation = try await library.receiveInstallationFile(iso, for: creation) { _ in }
        let staged = store.stagingBundle(for: creation.id).copiedDisc(named: Self.external.lastPathComponent)
        #expect(await store.received[staged] == Data("ISO".utf8))
        let machine = try await library.finishLinuxISOCreation(creation)

        let copy = store.bundle(for: machine.id).copiedDisc(named: Self.external.lastPathComponent)
        #expect(machine.disc == copy && machine.engine == .virtualization)
        #expect(machine.source?.location == Self.external.lastPathComponent)
        #expect(await store.received[copy] == Data("ISO".utf8), "the copy joins the library with the bundle")
        #expect(library.copiedDisc(in: library.spec(for: machine)) == copy)
    }

    @Test func linuxFromAnISOOnTheEngineReadsAnISOOnAnotherVolumeWhereItIs() async throws {
        let iso = try FakeHandedFiles.make(Data("ISO".utf8), named: Self.external.lastPathComponent)
        let creation = try await library.beginCreation(await externalRequest(engine: nil), file: iso)
        #expect(creation.installationFile == nil && !creation.needsInstallationFile, "nothing to copy")
        let machine = try await library.finishLinuxISOCreation(creation)
        #expect(machine.disc == Self.external && machine.engine == .hypervisor)
        #expect(await store.received.isEmpty)
        #expect(library.copiedDisc(in: library.spec(for: machine)) == nil)
    }

    // A client that hands no file leaves nothing to copy.
    @Test func linuxFromAnISOOnAppleVirtualizationRefusesAnISOOnAnotherVolumeWithoutItsFile() async throws {
        let request = await externalRequest()
        await #expect(
            throws: ServiceError.discUnavailable(disc: "ubuntu-26.04.1-desktop-arm64.iso", reason: .otherVolume)
        ) {
            try await library.beginCreation(request, file: nil)
        }
        #expect(await store.records.isEmpty)
        #expect(await store.configurations.isEmpty)
    }

    // OSMates' copy goes once the drive no longer holds it; a clone, whose drive may not open another bundle's
    // files, starts without it.
    @Test func theCopyGoesWithAnEjectAndStaysOutOfClones() async throws {
        let machine = try await copiedMachine()
        let copy = try #require(machine.disc)

        let clone = try await library.clone(
            machine, files: nil, snapshot: nil, as: "kde-2", isEphemeral: false, owner: nil)
        #expect(clone.disc == nil)

        let ejected = try await library.record(.disc(.eject(drive: 1, force: false)), for: machine)
        #expect(ejected.disc == nil)
        #expect(await store.discardedCopies == [copy])
    }

    @Test func aDiscThatReplacesTheCopyFreesIt() async throws {
        let machine = try await copiedMachine()
        let copy = try #require(machine.disc)
        let other = URL(filePath: "/Users/me/Downloads/drivers.iso")

        let changed = try await library.record(.disc(.insert(other, drive: 1, force: false)), for: machine)
        #expect(changed.disc == other)
        #expect(await store.discardedCopies == [copy])
        _ = try await library.record(.disc(.eject(drive: 1, force: false)), for: changed)
        #expect(await store.discardedCopies == [copy], "the person's own ISO stays")
    }

    // The firmware's arm64 loader on the ISO, read through its descriptor; an x86_64 ISO is refused with the reason.
    @Test func anISOsReadingNamesItsArm64Loader() async throws {
        let file = try FakeHandedFiles.make(Data("ISO".utf8), named: "fedora-kde-aarch64.iso")
        let info = try await library.inspect(file, for: MachineTemplate.linuxISOID)
        #expect(info.linuxLoader == #"\EFI\BOOT\BOOTAA64.EFI on partition 2 (EFI system)"#)
        #expect(info.windows == nil && info.name == "fedora-kde-aarch64.iso")

        await images.setInstallerDiscReading(.failure(.unsupportedImage(.x86Only)), for: "ubuntu-amd64.iso")
        await #expect(throws: ServiceError.self) {
            try await library.inspect(
                FakeHandedFiles.make(Data("ISO".utf8), named: "ubuntu-amd64.iso"), for: MachineTemplate.linuxISOID)
        }
        #expect(await images.installerDiscReads == ["fedora-kde-aarch64.iso", "ubuntu-amd64.iso"])
    }
}
