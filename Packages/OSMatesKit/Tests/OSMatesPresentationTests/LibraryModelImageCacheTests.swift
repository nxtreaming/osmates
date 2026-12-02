import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// Settings > Storage > Downloaded Images moves the cache as a job osmatesd runs, and follows one started elsewhere
// (ADR-0068).
extension LibraryModelTests {
    struct ImageCacheWorld {
        let root: URL
        let files: FakeImageCacheFiles
        let supervisor: VirtualMachineSupervisor
        let jobs: JobQueue
        let drive: URL
    }

    func imageCacheWorld() -> ImageCacheWorld {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-model-cache-\(UUID().uuidString)", directoryHint: .isDirectory)
        let volumes = FakeHostVolumes(startup: root.appending(path: "startup", directoryHint: .isDirectory))
        let drive = HostVolume(
            url: root.appending(path: "Volumes/Samsung T7", directoryHint: .isDirectory), id: "T7", name: "Samsung T7",
            isInternal: false, isEjectable: true)
        volumes.add(drive)
        let files = FakeImageCacheFiles(volumes: volumes)
        let defaultFolder = root.appending(path: "startup/Caches/OSMates/Images", directoryHint: .isDirectory)
        files.put(["macos-25A354": 18 << 30], in: defaultFolder)
        let location = ImageCacheLocation(
            defaultFolder: defaultFolder, settings: FakeLibrarySettings(), volumes: volumes, files: files)
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(imageCache: location),
            hostNetwork: FakeHostNetwork(), processes: processes, processIdentifier: 1, version: "1",
            startedAt: Date(timeIntervalSince1970: 1000), timing: Self.timing)
        let jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
        return ImageCacheWorld(
            root: root, files: files, supervisor: supervisor, jobs: jobs,
            drive: drive.url.appending(path: "OSMates Images", directoryHint: .isDirectory))
    }

    func model(in world: ImageCacheWorld) -> LibraryModel {
        let model = LibraryModel(
            service: ForwardingService(world.supervisor), jobs: world.jobs, reconnections: reconnections,
            ssh: ssh.setup(), timing: Self.modelTiming, activation: activation.activation)
        model.isShown = true
        return model
    }

    @Test func movesTheImageCacheThroughOsmatesd() async throws {
        let world = imageCacheWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let model = model(in: world)
        let running = try await run(model)
        #expect(model.imageCache?.isDefault == true)

        await model.moveImageCache(to: world.drive)

        try await eventually(timeout: .seconds(3)) {
            model.imageCache?.isDefault == false && model.imageCacheMove == nil
        }
        #expect(model.imageCache?.folder == world.drive.standardizedFileURL.path)
        #expect(model.imageCacheFailure == nil)
        running.cancel()
    }

    @Test func followsAMoveStartedElsewhereAndSaysWhyOneFailed() async throws {
        let world = imageCacheWorld()
        defer { try? FileManager.default.removeItem(at: world.root) }
        let model = model(in: world)
        let running = try await run(model)
        world.files.holdCopies()
        let job = try await world.jobs.startJob(
            .moveImageCache(ImageCacheMoveRequest(folder: world.drive.standardizedFileURL.path)))
        try await eventually(timeout: .seconds(3)) { world.files.isCopying }

        await model.refreshStatus()

        #expect(model.imageCacheMove?.job == job.id)
        await model.cancelImageCacheMove()
        world.files.releaseCopies()
        try await eventually(timeout: .seconds(3)) { model.imageCacheMove == nil }
        #expect(model.imageCache?.unfinishedMove == world.drive.standardizedFileURL.path)
        #expect(model.imageCacheFailure == nil, "a move started elsewhere reports nothing here")

        world.files.put([:], in: world.drive, holdsOtherFiles: true)
        await model.moveImageCache(to: world.drive)
        try await eventually(timeout: .seconds(3)) { model.imageCacheFailure != nil }
        running.cancel()
    }
}
