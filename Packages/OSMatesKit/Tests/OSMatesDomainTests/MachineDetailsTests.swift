import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@Suite struct MachineDetailsTests {
    static let keptByOsmatesd: Set<String> = [
        "version", "generation", "agentAnsweredInLastRun", "guestNotice", "guestHostName", "seedHoldsPassword",
    ]
    // The details always name the engine; config.json only one off the system's standard (ADR-0187).
    static let resolved = ["chosenEngine": "engine"]

    @Test func carriesEveryFieldButWhatOsmatesdKeeps() throws {
        let machine = try Self.everyFieldSet()
        // A field left nil is missing from both encodings, so the comparison below could not see it dropped.
        let unset = Mirror(reflecting: machine).children.filter { Self.isNil($0.value) }.compactMap(\.label)
        #expect(unset.isEmpty, "set \(unset) in everyFieldSet")

        let stored = Dictionary(
            uniqueKeysWithValues: try Self.object(machine).map { (Self.resolved[$0.key] ?? $0.key, $0.value) })
        let details = try Self.object(MachineDetails(machine))
        #expect(Set(stored.keys).symmetricDifference(details.keys) == Self.keptByOsmatesd)
        #expect(
            NSDictionary(dictionary: details)
                == NSDictionary(dictionary: stored.filter { !Self.keptByOsmatesd.contains($0.key) }))
    }

    static func everyFieldSet() throws -> MachineConfiguration {
        let date = Date(timeIntervalSince1970: 1_791_400_000)
        var machine = MachineConfiguration(
            id: VirtualMachineID(try #require(UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF"))),
            name: "dev", cpuCount: 4, memorySize: 4 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: try #require(MACAddress("02:05:a7:de:00:01"))),
            display: DisplaySpec(width: 1280, height: 800),
            source: ImageSource(image: "debian-13", digest: "sha512:abc"),
            account: GuestAccount(user: "me"), createdAt: date, engine: .hypervisor, isEphemeral: true,
            owner: MachineOwner(processIdentifier: 42, startedAt: date), ownedByRun: true,
            origin: MachineOrigin(machine: VirtualMachineID(), name: "base"), clipboard: .both,
            dragAndDrop: false, shares: [], shortcuts: .pc, generation: MachineGeneration(value: UUID(), volume: nil),
            processor: .standard, requirements: .linux, creator: "agent", forwards: [], preset: .agentSandbox,
            workspace: WorkspaceRecord(
                folder: "/Users/me/app", guestPath: "/home/me/app", isGitWorkTree: false, files: 1, bytes: 1),
            partitionGrowth: .pending(64 << 30), firstAgentAnswer: date, agentAnsweredInLastRun: true,
            lastBuild: AppBuild(version: "0.9.1", signature: "a"), recording: .on, sound: .standard,
            camera: CameraSettings(on: true, device: "FaceTime HD Camera"), securityKey: true, keepsMacAwake: true,
            startsAtLogin: true, watchdog: true,
            windowsDrivers: WindowsDriverRecord(set: "0123456789abcdef", name: "virtio-win", date: date),
            windowsDriversUndone: "fedcba9876543210", rosetta: true, secureBoot: true, acceleratedGraphics: true,
            displayCount: 2, nestedVirtualization: true, highDynamicRange: true, fourKiBPages: true,
            guestNotice: GuestNotice(sequence: 1),
            imported: ImportRecord(.sample(), identity: .kept),
            dataDisks: [], diskBus: .nvme, egress: .open, disc: URL(filePath: "/Users/me/x.iso"),
            guestHostName: "dev-2", credentials: [], templateSince: date)
        machine.macOS = MacOSRecord(version: try #require(MacOSVersion("27.2")), reportedAt: date)
        machine.seedHoldsPassword = true
        machine.firmware = FirmwareRecord(version: "2025.02-8+deb13u1", sha256: String(repeating: "a", count: 64))
        machine.pulledFrom = PulledImage(
            reference: "ghcr.io/octo-org/debian-ci:13", digest: "sha256:" + String(repeating: "b", count: 64),
            pulledAt: date)
        machine.usbDevices = [USBDeviceKey(vendorID: 0x0781, productID: 0x5581, serial: "4C530001", name: "Ultra")]
        machine.appLaunchers = false
        return machine
    }

    static func isNil(_ value: Any) -> Bool {
        let mirror = Mirror(reflecting: value)
        return mirror.displayStyle == .optional && mirror.children.isEmpty
    }

    static func object(_ value: some Encodable) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
    }
}
