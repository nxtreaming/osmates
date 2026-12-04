import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// The creator's Secure Boot for Linux machines from a disk: Automatic sends nothing, and On is refused for a handed
// image whose inspection found no signed loader (ADR-0167).
extension MachineCreatorModelTests {
    @Test func automaticSendsNothingAndAChoiceIsSent() async throws {
        let model = try await makeModel()
        for id in ["debian-13", "ubuntu-26.04", "fedora-44", "debian-13-desktop", "linux"] {
            try choose(id, in: model)
            // A desktop takes Secure Boot on Apple Virtualization, its other engine (ADR-0223).
            if id == "debian-13-desktop" { model.engine = .virtualization }
            #expect(model.engineTemplate?.takesSecureBoot == true, "\(id)")
            #expect(model.secureBoot == nil && model.request?.secureBoot == nil, "\(id)")
            model.secureBoot = false
            #expect(model.request?.secureBoot == false, "\(id)")
        }
        for id in ["omarchy", "windows", "macos"] {
            try choose(id, in: model)
            #expect(model.template?.takesSecureBoot == false, "\(id)")
            #expect(model.secureBoot == nil, "a choice starts at Automatic")
            model.secureBoot = true
            #expect(model.request?.secureBoot == nil, "\(id)")
        }
    }

    @Test func onIsRefusedForAHandedImageWithoutASignedLoader() async throws {
        await images.setDiskImageInfo(
            DiskImageInfo(format: .qcow2, fileSize: 1 << 30, virtualSize: 8 << 30, loaderSigners: []))
        let model = try await linux()
        #expect(model.imageLoaderIsSigned == nil)
        await model.chooseFile(try FakeHandedFiles.make(Data("qcow2".utf8), named: "alpine.qcow2"))
        #expect(model.imageLoaderIsSigned == false)
        model.secureBoot = true
        #expect(model.problems(for: .secureBoot).map(\.reason) == [.secureBootNeedsSignedLoader])
        #expect(model.hasErrors)
        model.secureBoot = false
        #expect(model.problems(for: .secureBoot).isEmpty)

        await images.setDiskImageInfo(
            DiskImageInfo(
                format: .qcow2, fileSize: 1 << 30, virtualSize: 8 << 30,
                loaderSigners: ["Microsoft UEFI CA 2023"]))
        await model.chooseFile(try FakeHandedFiles.make(Data("qcow2".utf8), named: "rocky.qcow2"))
        model.secureBoot = true
        #expect(model.imageLoaderIsSigned == true && model.problems(for: .secureBoot).isEmpty)
        #expect(!model.automaticTurnsSecureBootOn, "the 2023 CA alone, as Fedora 44's shim")

        await images.setDiskImageInfo(
            DiskImageInfo(
                format: .qcow2, fileSize: 1 << 30, virtualSize: 8 << 30,
                loaderSigners: ["Microsoft Corporation UEFI CA 2011", "Microsoft UEFI CA 2023"]))
        await model.chooseFile(try FakeHandedFiles.make(Data("qcow2".utf8), named: "debian.qcow2"))
        #expect(model.imageLoaderIsSigned == true && model.automaticTurnsSecureBootOn)
    }
}
