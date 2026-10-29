import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1))) struct MachineCreatorModelTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let restoreImages = FakeRestoreImageCatalog()
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue
    let service: ForwardingService

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher,
            library: .fake(store: store, images: images, restoreImages: restoreImages), hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(),
            processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(
                workerExit: .milliseconds(200), powerOffTimeout: .milliseconds(100),
                forceQuitTimeout: .milliseconds(100)))
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
        service = ForwardingService(supervisor)
    }

    func makeModel(taken: Set<String> = []) async throws -> MachineCreatorModel {
        MachineCreatorModel(
            service: service, jobs: jobs, templates: try await supervisor.templates(), host: .fake,
            takenNames: taken, defaultUser: "dat", availableKeys: ["ssh-ed25519 AAAA dat@mac"],
            timing: MachineCreatorModel.Timing(estimateDelay: .milliseconds(10)))
    }

    func choose(_ id: String, in model: MachineCreatorModel) throws {
        model.choose(try #require(model.choices.first { $0.id == id }))
    }

    func until(_ condition: @MainActor () async throws -> Bool) async throws {
        for _ in 0..<300 where !(try await condition()) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    @Test func offersEveryTemplate() async throws {
        let model = try await makeModel()
        await model.load()

        #expect(
            model.choices.map(\.id) == [
                "debian-13", "ubuntu-26.04", "fedora-44", "linux", "macos", "macos-file", "windows",
            ])
        #expect(model.choices.filter(\.takesFile).map(\.template.id) == ["macos", "windows"])
        #expect(model.latestRestoreImage == FakeRestoreImageCatalog.latest)
        #expect(model.downloadSizes.keys.sorted() == ["debian-13", "fedora-44", "ubuntu-26.04"])
    }

    @Test func fillsTheTemplatesDefaults() async throws {
        let model = try await makeModel(taken: ["windows"])
        try choose("windows", in: model)

        #expect(model.step == .configure)
        #expect(model.cpuCount == 4 && model.memorySize == 8 << 30 && model.diskSize == 64 << 30)
        #expect(model.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        #expect(model.name == "windows-2" && model.user == "dat")
        try choose("debian-13", in: model)
        #expect(model.name == "debian" && model.display == nil && model.authorizedKeys == ["ssh-ed25519 AAAA dat@mac"])
        model.back()
        #expect(model.step == .chooseSystem)
    }

    @Test func showsFieldProblemsAsFieldsChange() async throws {
        let model = try await makeModel(taken: ["web"])
        try choose("debian-13", in: model)
        #expect(model.problems.isEmpty)

        model.name = "Web Server"
        #expect(model.problems(for: .name) == [MachineRequestProblem(.name, .nameNotALabel)])
        model.name = "web"
        #expect(model.problems(for: .name) == [MachineRequestProblem(.name, .nameTaken)])
        model.name = "api"
        #expect(model.problems.isEmpty)
    }

    @Test func refusesMismatchedPasswords() async throws {
        let model = try await makeModel()
        try choose("macos", in: model)
        model.password = "secret"
        model.passwordConfirmation = "secrets"

        #expect(
            model.problems(for: .passwordConfirmation) == [
                MachineRequestProblem(.passwordConfirmation, .passwordsDiffer)
            ])
        model.passwordConfirmation = "secret"
        #expect(model.problems.isEmpty)
    }

    @Test func boundsCPUsAndMemoryByTheTemplatesEngine() async throws {
        let model = try await makeModel()
        try choose("windows", in: model)
        #expect(model.cpuRange == 2...10 && model.memoryRange == (4 << 30)...(32 << 30))
        #expect(model.minimumDiskSize == 64 << 30)
        try choose("debian-13", in: model)
        #expect(model.cpuRange == 1...10 && model.memoryRange == (512 << 20)...(28 << 30))
        model.cpuCount = 11
        #expect(model.problems(for: .cpuCount) == [MachineRequestProblem(.cpuCount, .tooManyCPUs(maximum: 10))])
    }

    // macOS from Apple makes the account in its set-up boot; an IPSW's version is known once copied (ADR-0080).
    @Test func macOSAsksForAPasswordUnlessAnIPSWIsChosen() async throws {
        let model = try await makeModel()
        await model.load()
        try choose("macos", in: model)
        #expect(model.problems(for: .password) == [MachineRequestProblem(.password, .passwordRequired)])
        model.password = "sec\nret"
        model.passwordConfirmation = "sec\nret"
        #expect(model.problems(for: .password) == [MachineRequestProblem(.password, .passwordHasLineBreak)])

        model.password = ""
        model.passwordConfirmation = ""
        try choose("macos-file", in: model)
        #expect(model.problems(for: .password).isEmpty)
        await model.chooseFile(try FakeHandedFiles.make(Data("IPSW".utf8), named: "Restore.ipsw"))
        #expect(model.problems(for: .password).isEmpty)
    }

    // osmatesd loads an IPSW only from its copy, which the creation makes.
    @Test func usesTheTemplatesMinimumsForAnIPSW() async throws {
        let model = try await makeModel()
        try choose("macos-file", in: model)
        #expect(model.problems(for: .installationFile).count == 1)

        await model.chooseFile(try FakeHandedFiles.make(Data("IPSW".utf8), named: "Restore.ipsw"))

        #expect(model.fileInfo == InstallationFileInfo(name: "Restore.ipsw", size: 4))
        #expect(model.restoreImage == nil && model.memoryRange.lowerBound == MachineTemplate.macOS.minimums.memorySize)
        #expect(model.problems(for: .installationFile).isEmpty)
        #expect(restoreImages.loaded.isEmpty)
        try await until { model.canCreate }
    }

    // A file chosen while another is checked replaces it, whichever check ends last.
    @Test func keepsTheNewerFileWhenAnOlderCheckEndsLast() async throws {
        let model = try await makeModel()
        try choose("macos-file", in: model)
        let older = try FakeHandedFiles.make(Data("OLD".utf8), named: "Older.ipsw")
        let newer = try FakeHandedFiles.make(Data("NEW".utf8), named: "Newer.ipsw")
        service.holdInspections()
        let first = Task { await model.chooseFile(older) }
        try await until { service.heldInspections == 1 }
        let second = Task { await model.chooseFile(newer) }
        try await until { service.heldInspections == 2 }

        service.releaseNewestInspection()
        await second.value
        #expect(model.fileInfo?.name == "Newer.ipsw" && !model.isInspecting)
        service.releaseNewestInspection()
        await first.value

        #expect(model.installationFile?.name == "Newer.ipsw" && model.fileInfo?.name == "Newer.ipsw")
    }

    @Test func refreshesTheEstimateWhenTheDiskOrFileChanges() async throws {
        let model = try await makeModel()
        try choose("windows", in: model)
        try await until { model.estimate?.diskSize == 64 << 30 }
        #expect(model.estimate?.mediaCopy == 0)

        model.diskSize = 128 << 30
        try await until { model.estimate?.diskSize == 128 << 30 }
        await model.chooseFile(try FakeHandedFiles.make(Data(count: 1024), named: "Win11_Arm64.iso"))
        try await until { model.estimate?.mediaCopy == 1024 }
    }

    @Test func showsWhyTheSpaceCouldNotBeMeasured() async throws {
        await store.setVolumeUnreadable(true)
        let model = try await makeModel()
        try choose("debian-13", in: model)
        try await until { model.estimateFailure != nil }
        #expect(model.estimate == nil && !model.canCreate)

        await store.setVolumeUnreadable(false)
        model.measureAgain()

        try await until { model.estimate != nil }
        #expect(model.estimateFailure == nil)
        try await until { model.canCreate }
    }

    @Test func createHandsTheFileAndStartsAJob() async throws {
        let model = try await makeModel()
        try choose("windows", in: model)
        model.password = "secret"
        model.passwordConfirmation = "secret"
        await model.chooseFile(try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso"))
        try await until { model.canCreate }

        let job = try #require(await model.create())

        #expect(job.kind == .createMachine && job.machine == "windows")
        try await until { !launcher.launched.isEmpty }
        let id = try #require(launcher.launched.first)
        #expect(await store.received[store.stagingBundle(for: id).installationMedia] == Data("ISO".utf8))
        try await jobs.cancelJob(job.id)
    }

    @Test func keepsNoPasswordAfterCreate() async throws {
        let model = try await makeModel()
        try choose("macos", in: model)
        model.password = "secret"
        model.passwordConfirmation = "secret"
        try await until { model.canCreate }

        _ = try #require(await model.create())

        #expect(model.password.isEmpty && model.passwordConfirmation.isEmpty)
    }

    @Test func disablesCreateWhileThereAreErrors() async throws {
        let model = try await makeModel()
        try choose("windows", in: model)
        #expect(!model.canCreate, "Windows needs its ISO and a password")
        #expect(await model.create() == nil)
        model.password = "secret"
        model.passwordConfirmation = "secret"
        #expect(!model.canCreate)
        await model.chooseFile(try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso"))
        try await until { model.canCreate }
        model.name = "2026"
        #expect(!model.canCreate)
    }

    // Until osmatesd says how much space there is, Create waits.
    @Test func waitsForTheEstimateBeforeCreate() async throws {
        let model = try await makeModel()
        try choose("debian-13", in: model)

        #expect(model.estimate == nil && !model.canCreate)
        try await until { model.canCreate }
    }

    @Test func warningsDoNotBlockCreate() async throws {
        let model = try await makeModel()
        try choose("windows", in: model)
        model.password = "secret"
        model.passwordConfirmation = "secret"
        await model.chooseFile(try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso"))
        model.memorySize = 30 << 30

        #expect(model.problems == [MachineRequestProblem(.memorySize, .memoryLeavesTheMacLittle(left: 2 << 30))])
        try await until { model.canCreate }
    }

    // ADR-0106: the welcome's click asks at once, once, and leaves nothing scheduled: a later estimate would come
    // within the short delay.
    @Test func estimateNowAsksOnceWithoutTheDelay() async throws {
        let model = MachineCreatorModel(
            service: service, jobs: jobs, templates: try await supervisor.templates(), host: .fake, takenNames: [],
            defaultUser: "dat", timing: MachineCreatorModel.Timing(estimateDelay: .milliseconds(20)))
        try choose("debian-13", in: model)
        #expect(service.calls("storageEstimate") == 0)

        await model.estimateNow()

        #expect(service.calls("storageEstimate") == 1)
        #expect(model.estimate?.isEnough == true && model.canCreate)
        try await Task.sleep(for: .milliseconds(200))
        #expect(service.calls("storageEstimate") == 1)
    }

    @Test func refusesCreateWithoutSpace() async throws {
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 20, free: 1 << 20))
        let model = try await makeModel()
        try choose("debian-13", in: model)

        try await until { model.estimate != nil }
        #expect(model.estimate?.isEnough == false && !model.canCreate)
    }
}
