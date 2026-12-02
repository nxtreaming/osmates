import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// The creator's Linux from a Disk Image: a file it inspects, or a URL with its checksum, and the user-data every
// Linux choice takes in its Advanced section (ADR-0090).
extension MachineCreatorModelTests {
    static let url = URL(string: "https://dl.example/os.qcow2")!
    static let digest = "sha256:" + String(repeating: "a", count: 64)

    func linux() async throws -> MachineCreatorModel {
        let model = try await makeModel()
        try choose("linux", in: model)
        return model
    }

    @Test func aFileNeedsInspectionAndRaisesTheDisk() async throws {
        await images.setDiskImageInfo(DiskImageInfo(format: .qcow2, fileSize: 1 << 30, virtualSize: (40 << 30) + 5))
        let model = try await linux()
        #expect(model.takesDiskImage && model.formFileKind == .diskImage && model.imageInput == .file)
        #expect(model.problems(for: .image).map(\.reason) == [.imageRequired])
        await model.chooseFile(try FakeHandedFiles.make(Data("qcow2".utf8), named: "rocky.qcow2"))
        #expect(model.imageInfo?.format == .qcow2)
        #expect(model.diskSize == (40 << 30) + (1 << 20))
        #expect(model.problems(for: .image).isEmpty)
        model.diskSize = 32 << 30
        #expect(model.problems(for: .diskSize).map(\.reason) == [.diskSmallerThanImage(size: (40 << 30) + (1 << 20))])
        #expect(model.problems(for: .diskSize).first?.severity == .warning)
        #expect(model.request?.installationFileName == "rocky.qcow2" && model.request?.imageURL == nil)
    }

    @Test func aFileTheUnpackerRefusesStaysWithItsReason() async throws {
        await images.setDiskImageFailure(ServiceError.unsupportedImage(.x86Only))
        let model = try await linux()
        await model.chooseFile(try FakeHandedFiles.make(Data("raw".utf8), named: "amd64.raw"))
        #expect(model.imageProblem == DiskImageProblem.x86Only.description)
        #expect(model.hasErrors && !model.canCreate)
    }

    // A file dropped on the row is read as one chosen; a folder is refused under it.
    @Test func aDroppedImageIsReadAndAFolderRefused() async throws {
        let model = try await linux()
        let folder = OpenedFile(name: "VMs", content: .otherKind)
        await model.chooseFile(folder)
        #expect(model.fileRowRefusal == OpenedFileProblem.wrongKind(.diskImage).explanation(file: "VMs"))
        let file = try FakeHandedFiles.make(Data("qcow2".utf8), named: "noble.img")
        await model.chooseFile(OpenedFile(name: file.name, content: .installationFile(file, .diskImage)))
        #expect(model.fileRowRefusal == nil && model.installationFile?.name == "noble.img" && model.imageInfo != nil)
    }

    // Nothing chosen sends nothing.
    @Test func noChoiceSendsAURLOrUserData() async throws {
        let model = try await makeModel()
        for id in ["debian-13", "debian-13-desktop", "linux"] {
            try choose(id, in: model)
            let request = try #require(model.request)
            #expect(request.imageURL == nil && request.checksum == nil && request.userData == nil, "\(id)")
        }
    }

    @Test func createsFromAFile() async throws {
        let model = try await linux()
        await model.chooseFile(try FakeHandedFiles.make(Data("qcow2".utf8), named: "noble.img"))
        try await eventually(timeout: .seconds(3)) { model.canCreate }
        let job = try #require(await model.create())
        #expect(job.kind == .createMachine && job.machine == "linux")
        try await jobs.cancelJob(job.id)
    }

    @Test func aURLNeedsAChecksumAndTakesTheOfferedFile() async throws {
        let offered = URL(string: "https://dl.example/os.qcow2.sha256")!
        await images.offer(offered, for: Self.url)
        let model = try await linux()
        model.imageInput = .url
        model.imageURL = Self.url.absoluteString
        #expect(model.problems(for: .image).map(\.reason) == [.checksumRequired(offered: nil)])
        try await eventually(timeout: .seconds(3)) { model.checksumOffer == offered }
        model.useOfferedChecksum()
        #expect(model.checksum == offered.absoluteString)
        #expect(model.problems(for: .image).isEmpty)
        #expect(model.request?.imageURL == Self.url && model.request?.checksum == .list(offered))
        model.checksum = "md5:abc"
        #expect(model.problems(for: .image).map(\.reason) == [.checksumInvalid])
        model.imageURL = "http://dl.example/os.qcow2"
        model.checksum = Self.digest
        #expect(model.problems(for: .image).map(\.reason) == [.imageNotHTTPS])
    }

    // A file chosen before the URL stays out of a request by URL, and one chosen later is the image again.
    @Test func theSourceDecidesWhatTheRequestNames() async throws {
        let model = try await linux()
        await model.chooseFile(try FakeHandedFiles.make(Data("qcow2".utf8), named: "noble.img"))
        model.imageInput = .url
        model.imageURL = Self.url.absoluteString
        model.checksum = Self.digest
        #expect(model.request?.installationFileName == nil && model.request?.imageURL == Self.url)
        #expect(model.problems(for: .image).isEmpty)
        await model.chooseFile(try FakeHandedFiles.make(Data("qcow2".utf8), named: "jammy.img"))
        #expect(model.imageInput == .file)
        #expect(model.request?.installationFileName == "jammy.img" && model.request?.imageURL == nil)
        try choose("debian-13", in: model)
        #expect(model.imageInput == .file && model.imageURL.isEmpty && model.checksum.isEmpty)
    }

    @Test func everyLinuxChoiceTakesUserDataAndMacOSNone() async throws {
        let model = try await makeModel()
        try choose("debian-13", in: model)
        #expect(model.template?.takesUserData == true)
        model.chooseUserData(Data("#cloud-config\nhostname: web\n".utf8), named: "setup.yaml")
        #expect(model.userData?.data.kind == .cloudConfig && model.request?.userData != nil)
        model.chooseUserData(Data("hello".utf8), named: "notes.txt")
        #expect(model.userData == nil && model.problems(for: .userData).map(\.reason) == [.userDataUnknownType])
        #expect(model.hasErrors)
        model.refuseOversizedUserData()
        #expect(
            model.userData == nil
                && model.problems(for: .userData).map(\.reason) == [.userDataTooLarge(maximum: 1 << 20)])
        model.chooseUserData(Data("#!/bin/sh\n".utf8), named: "setup.sh")
        try choose("debian-13-desktop", in: model)
        #expect(model.userData?.name == "setup.sh", "another Linux choice keeps it")
        model.removeUserData()
        #expect(model.userData == nil && model.request?.userData == nil && model.problems(for: .userData).isEmpty)
        model.chooseUserData(Data("#!/bin/sh\n".utf8), named: "setup.sh")
        try choose("macos", in: model)
        #expect(model.userData == nil && model.request?.userData == nil)
    }

    @Test func createsFromAURLWithItsChecksumAndUserData() async throws {
        let model = try await linux()
        model.imageInput = .url
        model.imageURL = Self.url.absoluteString
        model.checksum = Self.digest
        model.chooseUserData(Data("#cloud-config\n".utf8), named: "setup.yaml")
        try await eventually(timeout: .seconds(3)) { model.canCreate }
        let job = try #require(await model.create())
        let status = try await jobs.job(job.id, waiting: .seconds(10))
        guard case .machine(let machine) = status.result else {
            Issue.record("\(status)")
            return
        }
        #expect(machine.source?.location == Self.url.absoluteString)
        #expect(await store.userData[machine.id]?.kind == .cloudConfig)
    }
}
