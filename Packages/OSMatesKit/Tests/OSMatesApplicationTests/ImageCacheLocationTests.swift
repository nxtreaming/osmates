import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// The image cache in a folder the person chose: found again on its own volume, the default folder while it's away,
// and moved by copies that commit once all are whole (ADR-0068).
@Suite(.timeLimit(.minutes(1))) final class ImageCacheLocationTests {
    let root: URL
    let volumes: FakeHostVolumes
    let files: FakeImageCacheFiles
    let settings = FakeLibrarySettings()
    let defaultFolder: URL
    let drive: HostVolume
    let location: ImageCacheLocation

    init() {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-image-cache-location-\(UUID().uuidString)", directoryHint: .isDirectory)
        volumes = FakeHostVolumes(startup: root.appending(path: "startup", directoryHint: .isDirectory))
        drive = HostVolume(
            url: root.appending(path: "Volumes/Samsung T7", directoryHint: .isDirectory),
            id: "7A1B2C3D-0000-4000-8000-0000000000E7", name: "Samsung T7", isInternal: false, isEjectable: true)
        volumes.add(drive)
        files = FakeImageCacheFiles(volumes: volumes)
        defaultFolder = root.appending(
            path: "startup/Users/me/Library/Caches/OSMates/Images", directoryHint: .isDirectory)
        location = ImageCacheLocation(
            defaultFolder: defaultFolder, settings: settings, volumes: volumes, files: files)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    var onTheDrive: URL { drive.url.appending(path: "OSMates Images", directoryHint: .isDirectory) }

    func path(_ url: URL) -> String {
        let path = url.standardizedFileURL.path(percentEncoded: false)
        return path.hasSuffix("/") ? String(path.dropLast()) : path
    }

    @discardableResult
    func move(to folder: URL?, shares: [(folder: URL, machine: String)] = [], forbidden: [URL] = []) async throws
        -> ImageCacheMoveResult
    {
        try await location.move(to: folder.map(path), forbidden: forbidden, shares: shares) { _ in }
    }

    @Test func usesTheDefaultFolderUntilOneIsChosen() {
        #expect(path(location.folder()) == path(defaultFolder))
        let status = location.status()
        #expect(status.isDefault && status.folder == path(defaultFolder) && status.downloadsTo == status.folder)
        #expect(status.volume == "Macintosh HD" && status.absence == nil && status.unfinishedMove == nil)
    }

    @Test func movesTheImagesToAFolderOnADrive() async throws {
        files.put(["macos-25A354": 18 << 30, "sha512-ab": 3 << 30], in: defaultFolder)
        let reports = Mutex<[MoveProgress]>([])

        let result = try await location.move(to: path(onTheDrive), forbidden: [], shares: []) { report in
            reports.withLock { $0.append(report) }
        }

        #expect(result.copiedBytes == 21 << 30 && result.items == 2 && result.leftOn == nil)
        #expect(result.status.folder == path(onTheDrive) && !result.status.isDefault)
        #expect(result.status.volume == "Samsung T7" && result.status.size == 21 << 30)
        #expect(path(location.folder()) == path(onTheDrive))
        #expect(files.folder(onTheDrive).items.keys.sorted() == ["macos-25A354", "sha512-ab"])
        #expect(files.folder(defaultFolder).items.isEmpty, "the images left once every copy was whole")
        #expect(settings.imageCache.move == nil && settings.imageCache.folder?.volumeID == drive.id)
        #expect(reports.withLock { $0.last?.fraction } == 1)
    }

    @Test func aMoveWithinOneVolumeRenames() async throws {
        files.put(["macos-25A354": 18 << 30], in: defaultFolder)
        let folder = root.appending(path: "startup/Users/me/Images", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)

        let result = try await move(to: folder)

        #expect(result.copiedBytes == 0 && files.copiedBytes == 0)
        #expect(files.folder(folder).items.keys.sorted() == ["macos-25A354"])
        #expect(result.status.volume == "Macintosh HD")
    }

    @Test func aCutMoveLeavesTheCacheWhereItWasAndTheNextGoesOnFromItsCopies() async throws {
        files.put(["a": 1 << 30, "b": 2 << 30, "c": 4 << 30], in: defaultFolder)
        files.cut(after: 1)

        await #expect(throws: CancellationError.self) { try await self.move(to: self.onTheDrive) }

        #expect(path(location.folder()) == path(defaultFolder))
        #expect(files.folder(defaultFolder).items.count == 3, "nothing left before every copy was whole")
        #expect(location.status().unfinishedMove == path(onTheDrive))
        #expect(location.status().isDefault)

        files.cut(after: nil)
        let result = try await move(to: onTheDrive)

        #expect(result.copiedBytes == 6 << 30, "what the cut move copied is not copied again")
        #expect(files.copiedBytes == 7 << 30)
        #expect(result.status.unfinishedMove == nil && path(location.folder()) == path(onTheDrive))
    }

    @Test func aMoveElsewhereDiscardsTheCopiesOfACutOne() async throws {
        files.put(["a": 1 << 30, "b": 2 << 30], in: defaultFolder)
        files.cut(after: 1)
        await #expect(throws: CancellationError.self) { try await self.move(to: self.onTheDrive) }
        files.cut(after: nil)
        let folder = root.appending(path: "startup/Users/me/Images", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: folder.deletingLastPathComponent(), withIntermediateDirectories: true)

        try await move(to: folder)

        #expect(files.folder(onTheDrive).copies.isEmpty)
        #expect(location.status().unfinishedMove == nil)
    }

    @Test func downloadsToTheDefaultFolderWhileTheDriveIsAway() async throws {
        files.put(["macos-25A354": 18 << 30], in: defaultFolder)
        try await move(to: onTheDrive)

        volumes.detach(drive.id)

        #expect(path(location.folder()) == path(defaultFolder))
        let away = location.status()
        #expect(away.absence == .notAttached && away.folder == path(onTheDrive) && away.volume == "Samsung T7")
        #expect(away.downloadsTo == path(defaultFolder) && !away.isDefault)
        #expect(away.summary.hasPrefix("Samsung T7 isn't attached."))

        volumes.attach(drive.id)

        #expect(path(location.folder()) == path(onTheDrive))
        #expect(location.status().absence == nil)
    }

    @Test func takesWhatWasDownloadedWhileTheDriveWasAwayAlongAtTheNextMove() async throws {
        files.put(["a": 1 << 30], in: defaultFolder)
        try await move(to: onTheDrive)
        volumes.detach(drive.id)
        files.put(["b": 2 << 30], in: defaultFolder)
        volumes.attach(drive.id)
        #expect(location.status().leftInDefault == 2 << 30)

        let result = try await move(to: onTheDrive)

        #expect(result.items == 1 && files.folder(onTheDrive).items.keys.sorted() == ["a", "b"])
        #expect(result.status.leftInDefault == nil)
    }

    @Test func goesBackToTheDefaultFolderWithoutTheDrive() async throws {
        files.put(["a": 1 << 30], in: defaultFolder)
        try await move(to: onTheDrive)
        volumes.detach(drive.id)

        let result = try await move(to: nil)

        #expect(result.leftOn == "Samsung T7" && result.items == 0 && result.status.isDefault)
        #expect(settings.imageCache.folder == nil)
        volumes.attach(drive.id)
        #expect(path(location.folder()) == path(defaultFolder))
    }

    @Test func findsTheFolderAgainWhereTheDriveIsMountedNow() async throws {
        files.put(["a": 1 << 30], in: defaultFolder)
        try await move(to: onTheDrive)
        let elsewhere = root.appending(path: "Volumes/Samsung T7 1", directoryHint: .isDirectory)

        volumes.remount(drive.id, at: elsewhere)

        let folder = elsewhere.appending(path: "OSMates Images", directoryHint: .isDirectory)
        #expect(path(location.folder()) == path(folder))
        #expect(settings.imageCache.folder?.path == path(folder))
        #expect(volumes.bookmarksMade == 2, "a stale bookmark is made again")
    }

    @Test func makesAFolderRemovedFromAnAttachedDriveAgain() async throws {
        try await move(to: onTheDrive)
        try FileManager.default.removeItem(at: onTheDrive)

        #expect(path(location.folder()) == path(onTheDrive))
        #expect(FileManager.default.fileExists(atPath: onTheDrive.path))
    }

    @Test func saysAFolderIsGoneWhenWhatHeldItIsGoneToo() async throws {
        let parent = drive.url.appending(path: "Caches", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let folder = parent.appending(path: "Images", directoryHint: .isDirectory)
        try await move(to: folder)
        try FileManager.default.removeItem(at: parent)

        #expect(path(location.folder()) == path(defaultFolder))
        #expect(location.status().absence == .missing)
    }

    @Test func finishesACommittedMoveAtItsNextUse() throws {
        files.put(["a": 1 << 30, "b": 2 << 30], in: defaultFolder)
        files.put([:], in: onTheDrive)
        files.putCopies(["a", "b"], in: onTheDrive)
        let chosen = ImageCacheFolder(
            path: path(onTheDrive), bookmark: try volumes.bookmark(of: onTheDrive), volumeID: drive.id,
            volumeName: drive.name, pathOnVolume: "/OSMates Images")
        settings.setImageCache(
            ImageCacheRecord(
                folder: chosen,
                move: ImageCacheRecord.Move(to: chosen, from: [path(defaultFolder)], committed: true)))

        #expect(path(location.folder()) == path(onTheDrive))
        #expect(files.folder(onTheDrive).items.keys.sorted() == ["a", "b"])
        #expect(files.folder(defaultFolder).items.isEmpty && settings.imageCache.move == nil)
    }

    @Test func refusesAFolderThatHoldsOtherFiles() async throws {
        files.put([:], in: onTheDrive, holdsOtherFiles: true)

        await #expect(throws: ServiceError.imageCacheRefused(.holdsOtherFiles(folder: path(onTheDrive)))) {
            try await self.move(to: self.onTheDrive)
        }
        #expect(settings.imageCacheWrites == 0)
    }

    @Test func refusesAFolderInICloudDrive() async throws {
        let documents = root.appending(path: "startup/Users/me/Documents", directoryHint: .isDirectory)
        files.put([:], in: documents, isInICloud: true)
        let folder = documents.appending(path: "Images", directoryHint: .isDirectory)

        await #expect(throws: ServiceError.imageCacheRefused(.inICloud(folder: path(folder)))) {
            try await self.move(to: folder)
        }
    }

    @Test func refusesAVolumeThatCantHoldTheCache() async throws {
        let stick = HostVolume(
            url: root.appending(path: "Volumes/USB Stick", directoryHint: .isDirectory), id: "STICK", name: "USB Stick",
            format: "exfat", isInternal: false, isRemovable: true)
        volumes.add(stick)

        await #expect(throws: ServiceError.imageCacheRefused(.volume(.notAPFS, volume: "USB Stick", format: "exfat"))) {
            try await self.move(to: stick.url.appending(path: "Images", directoryHint: .isDirectory))
        }
    }

    @Test func refusesOSMatesOwnFoldersAndSharedOnes() async throws {
        let library = drive.url.appending(path: MachineVolume.libraryFolderName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        await #expect(throws: ServiceError.imageCacheRefused(.osmatesFolder(folder: path(drive.url)))) {
            try await self.move(to: self.drive.url, forbidden: [library])
        }

        let shared = drive.url.appending(path: "Projects", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        let inside = shared.appending(path: "Images", directoryHint: .isDirectory)
        await #expect(throws: ServiceError.imageCacheRefused(.shared(folder: path(inside), machine: "dev"))) {
            try await self.move(to: inside, shares: [(folder: shared, machine: "dev")])
        }
        #expect(!FileManager.default.fileExists(atPath: inside.path), "no folder is made for a refused move")
    }

    @Test func refusesAMoveTheVolumeHasNoRoomFor() async throws {
        files.put(["macos-25A354": 18 << 30], in: defaultFolder)
        files.setRoom(1 << 30)

        await #expect(
            throws: ServiceError.insufficientSpace(
                needed: 18 << 30, available: 1 << 30, volume: "Samsung T7", purpose: .move)
        ) {
            try await self.move(to: self.onTheDrive)
        }
        #expect(settings.imageCache == ImageCacheRecord())
        #expect(files.copiedBytes == 0)
    }

    @Test func refusesAPathThatIsNoFolder() async throws {
        let nowhere = root.appending(path: "nowhere/at/all", directoryHint: .isDirectory)

        await #expect(throws: ServiceError.imageCacheRefused(.notAFolder(folder: path(nowhere)))) {
            try await self.move(to: nowhere)
        }
    }

    @Test func protectsEveryFolderOfTheCache() async throws {
        files.put(["a": 1 << 30], in: defaultFolder)
        try await move(to: onTheDrive)

        #expect(Set(location.folders().map(path)) == [path(defaultFolder), path(onTheDrive)])
    }
}
