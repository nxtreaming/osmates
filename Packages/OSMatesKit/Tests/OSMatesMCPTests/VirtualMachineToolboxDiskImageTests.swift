import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_create's image takes an https URL with a checksum or an absolute path, and user_data is cloud-init's (ADR-0090).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineToolboxDiskImageTests {
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let harness: Harness
    static let digest = "sha256:" + String(repeating: "a", count: 64)

    init() {
        harness = Harness(store: store, images: images)
    }

    func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    @Test func createsFromAnImageURLWithItsChecksumAndUserData() async throws {
        let result = try await harness.callTool(
            "vm_create",
            [
                "name": "web", "image": "https://dl.example/os.qcow2?sig=s", "checksum": .string(Self.digest),
                "user_data": "#cloud-config\nhostname: web\n", "wait_seconds": 10,
            ])
        #expect(result["isError"] != true, "\(text(result))")
        let machine = try #require(await store.configurations.values.first)
        #expect(machine.source?.image == "linux" && machine.source?.location == "https://dl.example/os.qcow2")
        #expect(await store.userData[machine.id]?.content == Data("#cloud-config\nhostname: web\n".utf8))
        #expect(
            await images.digestRequests == [
                .digest(FileDigest(algorithm: .sha256, hex: String(repeating: "a", count: 64)))
            ])
    }

    // The result says when the disk took the image's size, larger than the request.
    @Test func saysWhenTheDiskTookTheImagesSize() async throws {
        await images.setDiskImageInfo(DiskImageInfo(format: .raw, virtualSize: 40 << 30, bootLoader: "x"))
        let result = try await harness.callTool(
            "vm_create",
            [
                "name": "web", "image": "https://dl.example/os.raw", "checksum": .string(Self.digest),
                "disk_gib": 16, "wait_seconds": 10,
            ])
        #expect(text(result).contains("40 GiB disk, the size of its disk image."), "\(text(result))")
    }

    // vm_info tells an agent how to install a guest agent that never answered.
    @Test func infoNamesTheInstallCommandOfAnAgentThatNeverAnswered() {
        let status = VirtualMachineStatus(id: VirtualMachineID(), name: "box", state: .running)
        #expect(!VirtualMachineToolbox.describe(MachineInfo(status: status)).description.contains("findfs"))
        let info = MachineInfo(status: status, agentNeverAnswered: true)
        #expect(VirtualMachineToolbox.describe(info).description.contains(CloudInitSeed.manualInstallCommand))
    }

    @Test func handsAnImagesAbsolutePath() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "osmates-\(UUID().uuidString).qcow2")
        try Data("qcow2".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let result = try await harness.callTool(
            "vm_create", ["name": "box", "image": .string(file.path), "wait_seconds": 10])
        #expect(result["isError"] != true, "\(text(result))")
        let machine = try #require(await store.configurations.values.first)
        #expect(machine.source?.location == file.lastPathComponent)
        #expect(await images.diskImageRequests.first?.handed == true)
    }

    @Test func refusesARelativePathAndABadChecksum() async throws {
        let relative = try await harness.callTool("vm_create", ["name": "box", "image": "images/alpine.qcow2"])
        #expect(relative["isError"] == true && text(relative).contains("absolute path"))
        let weak = try await harness.callTool(
            "vm_create",
            [
                "name": "box", "image": "https://dl.example/os.qcow2",
                "checksum": .string(String(repeating: "a", count: 40)),
            ])
        #expect(weak["isError"] == true && text(weak).contains("SHA-1"))
        let ignored = try await harness.callTool(
            "vm_create", ["name": "box", "image": "https://dl.example/os.qcow2", "user_data": "hello"])
        #expect(ignored["isError"] == true && text(ignored).contains("cloud-init would ignore"))
    }

    @Test func aMissingChecksumNamesTheOfferedFile() async throws {
        let offered = URL(string: "https://dl.example/os.qcow2.sha256")!
        await images.offer(offered, for: URL(string: "https://dl.example/os.qcow2")!)
        let result = try await harness.callTool(
            "vm_create", ["name": "web", "image": "https://dl.example/os.qcow2", "wait_seconds": 10])
        #expect(text(result).contains(offered.absoluteString), "\(text(result))")
        #expect(await store.records.isEmpty)
    }

    @Test func resumesWithTheImagesFileAgain() async throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "osmates-\(UUID().uuidString).raw")
        try Data("raw".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        var request = MachineRequest(template: .linuxImage, name: "box")
        request.installationFileName = file.lastPathComponent
        let creation = MachineCreation(
            request: request, phase: .copy,
            installationFile: InstallationFileRecord(name: file.lastPathComponent, size: 3))
        await store.record(creation)
        let result = try await harness.callTool(
            "vm_create", ["name": "box", "resume": true, "image": .string(file.path), "wait_seconds": 10])
        #expect(result["isError"] != true, "\(text(result))")
        #expect(await store.configurations[creation.id]?.name == "box")
    }
}
