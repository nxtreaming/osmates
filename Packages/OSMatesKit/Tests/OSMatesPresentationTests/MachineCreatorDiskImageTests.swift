import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// The image's URL and user-data stay with the command line and MCP for the first beta (ADR-0090, UI-17 A2, A3).
extension MachineCreatorModelTests {
    func linux() async throws -> MachineCreatorModel {
        let model = try await makeModel()
        try choose("linux", in: model)
        return model
    }

    @Test func aFileNeedsInspectionAndRaisesTheDisk() async throws {
        await images.setDiskImageInfo(DiskImageInfo(format: .qcow2, fileSize: 1 << 30, virtualSize: (40 << 30) + 5))
        let model = try await linux()
        #expect(model.takesDiskImage && model.formFileKind == .diskImage)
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
        try await until { model.canCreate }
        let job = try #require(await model.create())
        #expect(job.kind == .createMachine && job.machine == "linux")
        try await jobs.cancelJob(job.id)
    }
}
