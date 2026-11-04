import Darwin
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesPlatform
import OSMatesTesting
import Testing

// `vm disc insert` and `eject` at the command's boundary: the drive and --force go to osmatesd as given, the image by
// the real path of its folder against the command's folder, a file that is no disc's image is refused before anything
// is sent, and a disc the guest keeps exits 75 with the forced command (ADR-0152).
@Suite(.timeLimit(.minutes(1))) final class DiscCommandLineTests {
    let folder: URL
    let control = FakeMachineControl(display: DisplaySpec(width: 1280, height: 800))
    let supervisor: VirtualMachineSupervisor
    let service: TracedService

    init() throws {
        // The real path: /var, where the temporary folder is, is a link.
        let temporary = FileManager.default.temporaryDirectory.appending(path: "osmates-disc-cli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let real = try #require(realpath(temporary.path, nil))
        defer { free(real) }
        folder = URL(filePath: String(cString: real), directoryHint: .isDirectory)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        service = TracedService(supervisor)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    var commandLine: DiscCommandLine {
        DiscCommandLine(service: service, folder: folder, choose: HostDiscImages.chosen)
    }

    @discardableResult
    func image(_ name: String, bytes: Int = 4096) throws -> URL {
        let url = folder.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 1, count: bytes).write(to: url)
        return url
    }

    // A spec file's machine with two drives that osmatesd runs in worker 7, whose changes `control` takes.
    func running() async throws {
        var spec = VirtualMachineSpec(
            name: "dev", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/guest/Image"), commandLine: "")))
        spec.discDrives = [DiscDrive(), DiscDrive()]
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 7, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)
    }

    @Test func sendsTheDriveForceAndRealPath() async throws {
        try await running()
        let file = try image("real/x.iso")
        try FileManager.default.createSymbolicLink(
            at: folder.appending(path: "way"), withDestinationURL: file.deletingLastPathComponent())

        let inserted = try await commandLine.insert("way/../way/x.iso", into: "dev", drive: 2, force: true)
        let ejected = try await commandLine.eject(from: "dev", drive: 2, force: true)

        #expect(
            control.appliedChanges == [
                .disc(.insert(file, drive: 2, force: true)), .disc(.eject(drive: 2, force: true)),
            ])
        #expect(inserted == "x.iso is in disc drive 2 of dev.")
        #expect(ejected == "Disc drive 2 of dev is empty.")
    }

    @Test func anAbsoluteImageAndTheDefaultsOfAShutDownMachine() async throws {
        let machine = try await supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30))
        let file = try image("x.iso")
        let elsewhere = DiscCommandLine(
            service: service, folder: URL(filePath: "/", directoryHint: .isDirectory), choose: HostDiscImages.chosen)

        #expect(
            try await elsewhere.insert(file.path(percentEncoded: false), into: "dev", drive: 1, force: false)
                == "x.iso is in disc drive 1 of dev from its next start.")
        #expect(try await supervisor.info(of: machine.name, includingSpace: false).configuration?.disc == file)
    }

    @Test(arguments: ["link", "folder", "small", "gone"])
    func refusesAFileThatIsNoDiscBeforeSending(_ kind: String) async throws {
        try await running()
        let file = try image("x.iso")
        let named: String
        let refusal: DiscRefusal
        switch kind {
        case "link":
            try FileManager.default.createSymbolicLink(
                at: folder.appending(path: "link.iso"), withDestinationURL: file)
            (named, refusal) = ("link.iso", .link)
        case "folder":
            try FileManager.default.createDirectory(
                at: folder.appending(path: "folder.iso"), withIntermediateDirectories: true)
            (named, refusal) = ("folder.iso", .notRegular)
        case "small":
            try image("small.iso", bytes: 1000)
            (named, refusal) = ("small.iso", .tooSmall)
        default:
            (named, refusal) = ("gone.iso", .missing)
        }
        let before = service.calls

        await #expect(throws: ServiceError.discUnavailable(disc: named, reason: refusal)) {
            _ = try await self.commandLine.insert(named, into: "dev", drive: 1, force: false)
        }
        #expect(service.calls == before, "nothing reached osmatesd")
        #expect(control.requestedChanges.isEmpty)
    }

    @Test func aDiscTheGuestKeepsExitsSeventyFiveWithTheForcedCommand() async throws {
        try await running()
        control.settingRefusal = .discHeldByGuest(
            machine: "dev", disc: "x.iso", system: .linux, change: .eject(drive: 2, force: false))

        do {
            _ = try await commandLine.eject(from: "dev", drive: 2, force: false)
            Issue.record("the eject went through")
        } catch {
            let failure = CommandLineFailure.explained(Explanation(error))
            #expect(failure.status == 75)
            #expect(
                CommandLineRecovery.actionLines(for: failure.explanation).last
                    == "To eject the disc from dev anyway: osmates vm disc eject dev --drive 2 --force")
        }
        #expect(control.requestedChanges == [.disc(.eject(drive: 2, force: false))])
    }
}
