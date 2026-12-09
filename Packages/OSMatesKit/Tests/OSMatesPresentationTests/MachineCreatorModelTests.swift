import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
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

    func makeModel(
        taken: Set<String> = [], discChoice: @escaping @Sendable (URL) throws -> URL = { $0 },
        host: HostCapacity = .fake, discVolume: @escaping @Sendable (URL) -> String? = { _ in nil }
    ) async throws -> MachineCreatorModel {
        MachineCreatorModel(
            service: service, jobs: jobs, templates: try await supervisor.templates(), host: host,
            taken: MachineNameIndex(taken: taken), defaultUser: "me", availableKeys: ["ssh-ed25519 AAAA me@mac"],
            timing: MachineCreatorModel.Timing(estimateDelay: .milliseconds(10)), discChoice: discChoice,
            discVolume: discVolume)
    }

    func choose(_ id: String, in model: MachineCreatorModel) throws {
        model.choose(try #require(model.choices.first { $0.id == id }))
    }

    @Test func offersEveryTemplate() async throws {
        let model = try await makeModel()
        await model.load()

        #expect(
            model.choices.map(\.id) == [
                "debian-13", "ubuntu-26.04", "fedora-44", "ubuntu-26.04-desktop", "debian-13-desktop", "omarchy",
                "ubuntu-26.04-server-iso", "fedora-44-server-iso", "fedora-44-workstation-iso", "centos-stream-10-iso",
                "opensuse-leap-16.0-iso", "freebsd-15.1", "linux", "linux-iso", "macos", "macos-file", "windows",
                "import",
            ])
        #expect(model.choices.filter(\.takesFile).map(\.template.id) == ["linux-iso", "macos", "windows"])
        #expect(model.latestRestoreImage == FakeRestoreImageCatalog.latest)
        #expect(
            model.downloadSizes.keys.sorted() == [
                "centos-stream-10-iso", "debian-13", "debian-13-desktop", "fedora-44", "fedora-44-server-iso",
                "fedora-44-workstation-iso", "freebsd-15.1", "omarchy", "opensuse-leap-16.0-iso", "ubuntu-26.04",
                "ubuntu-26.04-desktop", "ubuntu-26.04-server-iso",
            ])
    }

    // New Machine's list leaves the template for agents out; the welcome opens it by its id (ADR-0236).
    @Test func theTemplateForAgentsOpensByItsIdAlone() async throws {
        let model = try await makeModel()
        #expect(!model.choices.contains { $0.template.id == MachineTemplate.agentLinuxID })

        model.choose(id: MachineTemplate.agentLinuxID)

        #expect(model.template?.id == MachineTemplate.agentLinuxID && model.step == .configure)
        #expect(model.name == "agent-linux" && !model.takesPassword && model.request?.display == nil)
    }

    // A desktop needs its display, so the form offers no None (ADR-0136).
    @Test func theDesktopChoiceTakesItsDisplay() async throws {
        let model = try await makeModel()
        try choose("debian-13-desktop", in: model)

        #expect(model.display == DisplaySpec(width: 1280, height: 800))
        #expect(!model.presets.contains(DisplayPreset(nil)))
        #expect(model.presets.first == DisplayPreset(DisplaySpec(width: 1280, height: 800)))
        #expect(model.request?.display == DisplaySpec(width: 1280, height: 800))
        #expect(model.request?.image == "debian-13-desktop")
        #expect(model.template?.needsPassword == true && model.template?.takesUserData == true)
    }

    // The detail names Debian's image download, the same as debian-13's, and the packages that follow it.
    @Test func theDesktopDetailNamesThePackages() async throws {
        let model = try await makeModel()
        await model.load()

        #expect(model.downloadSizes["debian-13-desktop"] == model.downloadSizes["debian-13"])
        let desktop = try #require(model.choices.first { $0.id == "debian-13-desktop" }?.template.desktop)
        #expect(desktop.packagesDownload == 331_225_732 && desktop.title == "Xfce")
        await images.cache("debian-13")
        await model.load()
        #expect(model.downloadSizes["debian-13-desktop"] == 0, "Debian's image is cached for both")
    }

    // Omarchy installs from its ISO with its own display, and takes no user-data, which it has no cloud-init for
    // (ADR-0156).
    @Test func theOmarchyChoiceTakesItsDisplayAndNoUserData() async throws {
        let model = try await makeModel()
        try choose("omarchy", in: model)

        #expect(model.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        #expect(!model.presets.contains(DisplayPreset(nil)))
        #expect(model.request?.image == "omarchy" && model.request?.memorySize == 8 << 30)
        #expect(model.request?.diskSize == 64 << 30)
        #expect(model.template?.needsPassword == true && model.template?.takesUserData == false)
        #expect(model.template?.desktopTitle == "Hyprland")
    }

    @Test func fillsTheTemplatesDefaults() async throws {
        let model = try await makeModel(taken: ["windows-11"])
        try choose("windows", in: model)

        #expect(model.step == .configure)
        #expect(model.cpuCount == 4 && model.memorySize == 8 << 30 && model.diskSize == 64 << 30)
        #expect(model.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        #expect(model.name == "Windows 11 2" && model.hostName == "windows-11-2" && model.user == "me")
        try choose("debian-13", in: model)
        #expect(model.name == "Debian" && model.hostName == "debian")
        #expect(model.display == nil && model.authorizedKeys == ["ssh-ed25519 AAAA me@mac"])
        model.back()
        #expect(model.step == .chooseSystem)
    }

    // ADR-0233: osmatesd starts the machine once it is made, unless the person unchecks Start when ready.
    @Test func asksForTheStartOnceReadyUnlessUnchecked() async throws {
        let model = try await makeModel()
        try choose("debian-13-desktop", in: model)

        #expect(model.offersStartWhenReady && model.startsWhenReady)
        #expect(model.request?.start == CreationStart())
        model.startsWhenReady = false
        #expect(model.request?.start == nil)
    }

    @Test func showsFieldProblemsAsFieldsChange() async throws {
        let model = try await makeModel(taken: ["web"])
        try choose("debian-13", in: model)
        #expect(model.problems.isEmpty)

        model.name = "Web/Server"
        #expect(model.problems(for: .name) == [MachineRequestProblem(.name, .name(.separator))])
        model.name = "WEB"
        #expect(model.problems(for: .name) == [MachineRequestProblem(.name, .nameTaken("WEB"))])
        model.name = "API Server"
        #expect(model.problems.isEmpty && model.hostName == "api-server")
        model.editHostName("Web")
        #expect(model.problems(for: .hostName) == [MachineRequestProblem(.hostName, .hostNameNotALabel)])
        model.editHostName("web")
        #expect(model.problems(for: .hostName) == [MachineRequestProblem(.hostName, .nameTaken("web"))])
        model.editHostName("api")
        model.name = "API Box"
        #expect(model.hostName == "api" && model.problems.isEmpty, "an edited host name stays")
        model.editHostName("")
        #expect(model.hostName == "api-box", "an emptied one follows the name again")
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

    @Test func onlyTheWindowsISOOffersMicrosoftsDownload() async throws {
        let model = try await makeModel()
        await model.load()
        try choose("windows", in: model)
        #expect(model.formFileKind == .iso && model.offersWindowsDownload)

        try choose(MachineTemplate.linuxISOID, in: model)
        #expect(model.formFileKind == .iso && !model.offersWindowsDownload)

        for id in ["linux", "macos-file", "debian-13"] {
            try choose(id, in: model)
            #expect(!model.offersWindowsDownload)
        }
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

    // macOS 27 opens no web page with fewer than 4 CPUs: the form starts at the template's 4, from Apple or an IPSW,
    // and takes the restore image's 2 from the person.
    @Test func macOSStartsAtFourCPUsAndTakesFewerFromThePerson() async throws {
        let model = try await makeModel()
        await model.load()
        for id in ["macos", "macos-file"] {
            try choose(id, in: model)
            #expect(model.cpuCount == 4 && model.request?.cpuCount == 4, "\(id)")
            #expect(model.cpuRange.lowerBound == 2, "\(id)")
        }
        try choose("macos", in: model)
        model.cpuCount = 2
        #expect(model.request?.cpuCount == 2 && model.problems(for: .cpuCount).isEmpty)
    }

    // A Linux desktop needs a password typed twice, a server takes one or none, and either goes in the request
    // (ADR-0215).
    @Test func linuxAsksForAPasswordOnlyForADesktop() async throws {
        let model = try await makeModel()
        await model.load()
        try choose("debian-13-desktop", in: model)
        #expect(model.problems(for: .password) == [MachineRequestProblem(.password, .passwordRequired)])
        model.password = "tab\there"
        model.passwordConfirmation = "tab\there"
        #expect(model.problems(for: .password) == [MachineRequestProblem(.password, .passwordHasControlCharacter)])
        model.password = "größer café"
        model.passwordConfirmation = "größer"
        #expect(model.problems(for: .password).isEmpty, "OSMates types no Linux password, so any letter goes")
        #expect(
            model.problems(for: .passwordConfirmation)
                == [MachineRequestProblem(.passwordConfirmation, .passwordsDiffer)])
        model.passwordConfirmation = "größer café"
        #expect(model.problems(for: .passwordConfirmation).isEmpty)
        #expect(model.request?.password == "größer café")

        try choose("debian-13", in: model)
        #expect(model.password.isEmpty, "a password typed for another machine is not this one's")
        #expect(model.problems(for: .password).isEmpty && model.request?.password == nil)
        model.password = "secret"
        model.passwordConfirmation = "secret"
        #expect(model.request?.password == "secret")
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
        try await eventually(timeout: .seconds(3)) { model.canCreate }
    }

    // A file chosen while another is checked replaces it, whichever check ends last.
    @Test func keepsTheNewerFileWhenAnOlderCheckEndsLast() async throws {
        let model = try await makeModel()
        try choose("macos-file", in: model)
        let older = try FakeHandedFiles.make(Data("OLD".utf8), named: "Older.ipsw")
        let newer = try FakeHandedFiles.make(Data("NEW".utf8), named: "Newer.ipsw")
        service.holdInspections()
        let first = Task { await model.chooseFile(older) }
        try await eventually(timeout: .seconds(3)) { service.heldInspections == 1 }
        let second = Task { await model.chooseFile(newer) }
        try await eventually(timeout: .seconds(3)) { service.heldInspections == 2 }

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
        try await eventually(timeout: .seconds(3)) { model.estimate?.diskSize == 64 << 30 }
        #expect(model.estimate?.mediaCopy == 0)

        model.diskSize = 128 << 30
        try await eventually(timeout: .seconds(3)) { model.estimate?.diskSize == 128 << 30 }
        await model.chooseFile(try FakeHandedFiles.make(Data(count: 1024), named: "Win11_Arm64.iso"))
        try await eventually(timeout: .seconds(3)) { model.estimate?.mediaCopy == 1024 }
    }

    @Test func showsWhyTheSpaceCouldNotBeMeasured() async throws {
        await store.setVolumeUnreadable(true)
        let model = try await makeModel()
        try choose("debian-13", in: model)
        try await eventually(timeout: .seconds(3)) { model.estimateFailure != nil }
        #expect(model.estimate == nil && !model.canCreate)

        await store.setVolumeUnreadable(false)
        model.measureAgain()

        try await eventually(timeout: .seconds(3)) { model.estimate != nil }
        #expect(model.estimateFailure == nil)
        try await eventually(timeout: .seconds(3)) { model.canCreate }
    }

    @Test func createHandsTheFileAndStartsAJob() async throws {
        let model = try await makeModel()
        try choose("windows", in: model)
        model.password = "secret"
        model.passwordConfirmation = "secret"
        await model.chooseFile(try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso"))
        try await eventually(timeout: .seconds(3)) { model.canCreate }

        let job = try #require(await model.create())

        #expect(job.kind == .createMachine && job.machine == "Windows 11")
        try await eventually(timeout: .seconds(3)) { !launcher.launched.isEmpty }
        let id = try #require(launcher.launched.first)
        #expect(await store.received[store.stagingBundle(for: id).installationMedia] == Data("ISO".utf8))
        try await jobs.cancelJob(job.id)
    }

    @Test func keepsNoPasswordAfterCreate() async throws {
        let model = try await makeModel()
        try choose("macos", in: model)
        model.password = "secret"
        model.passwordConfirmation = "secret"
        try await eventually(timeout: .seconds(3)) { model.canCreate }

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
        try await eventually(timeout: .seconds(3)) { model.canCreate }
        model.editHostName("2026")
        #expect(!model.canCreate, "Windows takes the host name as its computer name")
    }

    // Until osmatesd says how much space there is, Create waits.
    @Test func waitsForTheEstimateBeforeCreate() async throws {
        let model = try await makeModel()
        try choose("debian-13", in: model)

        #expect(model.estimate == nil && !model.canCreate)
        try await eventually(timeout: .seconds(3)) { model.canCreate }
    }

    @Test func warningsDoNotBlockCreate() async throws {
        let model = try await makeModel()
        try choose("windows", in: model)
        model.password = "secret"
        model.passwordConfirmation = "secret"
        await model.chooseFile(try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso"))
        model.memorySize = 30 << 30

        #expect(model.problems == [MachineRequestProblem(.memorySize, .memoryLeavesTheMacLittle(left: 2 << 30))])
        try await eventually(timeout: .seconds(3)) { model.canCreate }
    }

    // ADR-0106: the welcome's click asks at once, once, and leaves nothing scheduled: a later estimate would come
    // within the short delay.
    @Test func estimateNowAsksOnceWithoutTheDelay() async throws {
        let model = MachineCreatorModel(
            service: service, jobs: jobs, templates: try await supervisor.templates(), host: .fake,
            taken: MachineNameIndex(taken: []),
            defaultUser: "me", timing: MachineCreatorModel.Timing(estimateDelay: .milliseconds(20)))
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

        try await eventually(timeout: .seconds(3)) { model.estimate != nil }
        #expect(model.estimate?.isEnough == false && !model.canCreate)
    }
}

// Windows from Another App: the survey fills the form, the identity decides Import, and the disc is saved through
// osmatesd (ADR-0117).
extension MachineCreatorModelTests {
    func source() throws -> HandedSource {
        HandedSource(
            folder: "/Users/me/VMs/Windows 11", chosen: nil, entries: ["Windows 11.vmx"],
            files: [try FakeHandedFiles.make(Data("displayName = \"Windows 11\"\n".utf8), named: "Windows 11.vmx")])
    }

    @Test func theImportReadsASurveyAndFillsTheForm() async throws {
        let model = try await makeModel(taken: ["windows-11"])
        try choose(MachineTemplate.importID, in: model)
        #expect(model.isImport && !model.canCreate)
        await model.chooseImport(try source(), at: URL(filePath: "/Users/me/VMs/Windows 11"))
        #expect(model.importSurvey == .sample() && model.importRefusal == nil)
        #expect(model.name == "Windows 11 2" && model.hostName == "windows-11-2")
        #expect(model.cpuCount == 4 && model.memorySize == 6 << 30)
        #expect(model.importIdentity == .keep && model.canCreate)
        model.identityChoice = .new
        #expect(model.importIdentity == .new && model.canCreate)
    }

    @Test func importWaitsForAUsableIdentity() async throws {
        let importer = FakeMachineImporter(.sample(systemUUID: nil))
        let library = MachineLibrary.fake(store: store, importer: importer)
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        let model = MachineCreatorModel(
            service: ForwardingService(supervisor), jobs: jobs, templates: try await supervisor.templates(),
            host: .fake,
            taken: MachineNameIndex(taken: []), defaultUser: "me")
        try choose(MachineTemplate.importID, in: model)
        await model.chooseImport(try source(), at: nil)
        #expect(model.importIdentity == nil && !model.canCreate)
        #expect(model.problems(for: .identity).map(\.reason) == [.identityRequired])
        model.pastedUUID = "not a uuid"
        #expect(model.problems(for: .identity).map(\.reason) == [.systemUUIDNotUsable] && !model.canCreate)
        model.pastedUUID = "B6D43842-9000-753E-9406-B310EAFA2B1E"
        #expect(model.importIdentity == .systemUUID(UUID(uuidString: "B6D43842-9000-753E-9406-B310EAFA2B1E")!))
        #expect(model.canCreate)
    }

    @Test func aRefusedSurveyKeepsImportDisabled() async throws {
        let importer = FakeMachineImporter()
        importer.refuse(.encrypted)
        let library = MachineLibrary.fake(store: store, importer: importer)
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        let model = MachineCreatorModel(
            service: ForwardingService(supervisor), jobs: jobs, templates: try await supervisor.templates(),
            host: .fake,
            taken: MachineNameIndex(taken: []), defaultUser: "me")
        try choose(MachineTemplate.importID, in: model)
        await model.chooseImport(try source(), at: nil)
        #expect(model.importRefusal?.description.contains("encrypts the machine's disk") == true && !model.canCreate)
    }

    // The library's drop hands a machine's folder to the first step, which opens the import's form with it; a form of
    // another kind lets it wait (ADR-0117, ADR-0122).
    @Test func aDroppedMachineOpensTheImportsForm() async throws {
        let model = try await makeModel()
        let location = URL(filePath: "/Users/me/VMs/Windows 11")
        let dropped = OpenedFile(name: "Windows 11", content: .machine(try source(), location))
        #expect(model.takes(dropped))
        await model.open(dropped)
        #expect(model.isImport && model.step == .configure && model.importLocation == location)
        #expect(model.importSurvey == .sample() && model.canCreate)

        try choose("windows", in: model)
        #expect(!model.takes(dropped))
    }

    // The preparation's notes for the machine read: its disk on another controller than NVMe, and BitLocker.
    @Test func thePreparationNotesFollowTheSurvey() async throws {
        var sata = ImportSurvey.sample()
        sata.disk.controller = .sata
        var plain = ImportSurvey.sample()
        if case .windows(var boot)? = plain.boot {
            boot.bitLockerPartitions = []
            plain.boot = .windows(boot)
        }
        let cases: [(ImportSurvey, [ImportSurvey.PreparationNote])] = [
            (.sample(), [.bitLocker]), (sata, [.controller, .bitLocker]), (plain, []),
        ]
        for (survey, notes) in cases {
            let library = MachineLibrary.fake(store: store, importer: FakeMachineImporter(survey))
            let supervisor = VirtualMachineSupervisor(
                networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
                processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
            let model = MachineCreatorModel(
                service: ForwardingService(supervisor), jobs: jobs, templates: try await supervisor.templates(),
                host: .fake, taken: MachineNameIndex(taken: []), defaultUser: "me")
            try choose(MachineTemplate.importID, in: model)
            #expect(model.importPreparationNotes.isEmpty)
            await model.chooseImport(try source(), at: nil)
            #expect(model.importPreparationNotes == notes)
        }
        #expect(ImportSurvey.PreparationNote.bitLocker.text == ImportSurvey.bitLockerText)
    }

    func importModel(_ survey: ImportSurvey) async throws -> (MachineCreatorModel, FakeMachineImporter) {
        let importer = FakeMachineImporter(survey)
        let library = MachineLibrary.fake(store: store, importer: importer)
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        let model = MachineCreatorModel(
            service: ForwardingService(supervisor), jobs: jobs, templates: try await supervisor.templates(),
            host: .fake, taken: MachineNameIndex(taken: []), defaultUser: "me")
        return (model, importer)
    }

    // One choice imports every system; the survey says which template the form checks against (ADR-0147 point 1).
    @Test func oneChoiceImportsEachSystem() async throws {
        let (model, _) = try await importModel(.linuxSample(controller: .sata))
        #expect(model.choices.count { $0.template.source == .otherApp } == 1)
        try choose(MachineTemplate.importID, in: model)
        #expect(model.request == nil && model.presets.isEmpty && !model.canCreate, "no system before the survey")
        await model.chooseImport(try source(), at: nil)
        #expect(model.importSurvey?.system == .linux && model.canCreate)
        #expect(model.presets == DisplayPreset.presets(for: .linuxImport))
        #expect(model.importPreparationNotes == [.initramfs(.sata)])
        #expect(model.display == MachineTemplate.linuxImport.display)
        let request = try #require(model.request)
        #expect(request.image == MachineTemplate.linuxImport.id && request.importIdentity == .keep)
        model.user = "-me"
        #expect(model.problems(for: .user).map(\.reason) == [.invalidUser] && !model.canCreate)
        model.user = "me"
        model.bringsOtherDisks = false
        #expect(model.request?.user == "me" && model.request?.importOtherDisks == false && model.canCreate)
        model.identityChoice = .new
        #expect(model.request?.importIdentity == .new)
    }

    @Test func aMacOSImportKeepsItsIdentifierOrTakesANewOne() async throws {
        let (model, _) = try await importModel(.macOSSample())
        try choose(MachineTemplate.importID, in: model)
        await model.chooseImport(try source(), at: nil)
        #expect(model.importIdentity == .keep && !model.pastedUUIDIsInvalid && model.canCreate)
        model.password = "abc"
        model.passwordConfirmation = "abc"
        #expect(model.canCreate, "an imported account's password is its own")
        #expect(model.request?.password == "abc")
    }

    // The form starts a macOS machine its app gave 2 CPUs at 4 and says why while it stays there (ADR-0147 point 5).
    @Test func aMacOSImportBelowFourCPUsStartsAtFour() async throws {
        var mac = ImportSurvey.macOSSample()
        mac.cpuCount = 2
        let (model, _) = try await importModel(mac)
        try choose(MachineTemplate.importID, in: model)
        await model.chooseImport(try source(), at: nil)
        #expect(model.cpuCount == 4 && model.request?.cpuCount == 4)
        #expect(model.importCPUCountNote == mac.raisedCPUCountLine && model.importCPUCountNote != nil)
        model.cpuCount = 2
        #expect(model.importCPUCountNote == nil && model.request?.cpuCount == 2 && model.canCreate)
        let (linux, _) = try await importModel(.linuxSample())
        try choose(MachineTemplate.importID, in: linux)
        await linux.chooseImport(try source(), at: nil)
        #expect(linux.cpuCount == 2 && linux.importCPUCountNote == nil)
    }

    // A Linux disk handed alone may also become a Linux machine set up anew (ADR-0147 point 1).
    @Test func aLoneLinuxDiskOffersLinuxFromADiskImage() async throws {
        var lone = ImportSurvey.linuxSample(otherDisks: 0)
        lone.layout = .disk
        let (model, _) = try await importModel(lone)
        try choose(MachineTemplate.importID, in: model)
        let file = try FakeHandedFiles.make(Data(count: 1 << 20), named: "debian.img")
        await model.chooseImport(HandedSource(file), at: nil)
        #expect(model.offersDiskImage)
        await model.useAsDiskImage()
        #expect(model.template?.id == MachineTemplate.linuxImage.id && model.installationFile?.name == "debian.img")
        #expect(model.importSurvey == nil)
        let (folder, _) = try await importModel(.linuxSample())
        try choose(MachineTemplate.importID, in: folder)
        await folder.chooseImport(try source(), at: nil)
        #expect(!folder.offersDiskImage)
    }

    // The app replaces the file the person chose only when osmatesd wrote the whole disc.
    @Test func savesThePreparationDiscThroughOsmatesd() async throws {
        let model = try await makeModel()
        try choose(MachineTemplate.importID, in: model)
        let url = FileManager.default.temporaryDirectory.appending(path: "osmates-prep-\(UUID().uuidString).iso")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(await model.savePreparationDisc(to: try FileHandle(forWritingTo: url)))
        #expect(model.failure == nil && !model.isSavingDisc)
        #expect(try Data(contentsOf: url) == FakeMachineStore.agentDisc)

        #expect(await model.savePreparationDisc(to: try FileHandle(forReadingFrom: url)) == false)
        #expect(model.failure != nil && !model.isSavingDisc)
    }
}
