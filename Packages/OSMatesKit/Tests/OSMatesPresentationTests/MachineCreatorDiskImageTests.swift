import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// The creator's Linux from a Disk Image: a file it inspects, or a URL with its checksum, and the user-data every
// Linux choice takes (ADR-0090).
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
        #expect(model.takesDiskImage && model.imageInput == .file)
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

    @Test func aURLNeedsAChecksumAndTakesTheOfferedFile() async throws {
        let offered = URL(string: "https://dl.example/os.qcow2.sha256")!
        await images.offer(offered, for: Self.url)
        let model = try await makeModel()
        try choose("linux", in: model)
        model.imageInput = .url
        model.imageURL = Self.url.absoluteString
        #expect(model.problems(for: .image).map(\.reason) == [.checksumRequired(offered: nil)])
        try await until { model.checksumOffer == offered }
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

    @Test func everyLinuxChoiceTakesUserDataAndMacOSNone() async throws {
        let model = try await makeModel()
        try choose("debian-13", in: model)
        model.chooseUserData(Data("#cloud-config\nhostname: web\n".utf8), named: "setup.yaml")
        #expect(model.userData?.data.kind == .cloudConfig && model.request?.userData != nil)
        model.chooseUserData(Data("hello".utf8), named: "notes.txt")
        #expect(model.userData == nil && model.problems(for: .userData).map(\.reason) == [.userDataUnknownType])
        model.refuseOversizedUserData()
        #expect(
            model.userData == nil
                && model.problems(for: .userData).map(\.reason) == [.userDataTooLarge(maximum: 1 << 20)])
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
        try await until { model.canCreate }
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
