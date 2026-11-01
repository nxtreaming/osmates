import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0104: a handed file that cannot install its system is the wrong input. Its copy and the staged machine go; the
// creation keeps its name, its request and its password, and waits for another file.
extension VirtualMachineSupervisorTests {
    func refusedWindowsCreation(_ problem: WindowsMediaProblem) async throws -> (any Error, MachineCreation) {
        let supervisor = makeSupervisor()
        await store.refuseMedia(problem)
        let creation = try createWindows(in: supervisor)
        do {
            _ = try await creation.value
            throw TestFailure()
        } catch {
            let refused = try #require(try await supervisor.creations().first?.creation)
            return (error, refused)
        }
    }

    @Test(arguments: [WindowsMediaProblem.notUDF, .missingSetupFile("sources/boot.wim")])
    func aWindowsFileThatCannotBootSetupWaitsForAnother(_ problem: WindowsMediaProblem) async throws {
        let (error, refused) = try await refusedWindowsCreation(problem)

        let expected = ServiceError.installationMediaRefused(creation: "win", file: "Win11_Arm64.iso", problem)
        #expect(error as? ServiceError == expected)
        #expect(expected.explanation.kind == .wrongInput)
        #expect(refused.failure == expected.explanation)
        #expect(!refused.mediaStaged && refused.phase == .copy && refused.needsInstallationFile)
        #expect(await store.discardedInstallationFiles == [refused.id])
        #expect(try secrets.secret(for: refused.id.description) == "secret", "its password stays")
        #expect(launcher.launched.isEmpty, "no worker ran")
    }

    @Test func aResumeOfARefusedFileNeedsAnotherAndCopiesIt() async throws {
        let supervisor = makeSupervisor()
        await store.refuseMedia(.notUDF)
        _ = try? await createWindows(in: supervisor).value
        let refusal = ServiceError.installationMediaRefused(creation: "win", file: "Win11_Arm64.iso", .notUDF)

        await #expect(throws: ServiceFailure(explanation: refusal.explanation)) {
            try await supervisor.resumeCreation(named: "win")
        }
        await store.refuseMedia(nil)
        let other = try FakeHandedFiles.make(Data("ARM".utf8), named: "Win11_25H2_Arm64.iso")
        let resumed = Task { try await supervisor.resumeCreation(named: "win", media: other) }
        let id = try await launchedWorker()

