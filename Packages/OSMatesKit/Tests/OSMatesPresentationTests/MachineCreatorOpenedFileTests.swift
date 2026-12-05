import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// A file opened with OSMates or dropped on its library opens the creator of its kind, on MachineCreatorModelTests'
// supervisor, whose image fake reads every ISO as Microsoft's 26300 one (ADR-0122).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct MachineCreatorOpenedFileTests {
    let creator = MachineCreatorModelTests()

    var images: FakeImageProvider { creator.images }
    var store: FakeMachineStore { creator.store }

    func opened(_ name: String, _ kind: InstallationFileKind, contents: String = "ISO") throws -> OpenedFile {
        OpenedFile(
            name: name, content: .installationFile(try FakeHandedFiles.make(Data(contents.utf8), named: name), kind))
    }

    static let notes = OpenedFile(name: "notes.txt", content: .otherKind)

    @Test func opensAnIPSWOnTheMacOSFileForm() async throws {
        let model = try await creator.makeModel()

        await model.open(try opened("UniversalMac.ipsw", .ipsw, contents: "IPSW"))

        #expect(model.step == .configure && model.choice?.id == "macos-file")
        #expect(model.installationFile?.name == "UniversalMac.ipsw")
        #expect(model.fileInfo == InstallationFileInfo(name: "UniversalMac.ipsw", size: 4))
        #expect(model.problems(for: .password).isEmpty, "optional, as for Choose…")
        #expect(model.openedFile == nil && model.failure == nil)
        #expect(await images.windowsMediaReads.isEmpty)
    }

    @Test func opensMicrosoftsISOOnTheWindowsFormWithOneRead() async throws {
        let model = try await creator.makeModel()
        creator.service.holdInspections()
        let iso = try opened("win.iso", .iso)

        let opening = Task { await model.open(iso) }
        try await eventually(timeout: .seconds(3)) { creator.service.heldInspections == 1 }
        #expect(model.openedFile == .checking("win.iso") && model.isCheckingOpenedFile)
        #expect(model.step == .chooseSystem)
        creator.service.releaseNewestInspection()
        await opening.value

        #expect(model.step == .configure && model.choice?.id == "windows")
        #expect(model.windowsMedia == WindowsMediaSamples.microsoft26300 && model.windowsMedia?.version != nil)
        #expect(model.edition == "Professional" && model.language == "en-US")
        #expect(model.installationFile?.name == "win.iso" && !model.isInspecting)
        #expect(model.openedFile == nil && !model.isCheckingOpenedFile)
        #expect(await images.windowsMediaReads == ["win.iso"])
    }

    @Test func createHandsTheOpenedISO() async throws {
        let model = try await creator.makeModel()
        await model.open(try opened("win.iso", .iso, contents: "Microsoft's ISO"))
        model.password = "secret"
        model.passwordConfirmation = "secret"
        try await eventually(timeout: .seconds(3)) { model.canCreate }

        let job = try #require(await model.create())

        #expect(job.kind == .createMachine && job.machine == "Windows 11")
        try await eventually(timeout: .seconds(3)) { !creator.launcher.launched.isEmpty }
        let id = try #require(creator.launcher.launched.first)
        #expect(await store.received[store.stagingBundle(for: id).installationMedia] == Data("Microsoft's ISO".utf8))
        try await creator.jobs.cancelJob(job.id)
    }

    // Windows Server's ISO too, whose reason says what Microsoft publishes (ADR-0207).
    @Test(arguments: [
        WindowsMediaProblem.architecture(9, evaluation: false), .windowsServer(9, evaluation: true),
        .windowsServer(12, evaluation: false),
    ])
    func showsAWrongWindowsISOOnTheWindowsForm(_ problem: WindowsMediaProblem) async throws {
        let model = try await creator.makeModel()
        await images.setWindowsReading(.unsuitable(problem))

        await model.open(try opened("Win11_x64.iso", .iso))

        #expect(model.step == .configure && model.choice?.id == "windows" && model.openedFile == nil)
        #expect(model.installationFile?.name == "Win11_x64.iso" && model.failure == nil)
        #expect(
            model.problems(for: .installationFile) == [
                MachineRequestProblem(.installationFile, .unsuitableMedia(problem))
            ])
        #expect(!model.canCreate)
    }

    // An ISO without Windows that the firmware boots on an arm64 loader opens Linux from an ISO with its reading, read
    // once for each system; the request names its path, and nothing is copied on the engine (ADR-0122 point 11,
    // ADR-0204).
    @Test(arguments: [WindowsMediaProblem.notUDF, .noWindowsImage])
    func opensAnArm64LinuxISOOnLinuxFromAnISO(_ problem: WindowsMediaProblem) async throws {
        let model = try await creator.makeModel()
        await images.setWindowsReading(.unsuitable(problem))
        let path = URL(filePath: "/Users/me/Downloads/debian-13-arm64-netinst.iso")
        let file = try FakeHandedFiles.make(Data("ISO".utf8), named: "debian.iso", opened: path)

        await model.open(OpenedFile(name: "debian.iso", content: .installationFile(file, .iso)))

        #expect(model.step == .configure && model.choice?.id == MachineTemplate.linuxISOID)
        #expect(model.choice?.template.needsDisc == true && model.choice?.fileKind == .iso)
        #expect(model.openedFile == nil && model.failure == nil && model.installationFile?.name == "debian.iso")
        #expect(model.fileInfo?.linuxLoader == #"\EFI\BOOT\BOOTAA64.EFI on partition 2 (EFI system)"#)
        #expect(await images.windowsMediaReads == ["debian.iso"])
        #expect(await images.installerDiscReads == ["debian.iso"])
        #expect(model.request?.disc == path && model.request?.installationFileName == nil)
        #expect(model.problems(for: .installationFile).isEmpty)
        #expect(await store.records.isEmpty)
        #expect(await store.received.isEmpty)
    }

    // An ISO the firmware would not start a Linux machine from, such as one for x86_64 PCs, stays on the first step
    // with the reading's reason.
    @Test func keepsAnISOWithoutWindowsOrAnArm64LoaderOnTheFirstStep() async throws {
        let model = try await creator.makeModel()
        await images.setWindowsReading(.unsuitable(.notUDF))
        await images.setInstallerDiscReading(.failure(.unsupportedImage(.x86Only)), for: "ubuntu-amd64.iso")

        await model.open(try opened("ubuntu-amd64.iso", .iso))

        #expect(model.step == .chooseSystem && model.choice == nil)
        #expect(
            model.openedFile
                == .refused(
                    OpenedFileProblem.notBootableISO(DiskImageProblem.x86Only.description)
                        .explanation(file: "ubuntu-amd64.iso")))
        #expect(model.installationFile == nil && model.failure == nil)
        #expect(try await creator.jobs.jobs().isEmpty)
        #expect(creator.launcher.launched.isEmpty)
        #expect(await store.records.isEmpty)
        #expect(await store.received.isEmpty)
    }

    // The ISO's path goes through the disc check a disc inserted from the library goes through, which resolves its
    // folder, so that the worker's open, which follows no link, finds it at each start (ADR-0152, ADR-0204).
    @Test func linuxFromAnISOSendsThePathTheDiscCheckGave() async throws {
        let model = try await creator.makeModel { URL(filePath: "/private" + $0.path(percentEncoded: false)) }
        await images.setWindowsReading(.unsuitable(.notUDF))
        let file = try FakeHandedFiles.make(Data("ISO".utf8), named: "debian.iso", opened: URL(filePath: "/tmp/d.iso"))

        await model.open(OpenedFile(name: "debian.iso", content: .installationFile(file, .iso)))

        #expect(model.choice?.id == MachineTemplate.linuxISOID && model.fileRowRefusal == nil)
        #expect(model.installationFile?.name == "debian.iso")
        #expect(model.request?.disc == URL(filePath: "/private/tmp/d.iso"))
    }

    // A path the disc check refuses shows its reason under the file row; the file is neither taken nor read.
    @Test func aLinuxISOTheDiscCheckRefusesIsRefusedUnderTheRow() async throws {
        let refusal = ServiceError.discUnavailable(disc: "debian.iso", reason: .link)
        let model = try await creator.makeModel { _ in throw refusal }
        try creator.choose(MachineTemplate.linuxISOID, in: model)
        let file = try FakeHandedFiles.make(
            Data("ISO".utf8), named: "debian.iso", opened: URL(filePath: "/Users/me/link/debian.iso"))

        await model.chooseFile(file)

        #expect(model.fileRowRefusal == Explanation(refusal))
        #expect(model.installationFile == nil && model.failure == nil && !model.isInspecting)
        #expect(await images.installerDiscReads.isEmpty)
        #expect(model.request?.disc == nil && !model.canCreate)
    }

    // An opened ISO with an arm64 loader still opens Linux from an ISO, with the disc check's reason under its row.
    @Test func anOpenedLinuxISOTheDiscCheckRefusesOpensTheFormWithTheReason() async throws {
        let refusal = ServiceError.discUnavailable(disc: "debian.iso", reason: .notRegular)
        let model = try await creator.makeModel { _ in throw refusal }
        await images.setWindowsReading(.unsuitable(.notUDF))
        let file = try FakeHandedFiles.make(
            Data("ISO".utf8), named: "debian.iso", opened: URL(filePath: "/Users/me/debian.iso"))

        await model.open(OpenedFile(name: "debian.iso", content: .installationFile(file, .iso)))

        #expect(model.step == .configure && model.choice?.id == MachineTemplate.linuxISOID)
        #expect(model.fileRowRefusal == Explanation(refusal) && model.openedFile == nil && model.failure == nil)
        #expect(model.installationFile == nil && model.fileInfo == nil && model.request?.disc == nil)
        #expect(await store.received.isEmpty)
    }

    @Test func refusesAnotherKindWithoutAskingOsmatesd() async throws {
        let model = try await creator.makeModel()

        await model.open(Self.notes)

        #expect(model.step == .chooseSystem)
        #expect(model.openedFile == .refused(OpenedFileProblem.notInstallationFile.explanation(file: "notes.txt")))
        #expect(await images.windowsMediaReads.isEmpty)
        #expect(creator.service.calls("inspectInstallationFile") == 0)
    }

    @Test func aReadThatFailsIsTheAlert() async throws {
        let model = try await creator.makeModel()
        creator.service.holdInspections()
        let iso = try opened("win.iso", .iso)
        let opening = Task { await model.open(iso) }
        try await eventually(timeout: .seconds(3)) { creator.service.heldInspections == 1 }
        #expect(model.isCheckingOpenedFile)

        creator.service.interrupt(with: TestFailure())
        creator.service.releaseNewestInspection()
        await opening.value

        #expect(model.failure is TestFailure)
        #expect(model.openedFile == nil && !model.isCheckingOpenedFile)
        #expect(model.step == .chooseSystem && model.choice == nil && model.installationFile == nil)
        #expect(await store.records.isEmpty)
    }

    @Test func theLastFileWins() async throws {
        let model = try await creator.makeModel()
        creator.service.holdInspections()
        let iso = try opened("win.iso", .iso)
        let reading = Task { await model.open(iso) }
        try await eventually(timeout: .seconds(3)) { creator.service.heldInspections == 1 }
        let ipsw = try opened("UniversalMac.ipsw", .ipsw)
        let opening = Task { await model.open(ipsw) }
        try await eventually(timeout: .seconds(3)) { creator.service.heldInspections == 2 }

        creator.service.releaseNewestInspection()
        await opening.value
        creator.service.releaseNewestInspection()
        await reading.value

        #expect(model.choice?.id == "macos-file" && model.installationFile?.name == "UniversalMac.ipsw")
        #expect(model.windowsMedia == nil && model.openedFile == nil && !model.isInspecting)
    }

    @Test func takesAFileOfTheFormsKindAndKeepsWhatWasTyped() async throws {
        let model = try await creator.makeModel()
        await model.open(try opened("first.iso", .iso))
        model.name = "work"
        model.password = "secret"
        model.passwordConfirmation = "secret"
        let second = try opened("second.iso", .iso)

        #expect(model.takes(second))
        await model.open(second)

        #expect(model.installationFile?.name == "second.iso" && model.windowsMedia != nil)
        #expect(model.name == "work" && model.password == "secret" && model.passwordConfirmation == "secret")
        #expect(await images.windowsMediaReads == ["first.iso", "second.iso"])
    }

    @Test func aFormOfAnotherKindDoesNotTakeIt() async throws {
        let model = try await creator.makeModel()
        try creator.choose("windows", in: model)
        model.name = "work"
        let ipsw = try opened("UniversalMac.ipsw", .ipsw)

        #expect(!model.takes(ipsw) && !model.takes(Self.notes))
        await model.open(ipsw)
        #expect(model.choice?.id == "windows" && model.name == "work" && model.installationFile == nil)

        model.back()
        #expect(model.takes(ipsw))
        await model.open(ipsw)
        #expect(model.choice?.id == "macos-file" && model.installationFile?.name == "UniversalMac.ipsw")
    }

    // A Windows form with its ISO, the name and password typed, whose Create waits for `release`.
    private func formWithHeldCreate() async throws -> (MachineCreatorModel, HeldJobStarts) {
        let starts = HeldJobStarts(creator.jobs)
        let model = MachineCreatorModel(
            service: creator.service, jobs: starts, templates: try await creator.supervisor.templates(), host: .fake,
            taken: MachineNameIndex(taken: []), defaultUser: "me",
            timing: MachineCreatorModel.Timing(estimateDelay: .milliseconds(10)))
        await model.open(try opened("win.iso", .iso))
        model.name = "work"
        model.password = "secret"
        model.passwordConfirmation = "secret"
        try await eventually(timeout: .seconds(3)) { model.canCreate }
        return (model, starts)
    }

    @Test func noFormTakesAFileWhileCreateRunsOrOnceItCreated() async throws {
        let (model, starts) = try await formWithHeldCreate()

        let creating = Task { await model.create() }
        try await eventually(timeout: .seconds(3)) { await starts.waiting == 1 }
        let second = try opened("second.iso", .iso)
        #expect(model.isCreating && !model.takes(second))
        await starts.release()

        let job = try #require(await creating.value)
        #expect(!model.takes(second) && !model.canCreate, "the sheet closes")
        try await creator.jobs.cancelJob(job.id)
    }

    @Test func aFormWhoseCreateFailedTakesTheFileAndKeepsWhatWasTyped() async throws {
        let (model, starts) = try await formWithHeldCreate()

        let creating = Task { await model.create() }
        try await eventually(timeout: .seconds(3)) { await starts.waiting == 1 }
        let second = try opened("second.iso", .iso)
        await starts.release(failing: TestFailure())

        #expect(await creating.value == nil)
        #expect(model.failure is TestFailure && !model.isCreating && model.step == .configure)
        #expect(model.takes(second))
        await model.open(second)
        #expect(model.installationFile?.name == "second.iso" && model.windowsMedia != nil)
        #expect(model.name == "work" && model.password == "secret" && model.passwordConfirmation == "secret")
    }

    @Test func aRowDropOfAnotherKindIsRefusedUnderTheRow() async throws {
        let model = try await creator.makeModel()
        await model.open(try opened("win.iso", .iso))
        model.name = "work"

        for dropped in [try opened("UniversalMac.ipsw", .ipsw), Self.notes] {
            await model.chooseFile(dropped)
            #expect(model.fileRowRefusal == OpenedFileProblem.wrongKind(.iso).explanation(file: dropped.name))
            #expect(model.installationFile?.name == "win.iso" && model.windowsMedia != nil && model.name == "work")
        }
        #expect(await images.windowsMediaReads == ["win.iso"])

        await model.chooseFile(
            OpenedFile(name: "locked.iso", content: .unreadable(CocoaError(.fileReadNoPermission))))
        #expect((model.failure as? CocoaError)?.code == .fileReadNoPermission)
        #expect(model.fileRowRefusal == OpenedFileProblem.wrongKind(.iso).explanation(file: "notes.txt"))
        #expect(model.installationFile?.name == "win.iso" && model.name == "work")
        model.failure = nil

        await model.chooseFile(try opened("second.iso", .iso))
        #expect(model.fileRowRefusal == nil && model.installationFile?.name == "second.iso")
    }

    @Test func anUnreadableFileIsTheAlert() async throws {
        let model = try await creator.makeModel()

        await model.open(OpenedFile(name: "locked.iso", content: .unreadable(CocoaError(.fileReadNoPermission))))

        #expect((model.failure as? CocoaError)?.code == .fileReadNoPermission)
        #expect(model.step == .chooseSystem && model.openedFile == nil)
    }

    // Previous and another system end a read of the earlier form's file, which then changes nothing.
    @Test func choosingAnotherSystemEndsTheEarlierFormsRead() async throws {
        let model = try await creator.makeModel()
        try creator.choose("windows", in: model)
        creator.service.holdInspections()
        let file = try FakeHandedFiles.make(Data("ISO".utf8), named: "win.iso")
        let reading = Task { await model.chooseFile(file) }
        try await eventually(timeout: .seconds(3)) { creator.service.heldInspections == 1 }

        model.back()
        try creator.choose("macos-file", in: model)
        creator.service.releaseNewestInspection()
        await reading.value

        #expect(model.choice?.id == "macos-file" && !model.isInspecting)
        #expect(model.installationFile == nil && model.fileInfo == nil && model.windowsMedia == nil)
    }

    @Test func choosingASystemClearsTheRefusal() async throws {
        let model = try await creator.makeModel()
        await model.open(Self.notes)
        #expect(model.openedFile != nil)

        try creator.choose("debian-13", in: model)

        #expect(model.openedFile == nil && model.step == .configure)
    }
}
