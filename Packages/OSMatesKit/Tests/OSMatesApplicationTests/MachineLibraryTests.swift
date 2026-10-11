import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@Suite(.timeLimit(.minutes(1))) struct MachineLibraryTests {
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let resolvers = FakeHostResolvers([IPv4Address("192.168.50.1")!])
    let secrets = FakeSecretStore()
    let library: MachineLibrary

    init() {
        library = .fake(store: store, images: images, secrets: secrets, resolvers: resolvers, defaultUser: "dat")
    }

    func request(_ name: String = "dev", image: String = "debian-13", user: String? = nil) -> MachineRequest {
        MachineRequest(
            name: name, image: image, cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30,
            display: DisplaySpec(width: 1600, height: 900), user: user, authorizedKeys: ["ssh-ed25519 AAAA dat@mac"])
    }

    @Test func createsAMachineFromItsImage() async throws {
        let machine = try await library.create(request())

        #expect(machine.name == "dev" && machine.cpuCount == 4 && machine.diskSize == 32 << 30)
        #expect(machine.display == DisplaySpec(width: 1600, height: 900))
        #expect(machine.source == ImageSource(image: "debian-13", digest: "sha512:ab"))
        guard case .nat(let macAddress) = machine.network else {
            Issue.record("expected a NAT network")
            return
        }
        #expect(await images.requests == ["debian-13"])
        #expect(await store.baseImages[machine.id] == URL(filePath: "/fake/Images/debian-13.img"))
        let seed = try #require(await store.seeds[machine.id])
        #expect(seed.hostname == "dev" && seed.user == "dat" && seed.macAddress == macAddress)
        #expect(seed.instanceID == machine.id.description.lowercased())
        #expect(seed.authorizedKeys == ["ssh-ed25519 AAAA dat@mac"])
        #expect(seed.nameservers == [IPv4Address("192.168.50.1")!])
    }

    @Test func usesTheRequestedAccount() async throws {
        let machine = try await library.create(request(user: "builder"))
        #expect(await store.seeds[machine.id]?.user == "builder")
        #expect(machine.account == GuestAccount(user: "builder", authorizedKeys: ["ssh-ed25519 AAAA dat@mac"]))
    }

    @Test func writesTheSameSeedAgain() async throws {
        let machine = try await library.create(request())

        try await library.refreshSeed(of: machine)

        #expect(await store.rewrittenSeeds[machine.id] == [try #require(await store.seeds[machine.id])])
    }

    // MARK: - macOS

    func macOSRequest(password: String? = "secret", file: URL? = nil, memory: UInt64 = 8 << 30) -> MachineRequest {
        MachineRequest(
            name: "mac", image: RestoreImage.catalogID, cpuCount: 4, memorySize: memory, diskSize: 64 << 30,
            restoreImageFile: file, password: password, enablesRemoteLogin: true)
    }

    @Test func stagesAMacOSMachineFromTheNewestRestoreImage() async throws {
        let (machine, install) = try await library.stageMacOS(macOSRequest())

        #expect(machine.operatingSystem == .macOS)
        #expect(machine.display == DisplaySpec(width: 1920, height: 1200))
        #expect(machine.source == ImageSource(image: "macos", build: "26A434"))
        #expect(machine.account == GuestAccount(user: "dat", enablesRemoteLogin: true, isProvisioned: false))
        #expect(await store.staged[machine.id] == machine)
        guard case .macOS(let boot) = install.boot else {
            Issue.record("expected a macOS boot")
            return
        }
        #expect(boot.restoreImage == URL(filePath: "/fake/Images/macos-26A434/restore.ipsw"))
        #expect(install.network == nil)
        #expect(secrets.keys == [machine.id.description])
        // The name stays reserved until the installation ends.
        await #expect(throws: ServiceError.machineExists("mac")) { try await library.stageMacOS(macOSRequest()) }

        try await library.commitStaged(machine)
        #expect(try await library.machine(named: "mac") == machine)
    }

    @Test func usesAGivenRestoreImageFile() async throws {
        let file = URL(filePath: "/Users/dat/Downloads/UniversalMac_27.0.1_26A434_Restore.ipsw")
        let (_, install) = try await library.stageMacOS(macOSRequest(file: file))
        guard case .macOS(let boot) = install.boot else {
            Issue.record("expected a macOS boot")
            return
        }
        #expect(boot.restoreImage == file)
    }

    @Test func refusesLessThanTheRestoreImageNeeds() async throws {
        await #expect(throws: ServiceError.self) { try await library.stageMacOS(macOSRequest(memory: 2 << 30)) }
        await #expect(throws: ServiceError.self) { try await library.stageMacOS(macOSRequest(password: "abc")) }
        #expect(await store.staged.isEmpty)
        #expect(secrets.keys.isEmpty)
    }

    @Test func provisionsTheFirstBootOnly() async throws {
        let (machine, _) = try await library.stageMacOS(macOSRequest())
        try await library.commitStaged(machine)

        let first = try await library.startSpec(for: machine)
        await library.markProvisioned(machine.id)
        let second = try await library.startSpec(for: library.machine(named: machine.name))

        #expect(
            first.provisioning
                == GuestProvisioning(fullName: "dat", user: "dat", password: "secret", enablesRemoteLogin: true))
        #expect(second.provisioning == nil)
        #expect(try await library.password(of: machine) == "secret", "the password stays for signing in")
    }

    @Test func discardingAStagedMachineForgetsItsPassword() async throws {
        let (machine, _) = try await library.stageMacOS(macOSRequest())

        await library.discardStaged(machine)

        #expect(await store.staged.isEmpty)
        #expect(secrets.keys.isEmpty)
        _ = try await library.stageMacOS(macOSRequest())
    }

    // MARK: - Windows

    static let media = URL(filePath: "/Users/dat/Downloads/Win11_Arm64.iso")

    func windowsRequest(
        name: String = "win", password: String? = "secret", media: URL? = MachineLibraryTests.media,
        memory: UInt64 = 8 << 30
    ) -> MachineRequest {
        MachineRequest(
            name: name, image: WindowsInstallation.catalogID, cpuCount: 4, memorySize: memory, diskSize: 64 << 30,
            installationMedia: media, password: password)
    }

    @Test func stagesAWindowsMachineWithTheDiscsSetupReads() async throws {
        let (machine, install) = try await library.stageWindows(windowsRequest())

        #expect(machine.operatingSystem == .windows)
        #expect(machine.network != nil && install.network == nil, "Setup runs without the machine's network")
        #expect(machine.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        #expect(machine.source == ImageSource(image: "windows"))
        #expect(await store.staged[machine.id] == machine)
        #expect(await store.installationMedia[machine.id] == Self.media)
        #expect(
            await store.answerFiles[machine.id]
                == WindowsAnswerFile(computerName: "WIN", user: "dat", password: "secret", scale: 2))
        #expect(await images.requests == ["edk2-secure-boot"])
        let bundle = MachineBundle(
            url: URL(filePath: "/fake/Machines/.\(machine.id).creating", directoryHint: .isDirectory))
        #expect(
            install.boot
                == .firmware(
                    FirmwareBoot(
                        code: bundle.firmwareCode, variables: bundle.variableStore, tpmState: bundle.tpmState)))
        #expect(
            install.disks == [
                DiskSpec(image: bundle.rootDisk), .opticalDisc(bundle.installationMedia),
                .opticalDisc(bundle.answerFile),
            ])
        try install.validate()
        await #expect(throws: ServiceError.machineExists("win")) { try await library.stageWindows(windowsRequest()) }

        // The machine that joins the library has its disk alone; the Keychain keeps the password for signing in.
        try await library.commitStaged(machine)
        #expect(library.spec(for: machine).disks.map(\.media) == [.disk])
        #expect(try secrets.secret(for: machine.id.description) == "secret")
    }

    // A Retina window of 1440 x 900 points, one guest pixel to a screen pixel, at 200% (ADR-0044).
    @Test func createsWindowsMachinesAt2880x1800Scale2() async throws {
        let (machine, _) = try await library.stageWindows(windowsRequest())
        #expect(machine.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        var request = windowsRequest(name: "small")
        request.display = DisplaySpec(width: 1920, height: 1200)
        let (small, _) = try await library.stageWindows(request)
        #expect(small.display == DisplaySpec(width: 1920, height: 1200))
        #expect(
            await store.answerFiles[small.id]
                == WindowsAnswerFile(computerName: "SMALL", user: "dat", password: "secret", scale: 1))
    }

    @Test func setsTheDisplayOfAStoppedMachine() async throws {
        let (machine, _) = try await library.stageWindows(windowsRequest())
        try await library.commitStaged(machine)
        try await library.setDisplay(DisplaySpec(width: 1600, height: 1000), of: machine)
        #expect(try await library.machine(named: "win").display == DisplaySpec(width: 1600, height: 1000))
    }

    @Test func refusesADisplayOutsideTheRule() async throws {
        let (machine, _) = try await library.stageWindows(windowsRequest())
        try await library.commitStaged(machine)
        for display in [DisplaySpec(width: 1600, height: 1000, scale: 2), DisplaySpec(width: 4096, height: 2160)] {
            await #expect(throws: ServiceError.self) { try await library.setDisplay(display, of: machine) }
        }
        #expect(try await library.machine(named: "win").display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        let linux = try await library.create(request())
        await #expect(throws: ServiceError.self) {
            try await library.setDisplay(DisplaySpec(width: 1600, height: 1000, scale: 2), of: linux)
        }
    }

    @Test(.timeLimit(.minutes(1))) func createsWindowsMachinesSharingByDefault() async throws {
        #expect(try await library.stageWindows(windowsRequest()).0.clipboard == .both)
        var off = windowsRequest(name: "quiet")
        off.clipboard = .off
        #expect(try await library.stageWindows(off).0.clipboard == .off)
        #expect(try await library.create(request()).clipboard == .off)
        var linux = request("shared")
        linux.clipboard = .both
        await #expect(throws: ServiceError.self) { try await library.create(linux) }
    }

    @Test(.timeLimit(.minutes(1))) func clonesKeepOrOverrideSharing() async throws {
        let (source, _) = try await library.stageWindows(windowsRequest())
        try await library.commitStaged(source)

        let kept = try await library.clone(
            source, files: nil, snapshot: nil, as: "kept", isEphemeral: false, owner: nil)
        let changed = try await library.clone(
            source, files: nil, snapshot: nil, as: "changed", isEphemeral: false, owner: nil, clipboard: .toGuest)

        #expect(kept.clipboard == .both && changed.clipboard == .toGuest)
        try await library.record(.clipboard(.toMac), for: kept)
        #expect(try await library.machine(named: "kept").clipboard == .toMac)
    }

    @Test func refusesAWindowsMachineThatCannotInstall() async throws {
        for request in [
            windowsRequest(media: nil), windowsRequest(password: nil), windowsRequest(password: ""),
            windowsRequest(memory: 2 << 30), windowsRequest(name: "a-name-too-long1"), windowsRequest(name: "2026"),
        ] {
            await #expect(throws: ServiceError.self) { try await library.stageWindows(request) }
        }
        #expect(await store.staged.isEmpty)
        _ = try await library.stageWindows(windowsRequest())
    }

    @Test func macOSMachinesHaveNoSeed() async throws {
        let (machine, _) = try await library.stageMacOS(macOSRequest())
        try await library.commitStaged(machine)

        try await library.refreshSeed(of: machine)

        #expect(await store.rewrittenSeeds[machine.id] == nil)
    }

    @Test func refusesUnknownImagesAndInvalidRequests() async throws {
        await #expect(throws: ServiceError.unknownImage("plan9")) { try await library.create(request(image: "plan9")) }
        await #expect(throws: ServiceError.self) { try await library.create(request("Not A Hostname")) }
        await #expect(throws: ServiceError.self) { try await library.create(request(user: "Root User")) }
        #expect(await images.requests.isEmpty)
    }

    @Test func refusesASecondMachineWithTheSameName() async throws {
        _ = try await library.create(request())
        await #expect(throws: ServiceError.machineExists("dev")) { try await library.create(request()) }
    }

    @Test func reservesANameWhileItsImageDownloads() async throws {
        await images.holdRequests()
        let first = Task { try await library.create(request()) }
        while await images.requests.isEmpty { await Task.yield() }

        await #expect(throws: ServiceError.machineExists("dev")) { try await library.create(request()) }
        // Other requests are served meanwhile.
        #expect(try await library.machines().isEmpty)

        await images.release()
        _ = try await first.value
        #expect(try await library.machines().map(\.name) == ["dev"])
    }

    @Test func reportsImageAndStorageFailures() async throws {
        await images.setFailure(TestFailure())
        await #expect(throws: ServiceError.imageUnavailable("simulated failure")) {
            try await library.create(request())
        }
        await images.setFailure(nil)
        await store.setFailure(TestFailure())
        await #expect(throws: ServiceError.storageFailed("simulated failure")) {
            try await library.create(request("web"))
        }
    }

    @Test func findsMachinesByNameOrIdentifier() async throws {
        let machine = try await library.create(request())
        #expect(try await library.machine(named: "dev") == machine)
        #expect(try await library.machine(named: machine.id.description.lowercased()) == machine)
        await #expect(throws: ServiceError.noSuchMachine("web")) { try await library.machine(named: "web") }
    }

    // MARK: - Clones

    @Test func clonesWithANewIdentity() async throws {
        let source = try await library.create(request())
        try secrets.store("secret", for: source.id.description)
        let owner = MachineOwner(processIdentifier: 42, startedAt: Date(timeIntervalSince1970: 1000))

        let clone = try await library.clone(
            source, files: nil, snapshot: nil, as: "dev-copy", isEphemeral: true, owner: owner)

        #expect(clone.id != source.id && clone.name == "dev-copy")
        #expect(clone.network?.macAddress != source.network?.macAddress)
        #expect(clone.origin == MachineOrigin(machine: source.id, name: source.name))
        #expect(clone.isEphemeral && clone.owner == owner)
        #expect(clone.account == source.account && clone.diskSize == source.diskSize)
        #expect(await store.clones.first?.source == source.id)
        // cloud-init sees a new instance, so it sets the new host name and makes new host keys.
        #expect(await store.seeds[clone.id]?.instanceID == clone.id.description.lowercased())
        #expect(await store.seeds[clone.id]?.hostname == "dev-copy")
        #expect(try await library.password(of: clone) == "secret")
    }

    @Test func refusesACloneWithATakenName() async throws {
        let source = try await library.create(request())

        await #expect(throws: ServiceError.machineExists(source.name)) {
            try await library.clone(source, files: nil, snapshot: nil, as: source.name, isEphemeral: false, owner: nil)
        }
    }
}