        #expect(await store.received[store.stagingBundle(for: id).installationMedia] == Data("ARM".utf8))
        resumed.cancel()
        _ = try? await resumed.value
    }

    // The same file would be refused the same way, so a resume without another says the refusal again and keeps it,
    // with the download page.
    @Test func aResumeWithoutAnotherFileSaysTheRefusalAgainAndKeepsIt() async throws {
        let supervisor = makeSupervisor()
        let problem = WindowsMediaProblem.missingSetupFile("efi/microsoft/boot/efisys_noprompt.bin")
        await store.refuseMedia(problem)
        _ = try? await createWindows(in: supervisor).value
        let refusal = ServiceError.installationMediaRefused(
            creation: "win", file: "Win11_Arm64.iso", problem
        ).explanation

        await #expect(throws: ServiceFailure(explanation: refusal)) {
            try await supervisor.resumeCreation(named: "win")
        }

        let status = try #require(try await supervisor.creations().first)
        #expect(status.creation.failure == refusal)
        #expect(status.state == .interrupted(.failed(refusal)))
        #expect(refusal.actions.first == .openPage(.windowsArm64Download))
        #expect(!refusal.problem.description.contains("again") && refusal.kind == .wrongInput)
        #expect(launcher.launched.isEmpty)
    }

    @Test func aCopyThatFillsTheVolumeSaysSoAndResumesWithTheFile() async throws {
        let supervisor = makeSupervisor()
        await store.fillOnReceive("Macintosh HD")

        await #expect(
            throws: ServiceError.volumeFilled(volume: "Macintosh HD", purpose: .creation, creation: "win", file: .iso)
        ) { try await createWindows(in: supervisor).value }
        let explanation = ServiceError.volumeFilled(
            volume: "Macintosh HD", purpose: .creation, creation: "win", file: .iso
        ).explanation
        #expect(explanation.actions == [.resumeCreation(name: "win", file: .iso)])
        #expect(explanation.problem == "Macintosh HD filled up while OSMates copied the installation file.")
    }

    // A download or an unpack that fills the volume keeps the creation, which resumes with no file to hand over.
    @Test func aDownloadThatFillsTheVolumeSaysSoAndResumes() async throws {
        let supervisor = makeSupervisor()
        await images.setFailure(VolumeFilled(volume: "Data"))

        let expected = ServiceError.volumeFilled(volume: "Data", purpose: .creation, creation: "dev", file: nil)
        await #expect(throws: expected) {
            try await supervisor.createMachine(
                MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        }
        #expect(expected.explanation.actions == [.resumeCreation(name: "dev", file: nil)])
        #expect(expected.explanation.problem == "Data filled up while OSMates downloaded the image.")
        let creation = try #require(try await supervisor.creations().first)
        #expect(creation.creation.failure?.code == "volumeFilled")
        #expect(launcher.launched.isEmpty)
    }

    @Test func anIPSWThisMacCannotRunWaitsForAnother() async throws {
        let restoreImages = FakeRestoreImageCatalog()
        restoreImages.refuseFiles(as: .unsupported(build: "26A428"))
        let library = MachineLibrary.fake(store: store, restoreImages: restoreImages, secrets: secrets)
        let supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes, processIdentifier: 100, version: "1.0")
        var request = Self.macOSRequest
        request.installationFileName = "UniversalMac.ipsw"
        let file = try FakeHandedFiles.make(Data("IPSW".utf8), named: "UniversalMac.ipsw")

        await #expect(
            throws: ServiceError.restoreImageRefused(
                creation: "mac", file: "UniversalMac.ipsw", .unsupported(build: "26A428"))
        ) { try await supervisor.createMachine(request, media: file) }

        let refused = try #require(try await supervisor.creations().first?.creation)
        #expect(refused.needsInstallationFile && refused.failure?.code == "restoreImageRefused")
        #expect(refused.failure?.actions == [.resumeCreation(name: "mac", file: .ipsw)])
        let refusal = try #require(refused.failure)
        await #expect(throws: ServiceFailure(explanation: refusal)) {
            try await supervisor.resumeCreation(named: "mac")
        }
        #expect(try await supervisor.creations().first?.creation.failure == refusal)
        #expect(launcher.launched.isEmpty)
    }

    // An IPSW's CPU minimum is known after the copy: the request is refused, not the file, and the copy stays.
    @Test func aRequestRefusedAfterTheCopyKeepsTheFile() async throws {
        let restoreImages = FakeRestoreImageCatalog()
        var demanding = FakeRestoreImageCatalog.latest
        demanding.minimumCPUCount = 8
        restoreImages.setFile(demanding)
        let library = MachineLibrary.fake(store: store, restoreImages: restoreImages, secrets: secrets)
        let supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes, processIdentifier: 100, version: "1.0")
        var request = Self.macOSRequest
        request.installationFileName = "UniversalMac.ipsw"
        let file = try FakeHandedFiles.make(Data("IPSW".utf8), named: "UniversalMac.ipsw")

        await #expect(
            throws: ServiceError.machineRequestRefused(MachineRequestProblem(.cpuCount, .tooFewCPUs(minimum: 8)))
        ) { try await supervisor.createMachine(request, media: file) }

        let refused = try #require(try await supervisor.creations().first?.creation)
        #expect(refused.mediaStaged)
        #expect(refused.failure?.code == "machineRequestRefused" && refused.failure?.kind == .wrongInput)
        #expect(refused.fileRefusal == nil)
        #expect(await store.discardedInstallationFiles.isEmpty)
        #expect(launcher.launched.isEmpty)
    }
}
