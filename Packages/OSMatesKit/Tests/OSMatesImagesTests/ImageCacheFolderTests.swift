import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import Synchronization
import Testing

@testable import OSMatesImages

// The cache in the folder it is given, found again only while nothing uses it, and held while a move takes its images
// (ADR-0068). In the serialized suite of the stub server.
extension ImageDownloadTests {
    var restoreImage: RestoreImage {
        RestoreImage(
            url: URL(string: "https://images.test/restore.ipsw")!, build: "25A354", version: "27.0",
            minimumCPUCount: 4, minimumMemorySize: 8 << 30)
    }

    func movableCache(_ folder: FolderChoice) -> ImageCache {
        ImageCache(folder: { folder.url }, configuration: configuration, unpacker: .inThisProcess)
    }

    func folder(_ name: String) -> URL {
        root.appending(path: name, directoryHint: .isDirectory)
    }

    @Test func downloadsARestoreImageIntoTheFolderItIsGiven() async throws {
        ImageServer.reset(files: ["/restore.ipsw": disk])
        let place = FolderChoice(folder("Images"))
        let cache = movableCache(place)
        place.url = folder("Drive Images")

        let file = try await cache.restoreImage(restoreImage) { _ in }

        #expect(file.path == folder("Drive Images").appending(path: "macos-25A354/restore.ipsw").path)
        #expect(try Data(contentsOf: file) == disk)
        #expect(await cache.isCached(restoreImage))
    }

    @Test func aPartialRestoreImageMovedToAnotherFolderResumesWithARange() async throws {
        ImageServer.reset(files: ["/restore.ipsw": disk])
        let drive = folder("Drive Images")
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        try disk.prefix(3 << 20).write(to: drive.appending(path: "macos-25A354.download"))
        let cache = movableCache(FolderChoice(drive))

        #expect(await cache.downloadedPart(of: restoreImage) == 3 << 20)
        let file = try await cache.restoreImage(restoreImage) { _ in }

        #expect(ImageServer.ranges(for: "/restore.ipsw") == ["bytes=\(3 << 20)-"])
        #expect(try Data(contentsOf: file) == disk)
    }

    @Test func sharesOneRestoreImageDownloadBetweenCreationsOfABuild() async throws {
        ImageServer.reset(files: ["/restore.ipsw": disk])
        let cache = movableCache(FolderChoice(folder("Drive Images")))
        let image = restoreImage

        async let first = cache.restoreImage(image) { _ in }
        async let second = cache.restoreImage(image) { _ in }
        let (a, b) = try await (first, second)

        #expect(a == b && ImageServer.requests(for: "/restore.ipsw") == 1)
    }

    // A download that runs keeps its folder, and holds the cache against a move. Its partial file is made before its
    // request goes out: the test waits for the bytes, so that no request of its own reaches the next test's server.
    @Test func findsItsFolderAgainOnlyWhileNothingUsesIt() async throws {
        ImageServer.reset(files: ["/restore.ipsw": disk])
        ImageServer.stall("/restore.ipsw", after: 1 << 20)
        let place = FolderChoice(folder("Images"))
        let cache = movableCache(place)
        let image = restoreImage
        let download = Task { try await cache.restoreImage(image) { _ in } }
        let partial = folder("Images").appending(path: "macos-25A354.download")
        try await eventually { Self.size(of: partial) == 1 << 20 }

        place.url = folder("Drive Images")
        #expect(!(await cache.isCached(image)))
        #expect(cache.directory.path == folder("Images").path, "a use that runs keeps the folder")
        await #expect(throws: ServiceError.imageCacheRefused(.downloading)) { try await cache.beginMove() }

        download.cancel()
        await #expect(throws: CancellationError.self) { try await download.value }
        try await eventually {
            _ = await cache.isCached(image)
            return cache.directory.path == folder("Drive Images").path
        }
        #expect(cache.directory.path == folder("Drive Images").path)
    }

    @Test func refusesEveryUseWhileAMoveHoldsIt() async throws {
        ImageServer.reset(files: ["/restore.ipsw": disk])
        let cache = movableCache(FolderChoice(folder("Images")))
        let image = restoreImage

        try await cache.beginMove()

        await #expect(throws: ServiceError.imageCacheRefused(.moving)) {
            _ = try await cache.restoreImage(image) { _ in }
        }
        await #expect(throws: ServiceError.imageCacheRefused(.moving)) { _ = try await cache.firmware(.edk2) }
        #expect(ImageServer.requests(for: "/restore.ipsw") == 0)

        await cache.endMove()

        _ = try await cache.restoreImage(image) { _ in }
        #expect(ImageServer.requests(for: "/restore.ipsw") == 1)
    }
}

// Where a test's cache is, which the test changes as the person's choice would.
final class FolderChoice: Sendable {
    private let state: Mutex<URL>

    init(_ url: URL) {
        state = Mutex(url)
    }

    var url: URL {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }
}
