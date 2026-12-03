import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// Linux machines from a disk image by file or URL, and the person's user-data (ADR-0090).
@Suite(.timeLimit(.minutes(1))) struct MachineLibraryDiskImageTests {
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let secrets = FakeSecretStore()
    let library: MachineLibrary

    static let url = URL(string: "https://dl.example/rocky/Rocky-10-GenericCloud.qcow2?token=secret")!
    static let checksumFile = URL(string: "https://dl.example/rocky/CHECKSUM")!

    init() {
        library = .fake(store: store, images: images, secrets: secrets)
    }

    func request(_ name: String = "web", url: URL? = url, checksum: ImageChecksum? = .list(checksumFile))
        -> MachineRequest
    {
        var request = MachineRequest(template: .linuxImage, name: name)
        request.imageURL = url
        request.checksum = url == nil ? nil : checksum
        request.authorizedKeys = ["ssh-ed25519 AAAA me@mac"]
        return request
    }

    static func userData() throws -> GuestUserData {
        try GuestUserData(Data("#cloud-config\nruncmd: [[sh, -c, 'echo ran >> /var/tmp/osmates-marker']]\n".utf8))
    }

    @Test func createsAMachineFromAURLWithItsDigestRecorded() async throws {
        let creation = try await library.beginCreation(request(), file: nil)
        #expect(creation.phase == .download && creation.installationFile == nil)
        let machine = try await library.finishLinuxCreation(creation) { _ in }
        let digest = await images.listedDigest
        #expect(await images.digestRequests == [.list(Self.checksumFile)])
        #expect(
            machine.source
                == ImageSource(
                    image: "linux", digest: digest.description,
                    location: "https://dl.example/rocky/Rocky-10-GenericCloud.qcow2", format: .qcow2,
                    virtualSize: 10 << 30, linuxLocale: MachineLibraryTests.macLinuxLocale))
        // The image's 10 GiB disk is smaller than the request's.
        #expect(machine.diskSize == 32 << 30 && !machine.tookTheImageSize)
        #expect(await images.diskImageRequests.map(\.digest) == [digest])
    }

    @Test func refusesAURLWithoutAChecksumNamingTheOfferedFile() async throws {
        await images.offer(Self.checksumFile, for: Self.url)
        await #expect(throws: ServiceError.imageChecksumRequired(offered: Self.checksumFile)) {
            _ = try await library.beginCreation(request(checksum: nil), file: nil)
        }
        await #expect(throws: ServiceError.self) {
            _ = try await library.beginCreation(request(url: URL(string: "http://dl.example/a.qcow2")!), file: nil)
        }
        #expect(await store.records.isEmpty, "refused before a bundle exists")
    }

    @Test func createsAMachineFromAHandedFileAndRaisesItsDisk() async throws {
        await images.setDiskImageInfo(
            DiskImageInfo(format: .raw, fileSize: 40 << 30, virtualSize: (40 << 30) + 1, allocated: 2 << 30))
        let file = try FakeHandedFiles.make(Data("disk".utf8), named: "rocky.raw")
        let creation = try await library.beginCreation(request(url: nil), file: file)
        #expect(creation.phase == .copy && creation.installationFile?.name == "rocky.raw")
        let machine = try await library.finishLinuxCreation(creation, media: file) { _ in }
        #expect(machine.diskSize == (40 << 30) + (1 << 20), "the disk takes the image's size in whole MiB")
        #expect(machine.tookTheImageSize)
        #expect(machine.source?.location == "rocky.raw" && machine.source?.format == .raw)
        #expect(machine.source?.digest == FakeImageProvider.handedDigest.description)
    }

    // Once the image is in the cache the space check runs again before anything is staged, for the room the first
    // boot writes; the disk the image raised takes none, as a sparse clone.
    @Test func checksTheFirstBootsRoomAgainBeforeStaging() async throws {
        await images.setDiskImageInfo(DiskImageInfo(format: .raw, fileSize: 1 << 30, virtualSize: 64 << 30))
        let file = try FakeHandedFiles.make(Data("disk".utf8), named: "big.raw")
        let creation = try await library.beginCreation(request(url: nil), file: file)
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 512 << 20, free: 512 << 20))
        await #expect {
            _ = try await library.finishLinuxCreation(creation, media: file) { _ in }
        } throws: { error in
            if case ServiceError.insufficientSpace = error { true } else { false }
        }
        #expect(await store.staged.isEmpty)
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 2 << 30, free: 2 << 30))
        let machine = try await library.finishLinuxCreation(creation, media: file) { _ in }
        #expect(machine.diskSize == 64 << 30)
    }

    @Test func aHandedFileCreationIsInterruptedUntilItsEntryIsComplete() async throws {
        let file = try FakeHandedFiles.make(Data("disk".utf8), named: "rocky.raw")
        let creation = try await library.beginCreation(request(url: nil), file: file)
        #expect(creation.needsInstallationFile)
        await #expect(throws: ServiceError.installationFileNeeded(file: "rocky.raw", creation: "web", kind: .diskImage))
        {
            _ = try await library.finishLinuxCreation(creation) { _ in }
        }
        // Once the cache has the entry, the digest finds it without the file.
        await images.cache(FakeImageProvider.handedDigest)
        var recorded = creation
        recorded.mediaStaged = true
        recorded.imageDigest = FakeImageProvider.handedDigest
        let machine = try await library.finishLinuxCreation(recorded) { _ in }
        #expect(machine.source?.digest == FakeImageProvider.handedDigest.description)
    }

    // A cleared cache loses the unpacked image: the creation needs its file again, and says so.
    @Test func aHandedFileCreationWhoseEntryIsGoneNeedsItsFileAgain() async throws {
        let file = try FakeHandedFiles.make(Data("disk".utf8), named: "rocky.raw")
        var creation = try await library.beginCreation(request(url: nil), file: file)
        creation.mediaStaged = true
        creation.phase = .download
        creation.imageDigest = FakeImageProvider.handedDigest
        try await library.update(creation)
        await #expect(throws: ServiceError.installationFileNeeded(file: "rocky.raw", creation: "web", kind: .diskImage))
        {
            _ = try await library.finishLinuxCreation(creation) { _ in }
        }
        let recorded = try #require(try await library.creations().first)
        #expect(recorded.needsInstallationFile && recorded.phase == .copy)
        _ = try await library.finishLinuxCreation(recorded, media: file) { _ in }
    }

    // A resume after osmatesd restarted fetches no checksum file again.
    @Test func resumesAURLCreationWithItsRecordedDigest() async throws {
        await images.setDiskImageFailure(ServiceError.imageUnavailable("offline"))
        let creation = try await library.beginCreation(request(), file: nil)
        await #expect(throws: ServiceError.imageUnavailable("offline")) {
            _ = try await library.finishLinuxCreation(creation) { _ in }
        }
        let recorded = try #require(try await library.creations().first)
        #expect(recorded.imageDigest == (await images.listedDigest))
        await images.setDiskImageFailure(nil)
        _ = try await library.finishLinuxCreation(recorded) { _ in }
        #expect(await images.digestRequests.count == 1)
    }

    @Test func estimatesAURLByTheServersSize() async throws {
        await images.setSize(1 << 30, of: Self.url)
        let estimate = try await library.estimate(
            template: "linux", diskSize: 32 << 30, file: nil, imageURL: Self.url, image: nil)
        #expect(estimate.download == 1 << 30)
        #expect(estimate.system == (1 << 30) + (4 << 30), "the first boot's and four times the download")
        let inspected = try await library.estimate(
            template: "linux", diskSize: 32 << 30, file: InstallationFileInfo(name: "a.qcow2", size: 1 << 30),
            image: DiskImageInfo(format: .qcow2, allocated: 3 << 30))
        #expect(inspected.download == 0 && inspected.mediaCopy == 0 && inspected.system == (1 << 30) + (3 << 30))
        // The Mac asks no server but an https one for a size.
        await #expect(throws: ServiceError.self) {
            _ = try await library.estimate(
                template: "linux", diskSize: 32 << 30, file: nil, imageURL: URL(string: "file:///etc/hosts")!,
                image: nil)
        }
        #expect(await images.sizeRequests == [Self.url])
    }

    @Test func deletingAURLCreationRemovesItsPartialUnlessAnotherFetchesIt() async throws {
        let digest = FileDigest(algorithm: .sha256, hex: String(repeating: "e", count: 64))
        let first = try await library.beginCreation(request("one", checksum: .digest(digest)), file: nil)
        let second = try await library.beginCreation(request("two", checksum: .digest(digest)), file: nil)
        await library.discardCreation(first.id, removingPartial: true)
        #expect(await images.removedPartials.isEmpty, "the second creation fetches the same")
        await library.discardCreation(second.id, removingPartial: true)
        #expect(await images.removedPartials == [digest])
        let cancelled = try await library.beginCreation(request("three", checksum: .digest(digest)), file: nil)
        await library.discardCreation(cancelled.id)
        #expect(await images.removedPartials == [digest], "a cancel keeps what it downloaded")
    }

    // The person's user-data: in the staging bundle, never in the record, in the seed with OSMates' own, and kept by
    // the machine but not by a clone.
    @Test func keepsTheUserDataInTheBundleAndTheSeedButNotInAClone() async throws {
        var debian = MachineRequest(template: try library.template(named: "debian-13"), name: "dev")
        debian.userData = try Self.userData()
        let creation = try await library.beginCreation(debian, file: nil)
        #expect(creation.request.userData == nil)
        #expect(await store.records[creation.id]?.request.userData == nil)
        #expect(await store.userData[creation.id] == (try Self.userData()))
        let machine = try await library.finishLinuxCreation(creation) { _ in }
        #expect(await store.seeds[machine.id]?.personsUserData == (try Self.userData()))
        try await library.refreshSeed(of: machine)
        #expect(await store.rewrittenSeeds[machine.id]?.last?.personsUserData == (try Self.userData()))
        let clone = try await library.clone(
            machine, files: nil, snapshot: nil, as: "dev-clone", isEphemeral: false, owner: nil)
        #expect(await store.seeds[clone.id]?.personsUserData == nil)
        #expect(await store.userData[clone.id] == nil)
    }

    // The image's sshd is unknown, so with a password the seed keeps SSH to keys (ADR-0215).
    @Test func aPasswordTurnsTheImagesSSHPasswordsOff() async throws {
        var withPassword = request("pw")
        withPassword.password = "s3cret"
        let creation = try await library.beginCreation(withPassword, file: nil)
        let machine = try await library.finishLinuxCreation(creation) { _ in }
        #expect(await store.seeds[machine.id]?.refusesSSHPasswords == true)
        #expect(await store.seeds[machine.id]?.files["user-data"]?.contains("\nssh_pwauth: false\n") == true)

        let plainCreation = try await library.beginCreation(request(), file: nil)
        let plain = try await library.finishLinuxCreation(plainCreation) { _ in }
        #expect(await store.seeds[plain.id]?.files["user-data"]?.contains("ssh_pwauth") == false)
    }

    @Test func refusesUserDataForMacOSAndWindows() async throws {
        var windows = MachineRequest(template: .windows, name: "win")
        windows.password = "secret"
        windows.userData = try Self.userData()
        await #expect(throws: ServiceError.self) {
            _ = try await library.beginCreation(windows, file: try FakeHandedFiles.make(Data(), named: "Win.iso"))
        }
    }

    @Test func recordsTheAgentsFirstAnswerOnce() async throws {
        let machine = try await library.finishLinuxCreation(try await library.beginCreation(request(), file: nil)) {
            _ in
        }
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(try await library.recordFirstAgentAnswer(of: machine.id, at: first))
        #expect(try await !library.recordFirstAgentAnswer(of: machine.id, at: first.addingTimeInterval(60)))
        #expect(try await library.machine(named: "web").firstAgentAnswer == first)
    }

    @Test func inspectsAndOffersThroughTheCache() async throws {
        let info = try await library.inspectDiskImage(try FakeHandedFiles.make(Data("x".utf8), named: "a.qcow2"))
        #expect(info == (await images.diskImageInfo))
        await images.offer(Self.checksumFile, for: Self.url)
        #expect(try await library.offeredChecksum(for: Self.url) == Self.checksumFile)
        await #expect(throws: ServiceError.self) {
            _ = try await library.offeredChecksum(for: URL(string: "http://dl.example/a.qcow2")!)
        }
    }
}
