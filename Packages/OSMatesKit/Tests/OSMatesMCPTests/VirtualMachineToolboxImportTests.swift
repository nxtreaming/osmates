import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_import reads another app's machine, says what stays behind, and imports it as a job (ADR-0117, ADR-0147).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineToolboxImportTests {
    let store = FakeMachineStore()
    let importer = FakeMachineImporter()
    let harness: Harness
    let disk: URL

    init() throws {
        harness = Harness(store: store, importer: importer)
        disk = FileManager.default.temporaryDirectory.appending(path: "osmates-\(UUID().uuidString).vmdk")
        try Data("KDMV".utf8).write(to: disk)
    }

    func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    @Test func theCheckSaysWhatStaysBehindAndCreatesNothing() async throws {
        let result = try await harness.callTool("vm_import", ["path": .string(disk.path), "check": true])
        let said = text(result)
        #expect(said.contains("Windows 11 for Arm, VMDK in 2 GB pieces") && said.contains("Stays behind:"))
        #expect(said.contains("Prepare for OSMates") && said.contains("Windows Hello"))
        #expect(await store.configurations.isEmpty)
    }

    @Test func importsWithItsSystemUUID() async throws {
        let result = try await harness.callTool("vm_import", ["path": .string(disk.path), "wait_seconds": 10])
        #expect(result["isError"] != true, "\(text(result))")
        let machine = try #require(await store.configurations.values.first)
        #expect(machine.id.description == "B6D43842-9000-753E-9406-B310EAFA2B1E" && machine.clipboard == .off)
        #expect(machine.imported?.identity == .kept)
        let said = text(result)
        #expect(
            said.contains(
                "Its disk was converted from Windows 11 (VMDK in 2 GB pieces); Windows sees the same PC. Start it "
                    + "with vm_start."))
        #expect(said.contains("Stays behind:\n- The TPM, with Windows Hello's PIN"))
        #expect(said.contains("- 1 snapshot.") && said.contains("- " + ImportSurvey.bitLockerText))
    }

    @Test func vmInfoSaysWhereItCameFromAndWhatStayedBehind() async throws {
        let imported = try await harness.callTool("vm_import", ["path": .string(disk.path), "wait_seconds": 10])
        #expect(imported["isError"] != true, "\(text(imported))")
        let said = text(try await harness.callTool("vm_info", ["vm": "windows-11"]))
        #expect(
            said.contains("Imported from Windows 11 (VMDK in 2 GB pieces); Windows sees the same PC.\nStays behind:"))
        #expect(
            said.contains("- The firmware's settings and keys.") && said.contains("- " + ImportSurvey.bitLockerText))
    }

    @Test func describesLinuxAndMacOSSurveys() async throws {
        importer.setSurvey(.linuxSample(controller: .sata))
        let linux = text(try await harness.callTool("vm_import", ["path": .string(disk.path), "check": true]))
        #expect(linux.contains("Linux for Arm, VMDK in 2 GB pieces; 32 GiB disk, 6 GiB used; 1 other disk, 64 MiB."))
        #expect(linux.contains("MAC address 00:0c:29:3e:4f:51, from its settings."))
        #expect(linux.contains("dracut -f --regenerate-all --no-hostonly"))
        #expect(linux.contains(AgentDisc.linuxInstallCommand) && !linux.contains("Windows Hello"))
        importer.setSurvey(.macOSSample())
        let mac = text(try await harness.callTool("vm_import", ["path": .string(disk.path), "check": true]))
        #expect(mac.contains(ImportSurvey.macIdentityText(kept: true)))
        #expect(!mac.contains("Before the import") && !mac.contains("preparation disc"))
    }

    @Test func importsLinuxWithItsUserAndWithoutItsOtherDisks() async throws {
        importer.setSurvey(.linuxSample())
        let result = try await harness.callTool(
            "vm_import", ["path": .string(disk.path), "user": "me", "other_disks": false, "wait_seconds": 10])
        #expect(result["isError"] != true, "\(text(result))")
        let machine = try #require(await store.configurations.values.first)
        #expect(machine.operatingSystem == .linux && machine.account.user == "me" && machine.dataDisks == nil)
        #expect(importer.conversions.last?.options.otherDisks == false)
    }

    @Test func vmInfoListsDataDisks() async throws {
        importer.setSurvey(.linuxSample())
        let imported = try await harness.callTool("vm_import", ["path": .string(disk.path), "wait_seconds": 10])
        #expect(imported["isError"] != true, "\(text(imported))")
        let said = text(try await harness.callTool("vm_info", ["vm": "debian"]))
        #expect(said.contains("Imported from Debian (VMDK in 2 GB pieces); it keeps its MAC address."))
        #expect(said.contains("Disk 2 takes 32 MiB of 64 MiB on the Mac, from Debian-1.vmdk."))
    }

    // The check and the result say why a macOS machine gets more CPUs than its app gave it (ADR-0147 point 5).
    @Test func aMacOSImportBelowFourCPUsSaysItGetsFour() async throws {
        var mac = ImportSurvey.macOSSample()
        mac.cpuCount = 2
        importer.setSurvey(mac)
        let raised = try #require(mac.raisedCPUCountLine)
        let check = text(try await harness.callTool("vm_import", ["path": .string(disk.path), "check": true]))
        #expect(check.contains("Its settings give 2 CPUs and 8 GiB of memory.\n" + raised), "\(check)")
        let result = try await harness.callTool("vm_import", ["path": .string(disk.path), "wait_seconds": 10])
        #expect(result["isError"] != true, "\(text(result))")
        #expect(text(result).contains("is ready: 4 CPUs") && text(result).contains(raised), "\(text(result))")
        let info = text(try await harness.callTool("vm_info", ["vm": "vm"]))
        #expect(info.contains("macOS, 4 CPUs") && !info.contains(raised), "\(info)")
    }

    // vm_info points an imported Linux machine without an address at each distribution's commands (ADR-0147 point 3).
    @Test func vmInfoPointsAnImportedLinuxWithoutAnAddressAtTheGuide() async throws {
        importer.setSurvey(.linuxSample())
        let imported = try await harness.callTool("vm_import", ["path": .string(disk.path), "wait_seconds": 10])
        #expect(imported["isError"] != true, "\(text(imported))")
        let machine = try #require(await store.configurations.values.first)
        let status = VirtualMachineStatus(id: machine.id, name: machine.name, state: .running)
        let clock = GuestClock.synced(offset: .milliseconds(3))
        let hint = try #require(machine.imported?.networkHint(for: .noAddress))
        let none = MachineInfo(
            status: status, configuration: machine,
            agent: GuestAgentStatus(
                guest: FakeGuestAgent.info, readiness: GuestReadiness(network: .noAddress, clock: clock)))
        let said = VirtualMachineToolbox.describe(none).description
        #expect(said.contains("Network: no address: the guest has no IPv4 address from the network.\n" + hint))
        let connected = MachineInfo(
            status: status, configuration: machine,
            agent: GuestAgentStatus(
                guest: FakeGuestAgent.info, readiness: GuestReadiness(network: .connected, clock: clock)))
        #expect(!VirtualMachineToolbox.describe(connected).description.contains(ImportRecord.networkGuide))
    }

    @Test func refusesBothIdentitiesAndARelativePath() async throws {
        let both = try await harness.callTool(
            "vm_import",
            ["path": .string(disk.path), "new_identity": true, "system_uuid": "AAAAAAAA-0000-0000-0000-000000000001"])
        #expect(both["isError"] == true && text(both).contains("cannot both be given"))
        let relative = try await harness.callTool("vm_import", ["path": "Windows 11"])
        #expect(relative["isError"] == true && text(relative).contains("absolute path"))
    }
}
