import Foundation
import OSMatesDomain
import Testing

@Suite struct VirtualMachineSpecTests {
    func spec(name: String = "alpine", cpuCount: Int = 2, memorySize: UInt64 = 1 << 30) -> VirtualMachineSpec {
        VirtualMachineSpec(
            name: name,
            cpuCount: cpuCount,
            memorySize: memorySize,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/tmp/Image"), commandLine: "console=hvc0")),
            network: .nat(macAddress: .randomLocallyAdministered())
        )
    }

    @Test func acceptsAValidSpec() throws {
        try spec().validate()
    }

    // A kernel booted directly is Linux; a UEFI boot only when the spec says so, and never macOS or the engine's
    // firmware (ADR-0134).
    @Test func rosettaNeedsLinuxOnVirtualization() throws {
        var kernel = spec()
        kernel.rosetta = true
        try kernel.validate()
        kernel.guestSystem = .windows
        #expect(throws: VirtualMachineSpecError.invalidRosetta(.notOnThisMachine)) { try kernel.validate() }

        var uefi = VirtualMachineSpec(
            name: "debian", cpuCount: 2, memorySize: 1 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/tmp/nvram"))),
            disks: [DiskSpec(image: URL(filePath: "/tmp/disk.img"))], rosetta: true)
        #expect(throws: VirtualMachineSpecError.invalidRosetta(.notOnThisMachine)) { try uefi.validate() }
        uefi.guestSystem = .linux
        try uefi.validate()
        uefi.rosetta = false
        uefi.guestSystem = nil
        try uefi.validate()

        let decoded = try JSONDecoder().decode(VirtualMachineSpec.self, from: JSONEncoder().encode(kernel))
        #expect(decoded.rosetta == true)
        #expect(
            VirtualMachineSpecError.invalidRosetta(.notOnThisMachine).description
                == "Rosetta runs x86_64 Linux programs, so only a Linux machine on Apple Virtualization has it.")
    }

    @Test func aSpecFileWithoutClipboardIsOff() throws {
        var file = try #require(
            try JSONSerialization.jsonObject(with: try JSONEncoder().encode(spec())) as? [String: Any])
        file["clipboard"] = nil
        let decoded = try JSONDecoder().decode(
            VirtualMachineSpec.self, from: try JSONSerialization.data(withJSONObject: file))

        #expect(decoded.clipboard == nil, "which a worker takes as off")
        var windows = spec()
        windows.clipboard = .both
        #expect(throws: VirtualMachineSpecError.invalidClipboard(.notOnThisGuest(nil))) { try windows.validate() }
        windows.guestSystem = .windows
        try windows.validate()
        #expect(try JSONDecoder().decode(VirtualMachineSpec.self, from: JSONEncoder().encode(windows)) == windows)
    }

    // A spec file may leave forwards out, which is none; it may name some, which the rules hold (ADR-0084).
    @Test func aSpecFileMayForwardPorts() throws {
        let plain = try JSONEncoder().encode(spec())
        #expect(!String(decoding: plain, as: UTF8.self).contains("forwards"))
        #expect(try JSONDecoder().decode(VirtualMachineSpec.self, from: plain).forwards == nil)

        var forwarding = spec()
        forwarding.forwards = [
            PortForward(hostPort: 8080, guestPort: 80), PortForward(hostPort: 9000, guestPort: 9000),
        ]
        try forwarding.validate()
        #expect(try JSONDecoder().decode(VirtualMachineSpec.self, from: JSONEncoder().encode(forwarding)) == forwarding)
        forwarding.forwards?.append(PortForward(hostPort: 8080, guestPort: 81))
        #expect(throws: VirtualMachineSpecError.invalidForwards(.duplicate(PortForward.Key(hostPort: 8080)))) {
            try forwarding.validate()
        }
    }

    @Test func rejectsAnEmptyName() {
        #expect(throws: VirtualMachineSpecError.emptyName) { try spec(name: "  ").validate() }
    }

    @Test func rejectsZeroCPUs() {
        #expect(throws: VirtualMachineSpecError.invalidCPUCount(0)) { try spec(cpuCount: 0).validate() }
    }

    @Test func rejectsTooLittleMemory() {
        #expect(throws: VirtualMachineSpecError.insufficientMemory(1024)) { try spec(memorySize: 1024).validate() }
    }

    @Test func reportsAnInvalidNetwork() {
        var virtualMachine = spec()
        virtualMachine.network = .vmnet(
            network: NetworkSpec(name: ""),
            ownership: .daemon,
            macAddress: .randomLocallyAdministered()
        )
        #expect(throws: VirtualMachineSpecError.invalidNetwork(.emptyName)) { try virtualMachine.validate() }
    }

    @Test func decodesTheDocumentedJSONShape() throws {
        let json = """
            {
              "id": "6F9619FF-8B86-D011-B42D-00C04FC964FF",
              "name": "alpine",
              "cpuCount": 2,
              "memorySize": 1073741824,
              "boot": { "linuxKernel": { "kernel": "file:///vm/Image", "commandLine": "console=hvc0" } },
              "disks": [],
              "network": {
                "vmnet": {
                  "network": { "name": "lab", "mode": "shared", "dhcpReservations": [] },
                  "ownership": "daemon",
                  "macAddress": "52:54:00:00:00:01"
                }
              }
            }
            """
        let decoded = try JSONDecoder().decode(VirtualMachineSpec.self, from: Data(json.utf8))
        let expectedBoot = LinuxKernelBoot(kernel: URL(filePath: "/vm/Image"), commandLine: "console=hvc0")
        #expect(decoded.boot == .linuxKernel(expectedBoot))
        #expect(decoded.network?.macAddress.description == "52:54:00:00:00:01")
        try decoded.validate()
    }

    @Test(arguments: [
        #"{"linuxKernel": {"kernel": "file:///a", "commandLine": ""}, "efi": {}}"#,
        #"{"efi": {}}"#,
        #"{}"#,
    ])
    func rejectsAnythingButOneKnownBootMethod(_ json: String) {
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(BootMethod.self, from: Data(json.utf8)) }
    }

    @Test func decodesAUEFIMachineWithDisks() throws {
        let json = """
            {
              "id": "6F9619FF-8B86-D011-B42D-00C04FC964FF",
              "name": "debian",
              "cpuCount": 2,
              "memorySize": 2147483648,
              "boot": { "uefi": { "variableStore": "file:///vm/nvram.bin" } },
              "machineIdentifierFile": "file:///vm/machine-identifier.bin",
              "disks": [
                { "image": "file:///vm/disk.img", "readOnly": false },
                { "image": "file:///vm/cidata.iso", "readOnly": true }
              ],
              "discDrives": [{ "disc": "file:///vm/installer.iso" }, {}]
            }
            """
        let decoded = try JSONDecoder().decode(VirtualMachineSpec.self, from: Data(json.utf8))
        #expect(decoded.boot == .uefi(UEFIBoot(variableStore: URL(filePath: "/vm/nvram.bin"))))
        #expect(decoded.machineIdentifierFile == URL(filePath: "/vm/machine-identifier.bin"))
        #expect(decoded.disks.map(\.readOnly) == [false, true])
        #expect(decoded.discDrives == [DiscDrive(disc: URL(filePath: "/vm/installer.iso")), DiscDrive()])
        try decoded.validate()
    }

    // ADR-0152: DVD drives apart from disks, at most 5, each disc by the absolute path of a file.
    @Test func encodesDiscDrivesAndKeepsThemToFive() throws {
        var machine = spec()
        machine.discDrives = [DiscDrive(disc: URL(filePath: "/Users/me/x.iso")), DiscDrive(isRequired: true)]
        let encoded = try JSONEncoder().encode(machine)
        #expect(try JSONDecoder().decode(VirtualMachineSpec.self, from: encoded) == machine)
        try machine.validate()
        machine.discDrives = Array(repeating: DiscDrive(), count: 6)
        #expect(throws: VirtualMachineSpecError.invalidDiscDrives(.tooMany(6))) { try machine.validate() }
        machine.discDrives = [DiscDrive(disc: URL(string: "https://example.com/x.iso"))]
        #expect(throws: VirtualMachineSpecError.invalidDiscDrives(.notAFilePath("https://example.com/x.iso"))) {
            try machine.validate()
        }
        let relative = try JSONDecoder().decode(DiscDrive.self, from: Data(#"{"disc": "x.iso"}"#.utf8))
        machine.discDrives = [relative]
        #expect(throws: VirtualMachineSpecError.self) { try machine.validate() }
    }

    @Test func takesDiscsWhileRunningByEngineSystemDisplayAndDiscAtStart() throws {
        var linux = spec()
        linux.boot = .uefi(UEFIBoot(variableStore: URL(filePath: "/vm/nvram.bin")))
        #expect(!linux.takesDiscsWhileRunning, "no drive")
        linux.discDrives = [DiscDrive()]
        #expect(!linux.takesDiscsWhileRunning, "no display and no disc at start: no USB controller")
        linux.discDrives = [DiscDrive(disc: URL(filePath: "/Users/me/x.iso"))]
        #expect(linux.takesDiscsWhileRunning, "a disc at start")
        linux.discDrives = [DiscDrive()]
        linux.display = DisplaySpec(width: 1280, height: 800)
        #expect(linux.takesDiscsWhileRunning, "a display's USB controller")

        var mac = linux
        mac.display = nil
        mac.boot = .macOS(
            MacOSBoot(hardwareModel: URL(filePath: "/vm/hw"), auxiliaryStorage: URL(filePath: "/vm/aux")))
        #expect(mac.takesDiscsWhileRunning)
        mac.discController = false
        #expect(!mac.takesDiscsWhileRunning, "memory saved by a run without the controller")
        mac.discController = nil
        mac.discDrives = nil
        #expect(!mac.takesDiscsWhileRunning, "an installation or set-up has no drive")

        var engine = linux
        engine.display = nil
        engine.boot = .firmware(FirmwareBoot(code: URL(filePath: "/vm/code"), variables: URL(filePath: "/vm/vars")))
        #expect(engine.takesDiscsWhileRunning, "the engine's drive is on its port for the run")
    }

    @Test func requiresADiskToBootWithUEFI() {
        var machine = spec()
        machine.boot = .uefi(UEFIBoot(variableStore: URL(filePath: "/vm/nvram.bin")))
        #expect(throws: VirtualMachineSpecError.noBootDisk) { try machine.validate() }
        machine.discDrives = [DiscDrive(disc: URL(filePath: "/vm/installer.iso"))]
        #expect(throws: VirtualMachineSpecError.noBootDisk, "a disc is no disk") { try machine.validate() }
    }

    // A machine on the Hypervisor.framework engine gives its identifier to the guest as its SMBIOS UUID.
    @Test(arguments: ["00000000-0000-0000-0000-000000000000", "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"])
    func refusesAFirmwareMachineWithoutAUsableIdentifier(_ text: String) throws {
        let id = try #require(VirtualMachineID(text))
        var machine = spec()
        machine.boot = .firmware(
            FirmwareBoot(
                code: URL(filePath: "/vm/firmware.fd"), variables: URL(filePath: "/vm/nvram.bin"), processor: .standard)
        )
        machine.id = id
        #expect(throws: VirtualMachineSpecError.invalidIdentifier(id)) { try machine.validate() }
        machine.id = VirtualMachineID()
        try machine.validate()

        machine.boot = .uefi(UEFIBoot(variableStore: URL(filePath: "/vm/nvram.bin")))
        machine.disks = [DiskSpec(image: URL(filePath: "/vm/disk.img"))]
        machine.id = id
        try machine.validate()
    }

    // A spec file may leave the clock's file out: the clock then counts UTC from each start (ADR-0065).
    @Test func decodesAFirmwareSpecWithAndWithoutTheClocksFile() throws {
        let boot = FirmwareBoot(code: URL(filePath: "/vm/firmware.fd"), variables: URL(filePath: "/vm/nvram.bin"))
        #expect(boot.realTimeClock == nil)
        let file = Data(#"{"code": "file:///vm/firmware.fd", "variables": "file:///vm/nvram.bin"}"#.utf8)
        #expect(try JSONDecoder().decode(FirmwareBoot.self, from: file) == boot)

        var machine = spec()
        machine.boot = .firmware(
            FirmwareBoot(
                code: boot.code, variables: boot.variables, realTimeClock: URL(filePath: "/vm/clock")))
        #expect(try JSONDecoder().decode(VirtualMachineSpec.self, from: JSONEncoder().encode(machine)) == machine)
    }

    // ADR-0096: an engine machine's guest is told the processor its spec names, and none is a refusal.
    @Test func firmwareSpecsNeedAProcessor() throws {
        var machine = spec()
        machine.boot = .firmware(
            FirmwareBoot(code: URL(filePath: "/vm/firmware.fd"), variables: URL(filePath: "/vm/nvram.bin")))
        #expect(throws: VirtualMachineSpecError.noProcessor) { try machine.validate() }
        #expect(
            VirtualMachineSpecError.noProcessor.description
                == "A machine on the OSMates engine names its processor, with its maker, name, speed and MIDR_EL1, "
                + "in its configuration or in its spec file's firmware boot (ADR-0096).")
    }

    @Test func refusesAnInvalidProcessor() {
        var processor = ProcessorModel.standard
        processor.clockSpeed = 0
        var machine = spec()
        machine.boot = .firmware(
            FirmwareBoot(
                code: URL(filePath: "/vm/firmware.fd"), variables: URL(filePath: "/vm/nvram.bin"), processor: processor)
        )
        #expect(throws: VirtualMachineSpecError.invalidProcessor(.unknownClockSpeed)) { try machine.validate() }
    }

    @Test func aSpecFileNamesItsProcessorInItsFirmwareBoot() throws {
        let json = """
            {
              "id": "3B4A6F0E-1C2D-4E5F-8A9B-0C1D2E3F4A5B",
              "name": "engine",
              "cpuCount": 2,
              "memorySize": 1073741824,
              "boot": {
                "firmware": {
                  "code": "file:///vm/firmware.fd",
                  "variables": "file:///vm/nvram.bin",
                  "processor": {
                    "manufacturer": "OSMates Test", "name": "Engine Test CPU", "clockSpeed": 2468, "midr": 1628372993
                  }
                }
              },
              "disks": []
            }
            """
        let decoded = try JSONDecoder().decode(VirtualMachineSpec.self, from: Data(json.utf8))

        guard case .firmware(let boot) = decoded.boot else {
            Issue.record("\(decoded.boot) is not a firmware boot")
            return
        }
        #expect(
            boot.processor
                == ProcessorModel(
                    manufacturer: "OSMates Test", name: "Engine Test CPU", clockSpeed: 2468, midr: 0x610F_0001))
        try decoded.validate()
    }

    // ADR-0114: a Windows machine on the engine with a display, and never both in one start.
    @Test func refusesTheBasicDisplayAndADriverPassOffTheEngineOrWindows() throws {
        let pass = WindowsDriverPass(set: "0123456789abcdef", name: "set", snapshot: UUID(), snapshotName: "Before")
        var linux = spec()
        linux.basicDisplay = true
        #expect(throws: VirtualMachineSpecError.basicDisplayNotHere) { try linux.validate() }
        linux.basicDisplay = nil
        linux.windowsDriverPass = pass
        #expect(throws: VirtualMachineSpecError.driversNotHere) { try linux.validate() }

        var windows = spec()
        windows.guestSystem = .windows
        windows.boot = .firmware(
            FirmwareBoot(
                code: URL(filePath: "/vm/firmware.fd"), variables: URL(filePath: "/vm/nvram.bin"),
                processor: .standard))
        windows.basicDisplay = true
        #expect(throws: VirtualMachineSpecError.basicDisplayWithoutDisplay) { try windows.validate() }
        windows.display = DisplaySpec(width: 1920, height: 1200)
        try windows.validate()
        #expect(!windows.hasVirtioGPU)
        windows.windowsDriverPass = pass
        #expect(throws: VirtualMachineSpecError.driversOnBasicDisplay) { try windows.validate() }
        windows.basicDisplay = false
        try windows.validate()
        #expect(windows.hasVirtioGPU)
        #expect(try JSONDecoder().decode(VirtualMachineSpec.self, from: JSONEncoder().encode(windows)) == windows)
        windows.guestSystem = .linux
        #expect(throws: VirtualMachineSpecError.driversNotHere) { try windows.validate() }
        #expect(!String(decoding: try JSONEncoder().encode(spec()), as: UTF8.self).contains("basicDisplay"))
    }

    @Test func roundTripsThroughJSON() throws {
        var original = spec()
        original.network = .vmnet(
            network: NetworkSpec(name: "lab"),
            ownership: .worker,
            macAddress: .randomLocallyAdministered()
        )
        let decoded = try JSONDecoder().decode(VirtualMachineSpec.self, from: JSONEncoder().encode(original))
        #expect(decoded == original)
    }

    // MARK: - Sound (ADR-0144)

    static let macOS = VirtualMachineSpec(
        name: "mac", cpuCount: 4, memorySize: 8 << 30,
        boot: .macOS(MacOSBoot(hardwareModel: URL(filePath: "/hw"), auxiliaryStorage: URL(filePath: "/aux"))),
        disks: [DiskSpec(image: URL(filePath: "/disk.img"))], display: DisplaySpec(width: 1920, height: 1200))

    // ADR-0237: a macOS boot from its disk starts in macOS Recovery, which a spec file says in its macOS boot.
    @Test func startsInRecoveryOnlyFromTheDisk() throws {
        var mac = Self.macOS
        mac.startsInRecovery = true
        try mac.validate()
        let encoded = try JSONEncoder().encode(mac)
        #expect(String(decoding: encoded, as: UTF8.self).contains(#""startsInRecovery":true"#))
        #expect(try JSONDecoder().decode(VirtualMachineSpec.self, from: encoded).startsInRecovery)

        var resumed = mac
        resumed.suspension = URL(filePath: "/suspension")
        resumed.savedState = .suspension
        #expect(throws: VirtualMachineSpecError.recoveryFromSavedMemory) { try resumed.validate() }
        var setUp = mac
        setUp.provisioning = GuestProvisioning(fullName: "Ana", user: "ana", password: "secret")
        #expect(throws: VirtualMachineSpecError.recoveryOnSetUp) { try setUp.validate() }

        var linux = spec()
        linux.startsInRecovery = true
        #expect(!linux.startsInRecovery)
        mac.startsInRecovery = false
        #expect(!String(decoding: try JSONEncoder().encode(mac), as: UTF8.self).contains("startsInRecovery"))
    }

    @Test func aMacOSMachineOnVirtualizationTakesSound() throws {
        var spec = Self.macOS
        spec.sound = .standard
        #expect(spec.takesSound)
        try spec.validate()
    }

    // A Linux guest of Virtualization.framework has the device only with settings, which its kernel needs virtio_snd
    // for (ADR-0144 point 10).
    @Test func aLinuxMachineOnVirtualizationTakesSoundOnlyWithSettings() throws {
        var kernel = spec()
        #expect(!kernel.takesSound)
        kernel.sound = .quiet
        #expect(kernel.takesSound)
        try kernel.validate()
        var uefi = VirtualMachineSpec(
            name: "debian", cpuCount: 2, memorySize: 1 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/tmp/nvram"))),
            disks: [DiskSpec(image: URL(filePath: "/tmp/disk.img"))], guestSystem: .linux, sound: .quiet)
        #expect(uefi.takesSound)
        try uefi.validate()
        uefi.sound = nil
        #expect(!uefi.takesSound)
        try uefi.validate()
    }

    @Test(arguments: [GuestOperatingSystem.windows, .linux, nil])
    func theEngineTakesSoundOnEverySystem(system: GuestOperatingSystem?) {
        let spec = VirtualMachineSpec(
            name: "win", cpuCount: 2, memorySize: 1 << 30,
            boot: .firmware(FirmwareBoot(code: URL(filePath: "/code.fd"), variables: URL(filePath: "/vars.fd"))),
            guestSystem: system)
        #expect(spec.takesSound)
    }

    // A rejoin validates the worker's spec, whose run's streams osmatesd chose (ADR-0144 point 3).
    @Test func validateIgnoresFrameworkSound() throws {
        var linux = spec()
        linux.frameworkSound = FrameworkSound(plays: true, records: true)
        try linux.validate()
        var mac = Self.macOS
        mac.frameworkSound = .silent
        try mac.validate()
    }
}
