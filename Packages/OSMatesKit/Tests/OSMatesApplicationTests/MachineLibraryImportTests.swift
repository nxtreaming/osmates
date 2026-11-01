import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// Another app's Windows machine through the library: identity, room, staging, the Keychain and the preparation disc
// (ADR-0117).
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
            folder: "/Users/dat/Machines/Windows 11", chosen: nil,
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
        #expect(machine.id.rawValue == Self.uuid && machine.name == "windows-11" && machine.operatingSystem == .windows)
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
        #expect(staging.boot == ImportSurvey.sample().boot)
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

    // A cancel during the disk's conversion ends the child and takes the staging bundle and the creation with it.
    @Test func cancellingTheJobEndsTheConversionAndDeletesTheStaging() async throws {
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(
                rejoinGrace: .seconds(10), workerExit: .milliseconds(200), powerOffTimeout: .milliseconds(100),
                forceQuitTimeout: .milliseconds(100)))
        let jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem(),
            progressInterval: .milliseconds(10))
        importer.holdConversion(true)
        let job = try await jobs.startJob(.createMachine(request()), media: try source())
        for _ in 0..<300 where importer.conversions.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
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
        otherPartition.boot.partitionGUID = UUID()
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
