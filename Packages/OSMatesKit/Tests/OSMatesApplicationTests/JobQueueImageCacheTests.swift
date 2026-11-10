import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// The image cache moves as a job of the person's, which no creation or download overlaps (ADR-0068).
@Suite(.timeLimit(.minutes(1))) final class JobQueueImageCacheTests {
    let root: URL
    let volumes: FakeHostVolumes
    let files: FakeImageCacheFiles
    let settings = FakeLibrarySettings()
    let images = FakeImageProvider()
    let defaultFolder: URL
    let drive: HostVolume
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue

    init() {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-image-cache-jobs-\(UUID().uuidString)", directoryHint: .isDirectory)
        volumes = FakeHostVolumes(startup: root.appending(path: "startup", directoryHint: .isDirectory))
        drive = HostVolume(
            url: root.appending(path: "Volumes/Samsung T7", directoryHint: .isDirectory),
            id: "7A1B2C3D-0000-4000-8000-0000000000E7", name: "Samsung T7", isInternal: false, isEjectable: true)
        volumes.add(drive)
        files = FakeImageCacheFiles(volumes: volumes)
        defaultFolder = root.appending(path: "startup/Library/Caches/OSMates/Images", directoryHint: .isDirectory)
        files.put(["macos-25A354": 18 << 30], in: defaultFolder)
        let location = ImageCacheLocation(
            defaultFolder: defaultFolder, settings: settings, volumes: volumes, files: files)
        library = .fake(images: images, imageCache: location)
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
        jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem(),
            progressInterval: .milliseconds(10))
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    var folder: String { drive.url.appending(path: "OSMates Images").standardizedFileURL.path }
    let linux = MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)

    func finished(_ job: JobStatus) async throws -> JobStatus {
        try await jobs.job(job.id, waiting: .seconds(10))
    }

    func until(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<500 where !(try await condition()) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    @Test func movesTheImageCacheAsAJobTheStatusNames() async throws {
        let job = try await jobs.startJob(.moveImageCache(ImageCacheMoveRequest(folder: folder)))

        let status = try await finished(job)

        #expect(status.state == .succeeded && status.kind == .moveImageCache && status.machine.isEmpty)
        guard case .imageCacheMoved(let result) = status.result else {
            Issue.record("expected the move's result")
            return
        }
        #expect(result.status.folder == folder && result.copiedBytes == 18 << 30)
        let (holds, held) = (await images.moveHolds, await images.isHeldForMove)
        #expect(holds == 1 && !held)
        #expect(try await supervisor.status().imageCache?.folder == folder)
    }

    @Test func refusesAMoveWhileAMachineIsBeingCreated() async throws {
        await images.holdRequests()
        let creation = try await jobs.startJob(.createMachine(linux))
        try await until { try await !supervisor.creations().isEmpty }

        let move = try await finished(
            try await jobs.startJob(.moveImageCache(ImageCacheMoveRequest(folder: folder))))

        #expect(move.state == .failed)
        #expect(move.failure?.description == ServiceError.imageCacheRefused(.creating(machine: "dev")).description)
        #expect(settings.imageCacheWrites == 0)
        await images.release()
        #expect(try await finished(creation).state == .succeeded)
    }

    @Test func refusesACreationWhileTheCacheMoves() async throws {
        files.holdCopies()
        let move = try await jobs.startJob(.moveImageCache(ImageCacheMoveRequest(folder: folder)))
        try await until { files.isCopying }
        #expect(try await supervisor.status().imageCache?.movingJob == move.id)

        let creation = try await finished(try await jobs.startJob(.createMachine(linux)))

        #expect(creation.state == .failed)
        #expect(creation.failure?.description == ServiceError.imageCacheRefused(.moving).description)
        #expect(try await supervisor.creations().isEmpty, "nothing of it is recorded")
        files.releaseCopies()
        #expect(try await finished(move).state == .succeeded)
        #expect(try await finished(try await jobs.startJob(.createMachine(linux))).state == .succeeded)
    }

    @Test func refusesAMoveWhileAnImageDownloads() async throws {
        await images.setBusy(true)

        let move = try await finished(try await jobs.startJob(.moveImageCache(ImageCacheMoveRequest(folder: folder))))

        #expect(move.failure?.description == ServiceError.imageCacheRefused(.downloading).description)
        #expect(settings.imageCacheWrites == 0)
    }

    @Test func aCancelledMoveLeavesTheCacheWhereItWas() async throws {
        files.holdCopies()
        let move = try await jobs.startJob(.moveImageCache(ImageCacheMoveRequest(folder: folder)))
        try await until { files.isCopying }

        try await jobs.cancelJob(move.id)
        files.releaseCopies()

        #expect(try await finished(move).state == .cancelled)
        let cache = try #require(try await supervisor.status().imageCache)
        #expect(cache.isDefault && cache.unfinishedMove == folder && cache.movingJob == nil)
        #expect(!(await images.isHeldForMove))
    }

    @Test func noShareMayHoldTheCachesFolder() async throws {
        _ = try await finished(try await jobs.startJob(.moveImageCache(ImageCacheMoveRequest(folder: folder))))

        #expect(throws: ServiceError.self) {
            try self.library.checkShares([SharedFolder(name: "drive", folder: self.drive.url)])
        }
        #expect(library.protectedFolders.contains { $0.standardizedFileURL.path == folder })
    }
}

// An agent never learns where the person keeps the image cache (ADR-0068).
extension AgentGateTests {
    @Test func anAgentLearnsNoImageCacheFolder() async throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-agent-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let volumes = FakeHostVolumes(startup: root)
        let world = AgentWorld(
            imageCache: ImageCacheLocation(
                defaultFolder: root.appending(path: "Images", directoryHint: .isDirectory),
                settings: FakeLibrarySettings(), volumes: volumes, files: FakeImageCacheFiles(volumes: volumes)))
        let gate = world.gate(try await world.session())

        #expect(try await gate.status().imageCache == nil)
        #expect(try await world.supervisor.status().imageCache != nil, "the person's has it")
    }
}
