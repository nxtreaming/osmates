import Foundation
import OSMatesApplication
import OSMatesDomain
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
        try await creator.until { creator.service.heldInspections == 1 }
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
        try await creator.until { model.canCreate }

        let job = try #require(await model.create())

        #expect(job.kind == .createMachine && job.machine == "windows")
        try await creator.until { !creator.launcher.launched.isEmpty }
        let id = try #require(creator.launcher.launched.first)
        #expect(await store.received[store.stagingBundle(for: id).installationMedia] == Data("Microsoft's ISO".utf8))
        try await creator.jobs.cancelJob(job.id)
    }

    @Test func showsAWrongWindowsISOOnTheWindowsForm() async throws {
        let model = try await creator.makeModel()
        await images.setWindowsReading(.unsuitable(.architecture(9, evaluation: false)))

        await model.open(try opened("Win11_x64.iso", .iso))

        #expect(model.step == .configure && model.choice?.id == "windows" && model.openedFile == nil)
        #expect(model.installationFile?.name == "Win11_x64.iso" && model.failure == nil)
        #expect(
            model.problems(for: .installationFile) == [
                MachineRequestProblem(.installationFile, .unsuitableMedia(.architecture(9, evaluation: false)))
            ])
        #expect(!model.canCreate)
    }

    @Test(arguments: [WindowsMediaProblem.notUDF, .noWindowsImage])
    func keepsAnISOWithoutWindowsOnTheFirstStep(_ problem: WindowsMediaProblem) async throws {
        let model = try await creator.makeModel()
        await images.setWindowsReading(.unsuitable(problem))

        await model.open(try opened("debian.iso", .iso))

        #expect(model.step == .chooseSystem && model.choice == nil)
        #expect(model.openedFile == .refused(OpenedFileProblem.notWindowsMedia.explanation(file: "debian.iso")))
        #expect(model.installationFile == nil && model.failure == nil)
        #expect(try await creator.jobs.jobs().isEmpty)
        #expect(creator.launcher.launched.isEmpty)
        #expect(await store.records.isEmpty)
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
        try await creator.until { creator.service.heldInspections == 1 }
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
        try await creator.until { creator.service.heldInspections == 1 }
        let ipsw = try opened("UniversalMac.ipsw", .ipsw)
        let opening = Task { await model.open(ipsw) }
        try await creator.until { creator.service.heldInspections == 2 }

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
            takenNames: [], defaultUser: "dat", timing: MachineCreatorModel.Timing(estimateDelay: .milliseconds(10)))
        await model.open(try opened("win.iso", .iso))
        model.name = "work"
        model.password = "secret"
        model.passwordConfirmation = "secret"
        try await creator.until { model.canCreate }
        return (model, starts)
    }

    @Test func noFormTakesAFileWhileCreateRunsOrOnceItCreated() async throws {
        let (model, starts) = try await formWithHeldCreate()

        let creating = Task { await model.create() }
        try await creator.until { await starts.waiting == 1 }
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
        try await creator.until { await starts.waiting == 1 }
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
            await model.chooseDroppedFile(dropped)
            #expect(model.fileRowRefusal == OpenedFileProblem.wrongKind(.iso).explanation(file: dropped.name))
            #expect(model.installationFile?.name == "win.iso" && model.windowsMedia != nil && model.name == "work")
        }
        #expect(await images.windowsMediaReads == ["win.iso"])

        await model.chooseDroppedFile(
            OpenedFile(name: "locked.iso", content: .unreadable(CocoaError(.fileReadNoPermission))))
        #expect((model.failure as? CocoaError)?.code == .fileReadNoPermission)
        #expect(model.fileRowRefusal == OpenedFileProblem.wrongKind(.iso).explanation(file: "notes.txt"))
        #expect(model.installationFile?.name == "win.iso" && model.name == "work")
        model.failure = nil

        await model.chooseDroppedFile(try opened("second.iso", .iso))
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
        try await creator.until { creator.service.heldInspections == 1 }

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
