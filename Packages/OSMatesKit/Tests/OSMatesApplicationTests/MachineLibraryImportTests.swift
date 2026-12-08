import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

// Another app's machine through the library: its system's template, identity, room, staging, the Keychain and the
// preparation disc (ADR-0117, ADR-0147).
@Suite(.timeLimit(.minutes(1))) struct MachineLibraryImportTests {
    let store = FakeMachineStore()
    let secrets = FakeSecretStore()
    let importer = FakeMachineImporter()
    let library: MachineLibrary
    static let uuid = UUID(uuidString: "B6D43842-9000-753E-9406-B310EAFA2B1E")!

    init() {
        library = .fake(store: store, secrets: secrets, importer: importer)
    }

    func source() throws -> HandedSource {
        let files = try ["Windows 11.vmx", "Windows 11-000001.vmdk"].map { try FakeHandedFiles.make(Data(), named: $0) }
        return HandedSource(
            folder: "/Users/me/Machines/Windows 11", chosen: nil,
            entries: files.map(\.name) + ["Windows 11.nvram"], files: files)
    }

    func request(_ identity: ImportIdentity = .keep, name: String = "", password: String? = nil) -> MachineRequest {
        var request = MachineRequest(template: .windowsImport, name: name)
        request.cpuCount = 0
        request.memorySize = 0
        request.diskSize = 0
        request.importIdentity = identity
        request.password = password
        return request
    }

    func importMachine(_ request: MachineRequest) async throws -> MachineConfiguration {
        let source = try source()
        let creation = try await library.beginCreation(request, source: source)
        return try await library.finishImport(creation, source: source) { _ in }
    }

    @Test func stagesTheMachineWithItsSystemUUIDAndSettings() async throws {
        let machine = try await importMachine(request(password: "secret"))
        #expect(machine.id.rawValue == Self.uuid && machine.name == "Windows 11" && machine.hostName == "windows-11")
        #expect(machine.operatingSystem == .windows)
        #expect(machine.cpuCount == 4 && machine.memorySize == 6 << 30 && machine.diskSize == 64 << 30)
        #expect(
            machine.imported
                == ImportRecord(
                    from: "Windows 11", format: .vmdkSplitSparse, identity: .kept,
                    leftBehind: [.tpm(known: true), .firmwareVariables, .snapshots(1), .guestTools, .appSettings],
                    bitLocker: true))
        #expect(try await library.machine(named: machine.name).imported == machine.imported)
        #expect(machine.account.user.isEmpty && machine.windowsDrivers == nil)
        let staging = try #require(await store.importStagings[machine.id])
        #expect(staging.boot == ImportSurvey.sample().windowsBoot && staging.agentDisc)
        #expect(try secrets.secret(for: machine.id.description) == "secret")
        #expect(importer.conversions.count == 1 && importer.conversions[0].files.count == 2)
        #expect(try await library.machines().map(\.id) == [machine.id])
    }

    @Test func aNewIdentityIsRandomAndAPastedOneIsTaken() async throws {
        let fresh = try await importMachine(request(.new, name: "fresh"))
        #expect(fresh.id.rawValue != Self.uuid && fresh.imported?.identity == .new)
        let pasted = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let machine = try await importMachine(request(.systemUUID(pasted), name: "pasted"))
        #expect(machine.id.rawValue == pasted)
    }

    @Test func refusesAUUIDTheLibraryHasBeforeStaging() async throws {
        let first = try await importMachine(request(name: "first"))
        await #expect(throws: ServiceError.importRefused(.identityInUse(machine: first.name))) {
            _ = try await library.beginCreation(request(name: "second"), source: try source())
        }
        #expect(await store.importStagings.count == 1)
    }

    @Test func refusesAUUIDACreationHas() async throws {
        _ = try await library.beginCreation(request(name: "first"), source: try source())
        await #expect(throws: ServiceError.importRefused(.identityInUse(machine: "first"))) {
            _ = try await library.beginCreation(request(name: "second"), source: try source())
        }
    }

    @Test func keepingAnIdentityTheSettingsLackIsRefused() async throws {
        importer.setSurvey(.sample(systemUUID: nil))
        await #expect(throws: ServiceError.importRefused(.systemUUIDUnknown)) {
            _ = try await library.beginCreation(request(), source: try source())
        }
    }

    @Test func refusesALibraryFileForAnImportAndADiskImage() async throws {
        store.placeInLibrary("Windows 11.vmx")
        await #expect(throws: ServiceError.importRefused(.librarySource)) {
            _ = try await library.beginCreation(request(), source: try source())
        }
        store.placeInLibrary("disk.img")
        let file = try FakeHandedFiles.make(Data(count: 1 << 20), named: "disk.img")
        var linux = MachineRequest(template: .linuxImage, name: "linux")
        linux.installationFileName = file.name
        await #expect(throws: ServiceError.importRefused(.librarySource)) {
            _ = try await library.beginCreation(linux, file: file)
        }
    }

    @Test func aSparseSourceThatDoesNotFitIsRefusedAndAFlatOneGoesAhead() async throws {
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 10 << 30, free: 10 << 30))
        await #expect(
            throws: ServiceError.insufficientSpace(
                needed: 13 << 30, available: 10 << 30, volume: "Macintosh HD", purpose: .creation)
        ) {
            _ = try await library.beginCreation(request(), source: try source())
        }
        importer.setSurvey(.sample(sparseOnly: false))
        let machine = try await importMachine(request(name: "flat"))
        #expect(importer.conversions.last?.limit ?? 0 < 10 << 30)
        #expect(machine.name == "flat")
    }

    // Beside a flat disk, whose copy's own bound decides, an ASIF disk still has to fit up front (ADR-0147 point 7).
    @Test func theSparseDisksOfAMixedSetAreCheckedUpFront() async throws {
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 10 << 30, free: 10 << 30))
        var survey = ImportSurvey.linuxSample()
        survey.disk.sparseOnly = false
        survey.otherDisks[0] = ImportedDisk(
            format: .asif, file: "Data/data.asif", snapshotsBelow: 0, virtualSize: nil, estimate: 6 << 30,
            sparseOnly: true, controller: .nvme)
        importer.setSurvey(survey)
        await #expect(
            throws: ServiceError.insufficientSpace(
                needed: 12 << 30, available: 10 << 30, volume: "Macintosh HD", purpose: .creation)
        ) {
            _ = try await library.beginCreation(importRequest(), source: try source())
        }
    }

    @Test func clampsItsSettingsToThisMac() async throws {
        importer.setSurvey(.sample(cpuCount: 64, memorySize: 256 << 30))
        let machine = try await importMachine(request())
        #expect(machine.cpuCount == HostCapacity.fake.processorCount)
        #expect(machine.memorySize <= HostCapacity.fake.memorySize)
    }

    @Test func clearsALeftKeychainItemBeforeItStoresThePassword() async throws {
        try secrets.store("old", for: VirtualMachineID(Self.uuid).description)
        _ = try await library.beginCreation(request(), source: try source())
        #expect(try secrets.secret(for: VirtualMachineID(Self.uuid).description) == nil)
    }

    @Test func aFullVolumeInterruptsTheCreationForResume() async throws {
        importer.fillVolume("Macintosh HD")
        let source = try source()
        let creation = try await library.beginCreation(request(), source: source)
        await #expect(
            throws: ServiceError.volumeFilled(
                volume: "Macintosh HD", purpose: .creation, creation: creation.name, file: .machine)
        ) {
            _ = try await library.finishImport(creation, source: source) { _ in }
        }
        #expect(library.installationFileKind(of: creation) == .machine)
        importer.fillVolume(nil)
        let machine = try await library.finishImport(creation, source: try self.source()) { _ in }
        #expect(machine.id == creation.id)
    }

    // The conversion's bound is the room of the volume the import goes to, which its refusal names (ADR-0159).
    @Test func aConversionOutOfRoomNamesTheVolumeItWritesTo() async throws {
        await store.addVolume(MachineVolume(id: "7A1B2C3D-0000-4000-8000-0000000000E7", name: "Samsung T7"))
        importer.exceedRoom(true)
        var request = request(name: "drive")
        request.volume = "Samsung T7"
        let source = try source()
        let creation = try await library.beginCreation(request, source: source)

        do {
            _ = try await library.finishImport(creation, source: source) { _ in }
            Issue.record("the conversion had room")
        } catch let ServiceError.insufficientSpace(_, _, volume, purpose) {
            #expect(volume == "Samsung T7" && purpose == .creation)
        }
    }

    // A cancel during the disk's conversion ends the child and takes the staging bundle and the creation with it.
    @Test func cancellingTheJobEndsTheConversionAndDeletesTheStaging() async throws {
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(
                rejoinGrace: .seconds(10), workerExit: .milliseconds(200), powerOffTimeout: .milliseconds(100),
                forceQuitTimeout: .milliseconds(100)))
        let jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
        importer.holdConversion(true)
        let job = try await jobs.startJob(.createMachine(request()), media: try source())
        try await eventually(every: .milliseconds(10)) { !importer.conversions.isEmpty }
        let id = try #require(await store.importStagings.keys.first)

        try await jobs.cancelJob(job.id)

        #expect(try await jobs.job(job.id, waiting: .seconds(10)).state == .cancelled)
        #expect(importer.cancelledConversions == 1)
        #expect(await store.importStagings.isEmpty)
        #expect(await store.staged[id] == nil)
        #expect(try await library.creations().isEmpty)
        #expect(try await library.machines().isEmpty)
    }

    @Test func aResumeWithoutTheFilesNeedsThem() async throws {
        let creation = try await library.beginCreation(request(), source: try source())
        #expect(creation.needsInstallationFile)
        await #expect(
            throws: ServiceError.installationFileNeeded(file: "Windows 11", creation: creation.name, kind: .machine)
        ) {
            _ = try await library.finishImport(creation, source: nil) { _ in }
        }
    }

    @Test func aDiskThatChangedSinceTheSurveyIsRefused() async throws {
        importer.convertAnother("Windows 11-000002.vmdk")
        await #expect(throws: ServiceError.importRefused(.changedWhileRead(file: "Windows 11-000001.vmdk"))) {
            _ = try await importMachine(request())
        }
    }

    // A resume hands whatever files the person chooses: another machine's are refused, a renamed folder is not.
    @Test func aResumeWithAnotherMachinesFilesIsRefused() async throws {
        let creation = try await library.beginCreation(request(), source: try source())
        var otherPartition = ImportSurvey.sample()
        if case .windows(var boot)? = otherPartition.boot {
            boot.partitionGUID = UUID()
            otherPartition.boot = .windows(boot)
        }
        var otherUUID = ImportSurvey.sample()
        otherUUID.systemUUID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")
        var otherSize = ImportSurvey.sample()
        otherSize.disk.virtualSize = 128 << 30
        for other in [otherPartition, otherUUID, otherSize] {
            importer.convertAs(other)
            await #expect(throws: ServiceError.importRefused(.otherMachine)) {
                _ = try await library.finishImport(creation, source: try source()) { _ in }
            }
        }
        var renamed = ImportSurvey.sample()
        renamed.sourceName = "Windows 11 (moved)"
        importer.convertAs(renamed)
        let machine = try await library.finishImport(creation, source: try source()) { _ in }
        #expect(machine.id == creation.id)
    }

    // The child reads the files again before the disk's first bytes, which the row shows as reading the machine.
    @Test func reportsReadingTheMachineBeforeTheDisk() async throws {
        let source = try source()
        let creation = try await library.beginCreation(request(), source: source)
        let steps = Mutex<[CreationStep]>([])
        _ = try await library.finishImport(creation, source: source) { step in steps.withLock { $0.append(step) } }
        let total = ImportSurvey.sample().disk.estimate
        #expect(
            steps.withLock { $0 } == [
                .readingMachine, .convertingDisk(written: total / 2, total: total),
                .convertingDisk(written: total, total: total), .finishing,
            ])
    }

    @Test func twoImportsOfOneMachineStartedTogetherMakeOneCreation() async throws {
        async let first = try? library.beginCreation(request(name: "first"), source: try source())
        async let second = try? library.beginCreation(request(name: "second"), source: try source())
        let made = await [first, second].compactMap { $0 }
        #expect(made.count == 1)
        #expect(try await library.creations().count == 1)
    }

    // MARK: - Linux and macOS (ADR-0147)

    func importRequest(
        _ identity: ImportIdentity = .keep, name: String = "", user: String? = nil, otherDisks: Bool? = nil
    ) -> MachineRequest {
        var request = MachineRequest(
            name: name, image: MachineTemplate.importID, cpuCount: 0, memorySize: 0, diskSize: 0)
        request.importIdentity = identity
        request.user = user
        request.importOtherDisks = otherDisks
        return request
    }

    func importAny(_ request: MachineRequest) async throws -> MachineConfiguration {
        let source = try source()
        let creation = try await library.beginCreation(request, source: source)
        return try await library.finishImport(creation, source: source) { _ in }
    }

    @Test func anImportTakesItsSystemsTemplate() async throws {
        importer.setSurvey(.linuxSample())
        let source = try source()
        let creation = try await library.beginCreation(importRequest(), source: source)
        #expect(creation.request.image == MachineTemplate.linuxImport.id)
        #expect(creation.request.display == nil, "the template's display joins at the machine")
        let machine = try await library.finishImport(creation, source: source) { _ in }
        #expect(machine.operatingSystem == .linux && machine.engine == .virtualization)
        #expect(machine.display == MachineTemplate.linuxImport.display && machine.sound == nil)
        #expect(machine.clipboard == .standard(for: .linux) && machine.diskBus == .nvme)
        #expect(machine.dataDisks == [DataDisk(file: "disk-2.img", size: 64 << 20, from: "Debian-1.vmdk")])
        #expect(machine.imported?.system == .linux && machine.imported?.identity == .kept)
        importer.setSurvey(.macOSSample())
        let mac = try await importAny(importRequest(name: "mac"))
        #expect(mac.operatingSystem == .macOS && mac.display == MachineTemplate.macOSImport.display)
        #expect(try await library.creations().isEmpty)
        // A person's macOS import plays with its microphone off, an agent's is muted (ADR-0144 point 5).
        #expect(mac.sound == .standard)
        var agents = importRequest(name: "mac-agent")
        agents.creator = "claude"
        #expect(try await importAny(agents).sound == .quiet)
    }

    @Test func aLinuxImportHasNoSeedAndCarriesTheDisc() async throws {
        importer.setSurvey(.linuxSample())
        let machine = try await importAny(importRequest(user: "me"))
        #expect(await store.seeds[machine.id] == nil)
        #expect(await store.importStagings[machine.id]?.agentDisc == true)
        #expect(await store.importStagings[machine.id]?.boot == nil)
        let spec = machine.spec(in: store.bundle(for: machine.id))
        #expect(!spec.disks.contains { $0.image == store.bundle(for: machine.id).seed })
        #expect(
            spec.guestTools == true
                && spec.disks.last == DiskSpec(image: store.bundle(for: machine.id).agentDisc, readOnly: true))
        #expect(spec.disks.first?.bus == .nvme && spec.disks[1].bus == .nvme)
        #expect(machine.account.user == "me")
    }

    @Test func aLinuxImportKeepsItsSettingsMAC() async throws {
        importer.setSurvey(.linuxSample())
        let machine = try await importAny(importRequest())
        #expect(machine.network?.macAddress == MACAddress("00:0c:29:3e:4f:51"))
        #expect(machine.imported?.line.hasSuffix("it keeps its MAC address.") == true)
        let fresh = try await importAny(importRequest(.new, name: "fresh"))
        #expect(fresh.network?.macAddress != MACAddress("00:0c:29:3e:4f:51"))
        #expect(fresh.imported?.identity == .new)
    }

    @Test func aLinuxMACAnotherMachineHasIsReplaced() async throws {
        var other = MachineConfiguration(
            name: "other", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: MACAddress("00:0c:29:3e:4f:51")!), account: GuestAccount(user: "me"))
        other.createdAt = .now
        try await store.update(other)
        importer.setSurvey(.linuxSample())
        let machine = try await importAny(importRequest())
        #expect(machine.network?.macAddress != MACAddress("00:0c:29:3e:4f:51"))
        #expect(machine.imported?.identity == .new)
    }

    @Test func aSystemUUIDIsRefusedForLinuxAndMacOS() async throws {
        for survey in [ImportSurvey.linuxSample(), .macOSSample()] {
            importer.setSurvey(survey)
            await #expect(
                throws: ServiceError.machineRequestRefused(MachineRequestProblem(.identity, .identityNotForSystem))
            ) {
                _ = try await library.beginCreation(importRequest(.systemUUID(Self.uuid)), source: try source())
            }
        }
    }

    @Test func aMacOSImportKeepsItsIdentifier() async throws {
        importer.setSurvey(.macOSSample())
        let machine = try await importAny(importRequest(user: "Jane"))
        #expect(importer.conversions.last?.options == ImportConversion(otherDisks: true, macIdentifier: true))
        #expect(machine.imported?.identity == .kept && machine.account.user == "Jane")
        #expect(machine.imported?.identityWarning == ImportSurvey.macIdentityText(kept: true))
        #expect(machine.id.rawValue != Self.uuid && machine.requirements == nil)
        #expect(await store.importStagings[machine.id]?.agentDisc == false)
    }

    // Keeping a Mac identifier warns about iCloud but does not refuse the copy (ADR-0132 point 7).
    @Test func aKeptMacIdentifierIsNeverRefused() async throws {
        importer.setSurvey(.macOSSample())
        let first = try await importAny(importRequest(name: "first"))
        let second = try await importAny(importRequest(name: "second"))
        #expect(first.id != second.id && second.imported?.identity == .kept)
    }

    @Test func newIdentityWritesNoIdentifier() async throws {
        importer.setSurvey(.macOSSample())
        let machine = try await importAny(importRequest(.new))
        #expect(importer.conversions.last?.options.macIdentifier == false)
        #expect(machine.imported?.line.hasSuffix("it has a new machine identifier.") == true)
    }

    @Test func anASIFImportTakesItsSizeFromTheConversion() async throws {
        importer.setSurvey(.linuxSample(asif: true, otherDisks: 0))
        let source = try source()
        let creation = try await library.beginCreation(importRequest(), source: source)
        #expect(creation.request.diskSize == MachineConfiguration.minimumDiskSize)
        let machine = try await library.finishImport(creation, source: source) { _ in }
        #expect(machine.diskSize == ImportSurvey.convertedASIFSize)
        #expect(try await library.machine(named: machine.name).diskSize == ImportSurvey.convertedASIFSize)
    }

    // diskutil's ASIF file of a full disk is larger than the disk; its conversion lowers the estimate, and a resume
    // still reads the same machine.
    @Test func anASIFFileLargerThanItsDiskIsTheSameMachine() async throws {
        var survey = ImportSurvey.linuxSample(asif: true, otherDisks: 0)
        survey.disk.estimate = ImportSurvey.convertedASIFSize + (2 << 20)
        importer.setSurvey(survey)
        let machine = try await importAny(importRequest())
        #expect(machine.diskSize == ImportSurvey.convertedASIFSize)
    }

    // The machine staged before the conversion lists no disk until an ASIF disk's size is known; once converted it
    // lists them all, in the settings' order.
    @Test func anASIFOtherDiskBeforeARawOneKeepsTheOrder() async throws {
        var survey = ImportSurvey.linuxSample(otherDisks: 2)
        survey.otherDisks[0].format = .asif
        survey.otherDisks[0].file = "Data/data.asif"
        survey.otherDisks[0].virtualSize = nil
        importer.setSurvey(survey)
        let machine = try await importAny(importRequest())
        #expect(
            machine.dataDisks == [
                DataDisk(file: "disk-2.img", size: ImportSurvey.convertedASIFSize, from: "Data/data.asif"),
                DataDisk(file: "disk-3.img", size: 64 << 20, from: "Debian-2.vmdk"),
            ])
    }

    @Test func roomCountsEveryDiskAndASIFTwice() async throws {
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 12 << 30, free: 12 << 30))
        importer.setSurvey(.linuxSample(asif: true))
        await #expect(
            throws: ServiceError.insufficientSpace(
                needed: (12 << 30) + (64 << 20), available: 12 << 30, volume: "Macintosh HD", purpose: .creation)
        ) {
            _ = try await library.beginCreation(importRequest(), source: try source())
        }
        let machine = try await importAny(importRequest(name: "alone", otherDisks: false))
        #expect(machine.dataDisks == nil && importer.conversions.last?.options.otherDisks == false)
        #expect(machine.imported?.leftBehind.contains(.otherDisks(["Debian-1.vmdk"])) == true)
    }

    @Test func aResumeComparesEveryDisk() async throws {
        importer.setSurvey(.linuxSample())
        let creation = try await library.beginCreation(importRequest(), source: try source())
        var otherSize = ImportSurvey.linuxSample()
        otherSize.otherDisks[0].virtualSize = 128 << 20
        var fewer = ImportSurvey.linuxSample(otherDisks: 0)
        fewer.sourceName = "Debian"
        var otherBoot = ImportSurvey.linuxSample()
        otherBoot.boot = .linux(
            LinuxBoot(partition: 2, firstLBA: 2048, sectors: 262_144, partitionGUID: UUID(), description: "x"))
        for other in [otherSize, fewer, otherBoot] {
            importer.convertAs(other)
            await #expect(throws: ServiceError.importRefused(.otherMachine)) {
                _ = try await library.finishImport(creation, source: try source()) { _ in }
            }
        }
        var mac = ImportSurvey.macOSSample()
        importer.setSurvey(mac)
        importer.convertAs(nil)
        let macCreation = try await library.beginCreation(importRequest(name: "mac"), source: try source())
        mac.platformDigest = String(repeating: "cd", count: 32)
        importer.convertAs(mac)
        await #expect(throws: ServiceError.importRefused(.otherMachine)) {
            _ = try await library.finishImport(macCreation, source: try source()) { _ in }
        }
    }

    // Web pages stay blank in macOS 27 below 4 CPUs; the result says so and `vm info` doesn't (ADR-0147 point 5).
    @Test func aMacOSImportBelowFourCPUsGetsFourAndSaysSo() async throws {
        var mac = ImportSurvey.macOSSample()
        mac.cpuCount = 2
        importer.setSurvey(mac)
        let raised = try await importAny(importRequest(name: "raised"))
        #expect(raised.cpuCount == 4 && raised.imported?.cpuCountInApp == 2)
        #expect(raised.imported?.raisedCPUCountLine == mac.raisedCPUCountLine)
        #expect(try await library.machine(named: "raised").imported?.cpuCountInApp == 2)
        var asked = importRequest(name: "asked")
        asked.cpuCount = 2
        let kept = try await importAny(asked)
        #expect(kept.cpuCount == 2 && kept.imported?.cpuCountInApp == nil)
        importer.setSurvey(.macOSSample())
        let four = try await importAny(importRequest(name: "four"))
        #expect(four.cpuCount == 4 && four.imported?.cpuCountInApp == nil)
    }

    @Test func aLinuxImportKeepsItsAppsCPUs() async throws {
        importer.setSurvey(.linuxSample())
        let machine = try await importAny(importRequest())
        #expect(machine.cpuCount == 2 && machine.imported?.cpuCountInApp == nil)
    }

    @Test func refreshSeedSkipsAnImport() async throws {
        importer.setSurvey(.linuxSample())
        let machine = try await importAny(importRequest(user: "me"))
        try await library.refreshSeed(of: machine)
        #expect(await store.rewrittenSeeds[machine.id] == nil)
    }

    // A clone is a new machine: a new MAC and a seed, whose account needs a name (ADR-0147 point 2).
    @Test func aCloneOfALinuxImportIsAPlainLinuxMachineWithASeed() async throws {
        importer.setSurvey(.linuxSample())
        let machine = try await importAny(importRequest())
        let clone = try await library.clone(
            machine, files: nil, snapshot: nil, as: "clone", isEphemeral: false, owner: nil)
        #expect(clone.imported == nil && clone.network?.macAddress != machine.network?.macAddress)
        #expect(clone.account.user == "me" && clone.dataDisks == machine.dataDisks)
        let seed = try #require(await store.seeds[clone.id])
        #expect(seed.user == "me" && seed.macAddress == clone.network?.macAddress)
        #expect(
            !clone.spec(in: store.bundle(for: clone.id)).disks.contains {
                $0.image == store.bundle(for: clone.id).agentDisc
            })
    }

    @Test func aUserIsRefusedForAWindowsImport() async throws {
        await #expect(throws: ServiceError.machineRequestRefused(MachineRequestProblem(.user, .notForImport))) {
            _ = try await library.beginCreation(importRequest(user: "me"), source: try source())
        }
    }

    @Test func writesThePreparationDiscIntoTheHandedFile() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "osmates-disc-\(UUID().uuidString).iso")
        FileManager.default.createFile(atPath: url.path, contents: Data("old".utf8))
        defer { try? FileManager.default.removeItem(at: url) }
        let handle = try FileHandle(forWritingTo: url)
        try await library.writePreparationDisc(into: handle)
        try handle.close()
        #expect(try Data(contentsOf: url).starts(with: FakeMachineStore.agentDisc))
        #expect(await store.agentDiscsWritten == 1)
    }
}
