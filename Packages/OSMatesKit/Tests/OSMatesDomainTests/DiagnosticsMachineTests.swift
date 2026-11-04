import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// machine.json holds the listed fields of a machine, nothing else of its configuration (ADR-0100 point 6).
@Suite struct DiagnosticsMachineTests {
    static func info(location: String) -> MachineInfo {
        let configuration = MachineConfiguration(
            name: "dev", operatingSystem: .linux, cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30,
            network: .nat(macAddress: MACAddress("52:54:00:12:34:56")!), display: DisplaySpec(width: 1280, height: 800),
            source: ImageSource(
                image: "debian-13", digest: "sha256:ab", build: "20261020", location: location, format: .qcow2,
                virtualSize: 3 << 30),
            account: GuestAccount(user: "dat", authorizedKeys: ["ssh-ed25519 AAAAC3Nza secret-key"]),
            clipboard: .both, shares: [SharedFolder(name: "src", folder: URL(filePath: "/Users/dat/src/client"))],
            creator: "claude-code", forwards: [PortForward(hostPort: 8080, guestPort: 80)],
            workspace: WorkspaceRecord(
                folder: "/Users/dat/work/repo", guestPath: "/home/dat/repo", isGitWorkTree: true, files: 3, bytes: 10),
            firstAgentAnswer: Date(timeIntervalSince1970: 1_793_000_000),
            lastBuild: AppBuild(version: "0.2.0", signature: "1a2b3c4d5e"), recording: .on)
        return MachineInfo(
            status: VirtualMachineStatus(id: configuration.id, name: "dev", state: .running, detail: "booted"),
            configuration: configuration,
            agent: GuestAgentStatus(
                identity: FakeGuestAgent.identity(),
                guest: GuestInfo(hostname: "devbox", operatingSystem: "Debian 13", kernel: "6.12", addresses: []),
                session: GuestSessionState(isGraphical: true, user: "dat")),
            snapshots: [
                SnapshotRecord(
                    name: "before secret upgrade", includesMemory: false, hostBuild: "26A434",
                    hardware: configuration.hardware)
            ],
            disk: DiskUsage(size: 32 << 30, allocated: 3 << 30))
    }

    static func json(_ machine: DiagnosticsMachine) throws -> String {
        try DiagnosticsJSON.document(machine) { $0 }
    }

    @Test func holdsOnlyTheListedKeys() throws {
        let text = try Self.json(DiagnosticsMachine(Self.info(location: "https://cloud.debian.org/images/x.qcow2")))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        #expect(
            Set(object.keys) == [
                "id", "name", "system", "engine", "cpuCount", "memorySize", "diskSize", "diskUsage", "display",
                "network", "macAddress", "image", "shares", "clipboard", "snapshotPolicy", "recording", "forwards",
                "hasWorkspace", "hasDisc", "firstAgentAnswer", "lastBuild", "isEphemeral", "creator", "state",
                "detail", "agent", "guest", "session", "snapshots",
            ])
        #expect((object["image"] as? [String: Any])?["host"] as? String == "cloud.debian.org")
        #expect(object["hasWorkspace"] as? Bool == true && object["recording"] as? String == "on")
        for leaked in [
            "secret-key", "authorizedKeys", "/Users/dat", "/home/dat", "before secret upgrade", "images/x.qcow2",
            "devbox", "\"dat\"", "screen",
        ] {
            #expect(!text.contains(leaked), "\(leaked)")
        }
    }

    @Test func keepsNoFileNameOfAnImage() throws {
        let machine = DiagnosticsMachine(Self.info(location: "my-own-disk.qcow2"))
        #expect(machine.image?.host == nil && machine.image?.name == "debian-13")
        #expect(!(try Self.json(machine)).contains("my-own-disk"))
    }

    // ADR-0152: whether drive 1 holds a disc, never its name or its path.
    @Test func namesNoDiscPath() throws {
        var info = Self.info(location: "https://cloud.debian.org/images/x.qcow2")
        info.configuration?.disc = URL(filePath: "/Users/dat/Downloads/secret-installer.iso")
        info.discDrives = [DiscDrive(disc: URL(filePath: "/Users/dat/Downloads/secret-installer.iso"))]
        let machine = DiagnosticsMachine(info)
        #expect(machine.hasDisc == true)
        let text = try Self.json(machine)
        #expect(!text.contains("secret-installer") && !text.contains("Downloads"))
        info.discDrives = [DiscDrive()]
        #expect(DiagnosticsMachine(info).hasDisc == false, "the running drive's, as the worker has it")
    }
}
