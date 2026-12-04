import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesPlatform

// The one way to a disc's image: a chosen link or alias is refused, the worker opens without following any, and
// Virtualization.framework gets a clone of the file it checked (ADR-0152).
@Suite(.timeLimit(.minutes(1))) final class HostDiscImagesTests {
    let folder: URL
    let images = HostDiscImages()

    init() throws {
        // The real path: /var, where the temporary folder is, is a link.
        let temporary = FileManager.default.temporaryDirectory.appending(path: "osmates-discs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let real = try #require(realpath(temporary.path, nil))
        defer { free(real) }
        folder = URL(filePath: String(cString: real), directoryHint: .isDirectory)
    }

    deinit {
        try? FileManager.default.removeItem(at: folder)
    }

    @discardableResult
    func image(_ name: String, bytes: Int = 4096, fill: UInt8 = 1) throws -> URL {
        let url = folder.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: fill, count: bytes).write(to: url)
        return url
    }

    func refusal(of body: () throws -> Void) -> DiscRefusal? {
        do {
            try body()
            return nil
        } catch let error as DiscRefusal {
            return error
        } catch ServiceError.discUnavailable(_, let reason) {
            return reason
        } catch {
            Issue.record("\(error)")
            return nil
        }
    }

    // MARK: - The person's choice

    // macOS answers the worker EPERM for a folder its privacy settings keep from it, such as a drive the person did not
    // allow, and the refusal says where to allow it; a file's own permissions are EACCES.
    @Test func namesTheSettingThatKeepsTheWorkerFromAFolder() {
        let disc = URL(filePath: "/Volumes/Samsung T7/ubuntu.iso")
        #expect(HostDiscImages.refusal(EPERM, disc) == .notAllowed(folder: "Samsung T7"))
        #expect(
            DiscRefusal.notAllowed(folder: "Samsung T7").sentence(name: "ubuntu.iso")
                == "macOS keeps OSMates from reading Samsung T7: allow OSMates in System Settings > Privacy & "
                + "Security > Files & Folders, then try again.")
        #expect(HostDiscImages.refusal(EACCES, disc) == .unreadable("Permission denied"))
        #expect(
            HostDiscImages.refusal(EPERM, disc, byWorker: false) == .unreadable("Operation not permitted"),
            "the client's own refusal is not the worker's setting")
    }

    @Test func refusesALinkAsTheChosenFile() throws {
        let file = try image("x.iso")
        let link = folder.appending(path: "link.iso")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(refusal { _ = try HostDiscImages.chosen(link) } == .link)
        #expect(try HostDiscImages.chosen(file) == file)
    }

    @Test func refusesAFinderAlias() throws {
        let file = try image("x.iso")
        let alias = folder.appending(path: "x alias.iso")
        try URL.writeBookmarkData(try file.bookmarkData(options: .suitableForBookmarkFile), to: alias)
        #expect(refusal { _ = try HostDiscImages.chosen(alias) } == .link)
    }

    @Test func resolvesALinkOnTheWayOfTheChoice() throws {
        let file = try image("real/x.iso")
        let way = folder.appending(path: "way")
        try FileManager.default.createSymbolicLink(at: way, withDestinationURL: file.deletingLastPathComponent())
        #expect(try HostDiscImages.chosen(way.appending(path: "x.iso")) == file)
    }

    // Only the folder is resolved: a link put in the file's place after the choice fails the worker's open.
    @Test func keepsTheChosenNameForTheWorkersOpen() throws {
        let file = try image("x.iso")
        let chosen = try HostDiscImages.chosen(file)
        #expect(chosen == file)
        let elsewhere = try image("secret/notes.iso")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
        #expect(refusal { _ = try images.open(chosen, outside: []) } == .link)
    }

    @Test func refusesADirectoryAndAFileOfNoDiscsSize() throws {
        #expect(refusal { _ = try HostDiscImages.chosen(folder) } == .notRegular)
        #expect(refusal { _ = try HostDiscImages.chosen(try image("small.iso", bytes: 1000)) } == .tooSmall)
        #expect(refusal { _ = try HostDiscImages.chosen(folder.appending(path: "gone.iso")) } == .missing)
    }

    // MARK: - The worker's open

    @Test func opensARegularFileOfADiscsSize() throws {
        let file = try image("x.iso", bytes: 6144)
        let opened = try images.open(file, outside: [])
        #expect(opened.size == 6144 && opened.path == file && opened.name == "x.iso")
        #expect(fcntl(opened.descriptor, F_GETFD) != -1)
    }

    @Test func refusesALinkOnTheWayWhenOpening() throws {
        let file = try image("real/x.iso")
        let way = folder.appending(path: "way")
        try FileManager.default.createSymbolicLink(at: way, withDestinationURL: file.deletingLastPathComponent())
        #expect(refusal { _ = try images.open(way.appending(path: "x.iso"), outside: []) } == .link)
        let link = folder.appending(path: "link.iso")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        #expect(refusal { _ = try images.open(link, outside: []) } == .link)
    }

    @Test func refusesAFIFOWithoutBlocking() throws {
        let fifo = folder.appending(path: "pipe.iso")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        let started = ContinuousClock.now
        #expect(refusal { _ = try images.open(fifo, outside: []) } == .notRegular)
        #expect(ContinuousClock.now - started < .seconds(5), "it waited for no writer")
    }

    @Test func refusesADirectory() throws {
        #expect(refusal { _ = try images.open(folder, outside: []) } == .notRegular)
    }

    @Test func refusesARealPathInsideAProtectedFolder() throws {
        let file = try image("Machines/x.osmate/disk.img")
        let protected = folder.appending(path: "Machines", directoryHint: .isDirectory)
        // The protected folder by its firmlinked path, the file by its path on its volume.
        #expect(protected.path.hasPrefix("/private/"))
        #expect(refusal { _ = try images.open(file, outside: [protected]) } == .protected)
        _ = try images.open(file, outside: [folder.appending(path: "Images", directoryHint: .isDirectory)])
    }

    @Test func refusesLessThanASector() throws {
        #expect(refusal { _ = try images.open(try image("x.iso", bytes: 2047), outside: []) } == .tooSmall)
    }

    @Test func refusesASizeNotAMultipleOf512() throws {
        #expect(
            refusal { _ = try images.open(try image("x.iso", bytes: 2048 + 100), outside: []) } == .notSectorMultiple)
    }

    @Test func aSwappedLinkIsUnavailableAtTheNextOpen() throws {
        let file = try image("x.iso")
        _ = try images.open(file, outside: [])
        let elsewhere = try image("secret/notes.iso")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
        #expect(refusal { _ = try images.open(file, outside: []) } == .link)
    }

    // MARK: - Virtualization.framework's clone

    @Test func clonesTheCheckedFileNotWhatThePathNamesNow() throws {
        let file = try image("x.iso", fill: 0xA1)
        let opened = try images.open(file, outside: [])
        try FileManager.default.removeItem(at: file)
        try Data(repeating: 0xB2, count: 4096).write(to: file)
        let clone = try images.clone(opened, into: folder.appending(path: "bundle/discs", directoryHint: .isDirectory))
        #expect(clone.deletingLastPathComponent().lastPathComponent == "discs")
        #expect(try Data(contentsOf: clone) == Data(repeating: 0xA1, count: 4096))
    }

    @Test func mapsEXDEVAndENOTSUPToOtherVolume() throws {
        let opened = try images.open(try image("x.iso"), outside: [])
        for error in [EXDEV, ENOTSUP] {
            let failing = HostDiscImages { _, _, _ in
                errno = error
                return -1
            }
            #expect(refusal { _ = try failing.clone(opened, into: folder.appending(path: "discs")) } == .otherVolume)
        }
        let denied = HostDiscImages { _, _, _ in
            errno = EACCES
            return -1
        }
        #expect(refusal { _ = try denied.clone(opened, into: folder.appending(path: "discs")) } != .otherVolume)
    }

    // MARK: - A start's discs (ADR-0152 decision 1)

    // An installation's discs are inside the library, which the person's never may be: a start opens OSMates' own by
    // their exact paths through the same checks.
    @Test func aStartOpensOSMatesOwnDiscsInsideTheLibrary() async throws {
        let library = folder.appending(path: "Machines", directoryHint: .isDirectory)
        let answer = try image("Machines/.x.creating/unattend.iso")
        let media = try image("Machines/.x.creating/install.iso")
        let notes = try image("Machines/.x.creating/notes.iso")
        let tools = folder.appending(path: "Machines/.x.creating/agent.iso")
        try FileManager.default.createSymbolicLink(at: tools, withDestinationURL: answer)
        var spec = VirtualMachineSpec(
            name: "win", cpuCount: 1, memorySize: 512 << 20,
            boot: .firmware(
                FirmwareBoot(
                    code: URL(filePath: "/firmware/code.fd"), variables: URL(filePath: "/machine/nvram.bin"),
                    processor: .standard)),
            network: .nat(macAddress: .randomLocallyAdministered()), guestSystem: .windows)
        spec.discDrives = [
            DiscDrive(disc: answer, isRequired: true), DiscDrive(disc: media, isRequired: true), DiscDrive(disc: notes),
        ]
        let assignment = MachineAssignment(spec: spec, protectedFolders: [library], ownDiscs: [answer, media, notes])
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let engine = FakeEngine()
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)], guestAgents: .success(FakeGuestAgent.packages), discImages: images)
        let run = Task { await runner.run(assignment) }
        // Up to 45 seconds, so that a loaded host passes too; the suite's limit ends a wait for what never comes.
        let started = ContinuousClock.now
        while coordinator.reportedStates.last != .running, ContinuousClock.now - started < .seconds(45) {
            try await Task.sleep(for: .milliseconds(10))
        }
        let machine = try #require(engine.machines.first)

        #expect(machine.startDiscs.discs.map { $0?.path } == [answer, media, nil])
        #expect(
            coordinator.events.contains(
                .discUnavailable(drive: 3, name: "notes.iso", reason: DiscRefusal.protected.description)),
            "a person's drive keeps the library out, whatever it is named")

        spec.discDrives = [DiscDrive(disc: tools, isRequired: true)]
        let linked = MachineAssignment(spec: spec, protectedFolders: [library], ownDiscs: [tools])
        let refused = VirtualMachineRunner(
            id: spec.id, worker: 78, coordinator: FakeWorkerCoordinator(assignment: linked), engine: engine,
            hostNetwork: FakeHostNetwork(), retryDelays: [.milliseconds(1)],
            guestAgents: .success(FakeGuestAgent.packages), discImages: images)
        await refused.run(linked)
        #expect(engine.machines.count == 1, "an own disc that became a link fails the start")
        machine.finish(with: .stopped)
        await run.value
    }
}
