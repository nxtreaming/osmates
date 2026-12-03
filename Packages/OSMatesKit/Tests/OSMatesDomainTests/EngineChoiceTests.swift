import Foundation
import OSMatesDomain
import Testing

// A Linux machine's engine, chosen at its creation, and the table every surface reads (ADR-0187).
@Suite struct EngineChoiceTests {
    let mac = MACAddress("02:05:a7:de:00:01")!

    func linux(engine: VirtualMachineEngineKind?) -> MachineConfiguration {
        MachineConfiguration(
            id: VirtualMachineID(UUID(uuidString: "6F9619FF-8B86-D011-B42D-00C04FC964FF")!), name: "dev",
            operatingSystem: .linux, cpuCount: 4, memorySize: 4 << 30, diskSize: 16 << 30,
            network: .nat(macAddress: mac), source: ImageSource(image: "debian-13"), account: GuestAccount(user: "me"),
            createdAt: Date(timeIntervalSince1970: 1_791_400_000), engine: engine)
    }

    // MARK: - The table

    @Test func eachEngineGivesLinuxItsCapabilities() {
        let engine = VirtualMachineEngineKind.hypervisor.capabilities(for: .linux)
        let framework = VirtualMachineEngineKind.virtualization.capabilities(for: .linux)
        #expect(
            engine == [
                .battery, .fiveMouseButtons, .sound, .memorySnapshots, .acceleratedGraphics, .camera, .securityKey,
                .nestedVirtualization,
            ])
        #expect(framework == [.memorySnapshots, .rosetta, .secureBoot, .acceleratedGraphics, .nestedVirtualization])
        #expect(
            engine.intersection(framework) == [.memorySnapshots, .acceleratedGraphics, .nestedVirtualization],
            "both have these")
    }

    @Test func windowsAndMacOSHaveOneEngine() {
        #expect(VirtualMachineEngineKind.choices(for: .linux) == [.virtualization, .hypervisor])
        #expect(VirtualMachineEngineKind.choices(for: .windows) == [.hypervisor])
        #expect(VirtualMachineEngineKind.choices(for: .macOS) == [.virtualization])
        for system in GuestOperatingSystem.allCases {
            #expect(VirtualMachineEngineKind.choices(for: system).first == .standard(for: system), "\(system)")
        }
        #expect(VirtualMachineEngineKind.virtualization.capabilities(for: .windows).isEmpty)
    }

    // A spec file's machine without a system is taken for Linux.
    @Test func soundFollowsTheTable() {
        #expect(VirtualMachineEngineKind.hypervisor.takesSound(.linux))
        #expect(VirtualMachineEngineKind.hypervisor.takesSound(nil))
        #expect(VirtualMachineEngineKind.hypervisor.takesSound(.windows))
        #expect(!VirtualMachineEngineKind.virtualization.takesSound(.linux))
        #expect(!VirtualMachineEngineKind.virtualization.takesSound(nil))
        #expect(VirtualMachineEngineKind.virtualization.takesSound(.macOS))
    }

    @Test func factsSayWhatTheOtherEngineWouldGive() {
        let engine = EngineFacts(engine: .hypervisor, system: .linux)
        #expect(
            engine.has == [
                .battery, .fiveMouseButtons, .sound, .memorySnapshots, .acceleratedGraphics, .camera, .securityKey,
                .nestedVirtualization,
            ])
        #expect(engine.lacks == [.rosetta, .secureBoot])
        #expect(
            engine.summary
                == "It runs on the OSMates engine, with the Mac's battery, back and forward mouse buttons, sound, "
                + "snapshots with memory and suspend, 3D acceleration, a camera, a security key and nested "
                + "virtualization; without Rosetta and Secure Boot.")
        let offered = EngineFacts(engine: .virtualization, system: .linux)
        #expect(offered.lacks == [.battery, .fiveMouseButtons, .sound, .camera, .securityKey])
        // A desktop on Virtualization.framework has sound by its settings.
        let machine = EngineFacts(engine: .virtualization, system: .linux, settingsOn: [.secureBoot], adding: [.sound])
        #expect(machine.has == [.sound, .memorySnapshots, .secureBoot])
        #expect(machine.lacks == [.battery, .fiveMouseButtons, .camera, .securityKey])
        #expect(EngineFacts(engine: .hypervisor, system: .windows).lacks.isEmpty)
        // A machine's facts leave its settings to their own lines.
        var framework = linux(engine: nil)
        framework.rosetta = true
        #expect(framework.engineFacts.has == [.memorySnapshots])
        #expect(framework.engineFacts.lacks == [.battery, .fiveMouseButtons, .sound, .camera, .securityKey])
        #expect(linux(engine: .hypervisor).engineFacts.lacks == [.rosetta, .secureBoot])
        #expect(
            EngineFacts(engine: .virtualization, system: .macOS).summary
                == "It runs on Apple Virtualization, with sound and snapshots with memory and suspend.")
    }

    // 3D acceleration rules out memory snapshots and suspend, which its own line says.
    @Test func aDesktopWithThreeDHasNoMemorySnapshots() {
        var desktop = linux(engine: nil)
        desktop.display = DisplaySpec(width: 1600, height: 900)
        desktop.sound = .standard
        desktop.acceleratedGraphics = true
        #expect(desktop.engineFacts.has == [.sound])
        #expect(desktop.engineFacts.lacks == [.battery, .fiveMouseButtons, .camera, .securityKey])
        #expect(!desktop.engineFacts.summary.contains("snapshots"))
        #expect(MachineDetails(desktop).engineFacts == desktop.engineFacts)
        desktop.acceleratedGraphics = nil
        #expect(desktop.engineFacts.has == [.sound, .memorySnapshots])
    }

    // On the engine too: its accelerated GPU saves no state either (ADR-0193).
    @Test func aMachineOnTheEngineWithThreeDHasNoMemorySnapshots() {
        var machine = linux(engine: .hypervisor)
        machine.display = DisplaySpec(width: 1600, height: 900)
        machine.acceleratedGraphics = true
        #expect(machine.takesAcceleratedGraphics && machine.hasAcceleratedGraphics)
        #expect(machine.engineFacts.has == [.battery, .fiveMouseButtons, .sound])
        #expect(machine.engineFacts.lacks == [.rosetta, .secureBoot])
        let spec = machine.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id))
        #expect(spec.hasAcceleratedGraphics)
        #expect(spec.engineFacts.has == [.battery, .fiveMouseButtons, .sound, .acceleratedGraphics])
        machine.acceleratedGraphics = nil
        #expect(machine.engineFacts.has == [.battery, .fiveMouseButtons, .sound, .memorySnapshots])
    }

    // `vm info` gives a spec file's machine no setting lines, so its facts name the settings it turns on.
    @Test func aSpecFilesFactsNameTheSettingsItTurnsOn() {
        let machine = linux(engine: .virtualization)
        var spec = machine.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id))
        spec.rosetta = nil
        spec.acceleratedGraphics = nil
        spec.sound = nil
        spec.boot = .uefi(UEFIBoot(variableStore: URL(filePath: "/Machines/nvram.bin")))
        #expect(spec.engineFacts.has == [.memorySnapshots])
        #expect(spec.engineFacts.lacks == [.battery, .fiveMouseButtons, .sound, .camera, .securityKey])

        spec.rosetta = true
        spec.boot = .uefi(UEFIBoot(variableStore: URL(filePath: "/Machines/nvram.bin"), secureBoot: true))
        spec.sound = .standard
        #expect(spec.engineFacts.has == [.sound, .memorySnapshots, .rosetta, .secureBoot])

        spec.display = DisplaySpec(width: 1600, height: 900)
        spec.acceleratedGraphics = true
        #expect(spec.engineFacts.has == [.sound, .rosetta, .secureBoot, .acceleratedGraphics])

        let engine = linux(engine: .hypervisor)
        let onEngine = engine.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: engine.id))
        #expect(onEngine.engineFacts == EngineFacts(engine: .hypervisor, system: .linux, settingsOn: []))
        #expect(onEngine.engineFacts.has == [.battery, .fiveMouseButtons, .sound, .memorySnapshots])
    }

    // Memory snapshots are on both engines, so choosing one changes the rest; a system of one engine has no choice.
    @Test func distinguishingFactsLeaveOutWhatBothEnginesHave() {
        let engine = EngineFacts(engine: .hypervisor, system: .linux).distinguishing(for: .linux)
        #expect(engine.has == [.battery, .fiveMouseButtons, .sound, .camera, .securityKey])
        #expect(engine.lacks == [.rosetta, .secureBoot])
        let framework = EngineFacts(engine: .virtualization, system: .linux).distinguishing(for: .linux)
        #expect(framework.has == [.rosetta, .secureBoot])
        #expect(framework.lacks == [.battery, .fiveMouseButtons, .sound, .camera, .securityKey])
        #expect(linux(engine: nil).engineFacts.distinguishing(for: .linux).has.isEmpty)
        let desktop = EngineFacts(engine: .virtualization, system: .linux, settingsOn: [], adding: [.sound])
        #expect(desktop.distinguishing(for: .linux).has == [.sound])
        for system in [GuestOperatingSystem.windows, .macOS] {
            let only = EngineFacts(engine: .standard(for: system), system: system).distinguishing(for: system)
            #expect(only.has.isEmpty && only.lacks.isEmpty, "\(system)")
        }

        #expect(linux(engine: .hypervisor).chosenEngineFacts?.has == [.battery, .fiveMouseButtons, .sound])
        #expect(
            linux(engine: nil).chosenEngineFacts?.lacks == [.battery, .fiveMouseButtons, .sound, .camera, .securityKey])
        var windows = linux(engine: nil)
        windows.operatingSystem = .windows
        #expect(windows.chosenEngineFacts == nil)
    }

    // MARK: - The configuration and its spec

    @Test func aMachineWithoutAChoiceRunsOnItsSystemsEngine() {
        #expect(linux(engine: nil).engine == .virtualization)
        var windows = linux(engine: nil)
        windows.operatingSystem = .windows
        #expect(windows.engine == .hypervisor)
        #expect(linux(engine: .hypervisor).engine == .hypervisor)
    }

    // config.json names the engine only when the creation chose another than the system's.
    @Test(arguments: [VirtualMachineEngineKind.virtualization, .hypervisor])
    func theChoiceRoundTripsThroughConfigJSON(engine: VirtualMachineEngineKind) throws {
        let machine = linux(engine: engine)
        let bytes = try machine.encoded()
        let named = String(decoding: bytes, as: UTF8.self).contains("\"chosenEngine\" : \"\(engine.rawValue)\"")
        #expect(named == (engine == .hypervisor))
        let decoded = try MachineConfiguration.decode(bytes)
        #expect(decoded == machine)
        #expect(decoded.engine == engine)
        #expect(MachineDetails(decoded).engine == engine)
        let details = try JSONDecoder().decode(MachineDetails.self, from: JSONEncoder().encode(MachineDetails(decoded)))
        #expect(details.engine == engine)
    }

    // No clock file: Linux keeps the clock in UTC, which counts from each start.
    @Test func aLinuxMachineOnTheEngineBootsItsFirmware() throws {
        let machine = linux(engine: .hypervisor)
        let bundle = MachineBundle(library: URL(filePath: "/Machines"), id: machine.id)
        let spec = machine.spec(in: bundle)
        guard case .firmware(let boot) = spec.boot else {
            Issue.record("boots \(spec.boot)")
            return
        }
        #expect(boot.code == bundle.firmwareCode && boot.variables == bundle.variableStore)
        #expect(boot.tpmState == nil && boot.realTimeClock == nil)
        #expect(boot.processor == .standard && machine.processor == .standard)
        #expect(spec.boot.engine == .hypervisor && spec.guestSystem == .linux)
        #expect(spec.disks == [DiskSpec(image: bundle.rootDisk), DiskSpec(image: bundle.seed, readOnly: true)])
        #expect(spec.machineIdentifierFile == nil)
        #expect(spec.serialConsoleLog == bundle.serialLog)
        #expect(spec.sound == .quiet, "a machine made before its settings is muted")
        #expect(spec.takesSound)
        #expect(!spec.takesRosetta && !spec.takesAcceleratedGraphics, "no display")
        try spec.validate()
        try machine.validate()

        let decoded = try JSONDecoder().decode(VirtualMachineSpec.self, from: JSONEncoder().encode(spec))
        #expect(decoded == spec)
        #expect(decoded.boot.engine == .hypervisor)
    }

    @Test func aLinuxMachineOnTheFrameworkStillBootsUEFI() {
        let machine = linux(engine: .virtualization)
        let spec = machine.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id))
        guard case .uefi = spec.boot else {
            Issue.record("boots \(spec.boot)")
            return
        }
        #expect(machine.processor == nil)
        #expect(spec.takesRosetta)
    }

    @Test func settingsTheEngineLacksAreRefused() throws {
        var machine = linux(engine: .hypervisor)
        #expect(!machine.takesRosetta && !machine.takesSecureBoot && !machine.takesAcceleratedGraphics)
        #expect(machine.takesSound)
        machine.rosetta = true
        #expect(throws: VirtualMachineSpecError.invalidRosetta(.notOnThisMachine)) { try machine.validate() }
        machine.rosetta = nil
        machine.acceleratedGraphics = true
        #expect(throws: VirtualMachineSpecError.invalidAcceleratedGraphics(.notOnThisMachine), "no display") {
            try machine.validate()
        }
        machine.display = DisplaySpec(width: 1280, height: 800)
        #expect(machine.takesAcceleratedGraphics)
        try machine.validate()
        let framework = linux(engine: .virtualization)
        #expect(framework.takesRosetta && framework.takesSecureBoot && !framework.takesSound)
    }

    @Test func anEngineASystemDoesNotRunOnIsRefused() {
        var machine = linux(engine: .hypervisor)
        machine.operatingSystem = .macOS
        #expect(throws: MachineConfigurationError.engineNotForSystem(.hypervisor, .macOS)) { try machine.validate() }
    }

    // MARK: - Creation

    // Linux servers from cloud images, the desktops and Linux from an ISO; server ISOs, the template for agents, disk
    // images and imports keep their own (ADR-0223).
    @Test func serversAndDesktopsTakeTheChoice() throws {
        let catalog = MachineTemplate.catalog()
        let choosing = Set(catalog.filter(\.takesEngineChoice).map(\.id))
        #expect(
            choosing == [
                "debian-13", "ubuntu-26.04", "fedora-44", "debian-13-desktop", "omarchy",
                MachineTemplate.fedoraWorkstationISOID, MachineTemplate.linuxISOID,
            ])
        let debian = try #require(MachineTemplate.named("debian-13"))
        #expect(debian.engines == [.virtualization, .hypervisor])
        #expect(MachineTemplate.windows.engines == [.hypervisor])
        #expect(try #require(MachineTemplate.named(MachineTemplate.agentLinuxID)).engines == [.virtualization])
        #expect(MachineTemplate.linuxImage.engines == [.virtualization])
        #expect(MachineTemplate.linuxImport.engines == [.virtualization])
        #expect(try #require(MachineTemplate.named(MachineTemplate.ubuntuServerISOID)).engines == [.virtualization])
    }

    // In the catalog a desktop is on the OSMates engine, which has 3D on every macOS, with Apple Virtualization its other
    // choice (ADR-0223).
    @Test(arguments: [
        "debian-13-desktop", "omarchy", MachineTemplate.fedoraWorkstationISOID, MachineTemplate.linuxISOID,
    ])
    func aDesktopRunsOnTheEngine(id: String) throws {
        let desktop = try #require(MachineTemplate.named(id))
        #expect(desktop.engine == .hypervisor && desktop.engines == [.hypervisor, .virtualization])
        #expect(desktop.sound && !desktop.takesSecureBoot)
        let framework = try #require(desktop.on(.virtualization))
        #expect(framework.engine == .virtualization)
        #expect(framework.acceleratedGraphics == desktop.acceleratedGraphics)
        // virtio-snd for a desktop whose kernel loads it; Linux from an ISO is any system (ADR-0144 point 10).
        #expect(framework.sound == desktop.isDesktop)
        #expect(framework.engines == [.virtualization, .hypervisor])
    }

    // Where macOS 27 gives 3D on Apple Virtualization, a desktop runs there, as it starts to its agent in under half the
    // engine's time; Linux from an ISO keeps the engine for its installer's keys (ADR-0223).
    @Test func aDesktopsEngineFollowsTheMac() throws {
        for id in ["debian-13-desktop", "omarchy", MachineTemplate.fedoraWorkstationISOID] {
            let desktop = try #require(MachineTemplate.named(id))
            #expect(desktop.onTheDesktopEngine(of: .floor).engine == .hypervisor, "\(id)")
            let current = desktop.onTheDesktopEngine(of: HostMacOS(MacOSVersion(27)))
            #expect(current.engine == .virtualization && current.engines == [.virtualization, .hypervisor], "\(id)")
            #expect(current.sound && current.acceleratedGraphics == desktop.acceleratedGraphics, "\(id)")
        }
        #expect(MachineTemplate.linuxISO.onTheDesktopEngine(of: HostMacOS(MacOSVersion(27))).engine == .hypervisor)
        let catalog = MachineTemplate.catalog(on: HostMacOS(MacOSVersion(27)))
        #expect(
            catalog.filter { $0.system == .linux && $0.engine == .hypervisor }.map(\.id) == [MachineTemplate.linuxISOID]
        )
        #expect(MachineTemplate.catalog(on: .floor) == MachineTemplate.catalog())
    }

    @Test func debianDesktopOnAppleVirtualizationTakesSecureBootAgain() throws {
        let desktop = try #require(MachineTemplate.named("debian-13-desktop"))
        #expect(try #require(desktop.on(.virtualization)).takesSecureBoot)
    }

    @Test func aTemplateOnTheEngineHasItsSoundAndNoSecureBoot() throws {
        let debian = try #require(MachineTemplate.named("debian-13"))
        let engine = try #require(debian.on(.hypervisor))
        #expect(engine.engine == .hypervisor && engine.sound && !engine.takesSecureBoot && !engine.acceleratedGraphics)
        #expect(debian.on(.virtualization) == debian)
        #expect(MachineTemplate.windows.on(.virtualization) == nil)
    }

    @Test func aRequestNamesAnEngineItsTemplateRunsOn() throws {
        let debian = try #require(MachineTemplate.named("debian-13"))
        let host = HostCapacity(
            processorCount: 12, memorySize: 24 << 30,
            virtualization: EngineLimits(cpuCounts: 1...12, memorySizes: (128 << 20)...(20 << 30)))
        var request = MachineRequest(template: debian, name: "dev")
        request.engine = .hypervisor
        #expect(request.problems(template: debian, host: host).filter { $0.severity == .error }.isEmpty)
        #expect(request.template(from: debian).engine == .hypervisor)

        request.secureBoot = true
        #expect(
            request.problems(template: debian, host: host)
                .contains(MachineRequestProblem(.secureBoot, .secureBootNotForSystem)))
        request.secureBoot = nil
        request.acceleratedGraphics = true
        #expect(!request.problems(template: debian, host: host).contains { $0.field == .engine }, "3D on the engine")

        let desktop = try #require(MachineTemplate.named("debian-13-desktop"))
        var onDesktop = MachineRequest(template: desktop, name: "desk")
        #expect(onDesktop.template(from: desktop).engine == .hypervisor)
        onDesktop.engine = .virtualization
        #expect(!onDesktop.problems(template: desktop, host: host).contains { $0.field == .engine })
        #expect(onDesktop.template(from: desktop).engine == .virtualization)

        let server = try #require(MachineTemplate.named(MachineTemplate.ubuntuServerISOID))
        var onServer = MachineRequest(template: server, name: "srv")
        onServer.engine = .hypervisor
        #expect(
            onServer.problems(template: server, host: host)
                .contains(MachineRequestProblem(.engine, .engineNotForTemplate(.hypervisor))))

        // A template on one engine takes its own and refuses the other, on every surface alike.
        var onWindows = MachineRequest(template: .windows, name: "win")
        onWindows.engine = .hypervisor
        #expect(!onWindows.problems(template: .windows, host: host).contains { $0.field == .engine })
        onWindows.engine = .virtualization
        #expect(
            onWindows.problems(template: .windows, host: host)
                .contains(MachineRequestProblem(.engine, .engineNotForTemplate(.virtualization))))
    }

    // On macOS 26.4 a desktop keeps 3D on the engine; on Apple Virtualization 3D is refused with where it is, which
    // macOS 27 gives there too (ADR-0221, ADR-0223).
    @Test(arguments: [MacOSVersion(26, 4), MacOSVersion(27)])
    func aDesktopsThreeDOnEachMac(version: MacOSVersion) throws {
        var host = HostCapacity(
            processorCount: 12, memorySize: 24 << 30,
            virtualization: EngineLimits(cpuCounts: 1...12, memorySizes: (128 << 20)...(20 << 30)))
        host.macOS = HostMacOS(version)
        let desktop = try #require(MachineTemplate.named("debian-13-desktop"))
        var request = MachineRequest(template: desktop, name: "desk")
        request.acceleratedGraphics = true
        #expect(request.problems(template: desktop, host: host).filter { $0.field == .engine }.isEmpty)
        request.engine = .virtualization
        let refused = request.problems(template: desktop, host: host).filter { $0.field == .engine }
        if host.macOS.has(.linuxGraphicsOnVirtualization) {
            #expect(refused.isEmpty)
        } else {
            #expect(
                refused == [MachineRequestProblem(.engine, .needsMacOSOnThisEngine(.linuxGraphicsOnVirtualization))])
            #expect(
                refused.first?.description
                    == "This Mac doesn't offer 3D acceleration on Apple Virtualization, which needs macOS 27 or later. "
                    + "The OSMates engine has it.")
        }
    }

    // What each engine gives a desktop on this Mac, which the creator's and Machine Settings' notes say (ADR-0223).
    @Test func aDesktopsFactsFollowTheMac() throws {
        let desktop = try #require(MachineTemplate.named("debian-13-desktop"))
        let framework = try #require(desktop.on(.virtualization))
        var floor = HostCapacity(
            processorCount: 12, memorySize: 24 << 30,
            virtualization: EngineLimits(cpuCounts: 1...12, memorySizes: (128 << 20)...(20 << 30)))
        floor.macOS = .floor
        var current = floor
        current.macOS = HostMacOS(MacOSVersion(27))
        func facts(_ template: MachineTemplate, _ host: HostCapacity) -> EngineFacts {
            EngineFacts(template: template, host: host).distinguishing(for: template, host: host)
        }
        let differs: [MachineCapability] = [.battery, .fiveMouseButtons, .camera, .securityKey]
        #expect(
            facts(desktop, floor).has == [.battery, .fiveMouseButtons, .acceleratedGraphics, .camera, .securityKey])
        #expect(facts(desktop, floor).lacks == [.rosetta])
        #expect(facts(framework, floor).has == [.rosetta])
        #expect(
            facts(framework, floor).lacks == [.battery, .fiveMouseButtons, .acceleratedGraphics, .camera, .securityKey])
        #expect(facts(desktop, current).has == differs)
        #expect(facts(desktop, current).lacks == [.rosetta, .secureBoot])
        #expect(facts(framework, current).has == [.rosetta, .secureBoot])
        #expect(facts(framework, current).lacks == differs)
    }

    // The installation boot has the root disk alone (ADR-0223).
    @Test func theRootDiskIsNamedAsItsEngineNamesIt() {
        #expect(LinuxRootDisk(engine: .virtualization).path == "/dev/vda")
        #expect(LinuxRootDisk(engine: .hypervisor).path == "/dev/nvme0n1")
        #expect(LinuxRootDisk(engine: .hypervisor).name == "nvme0n1")
    }

    @Test(arguments: [VirtualMachineEngineKind.virtualization, .hypervisor])
    func aCreationPlanFollowsItsEngine(engine: VirtualMachineEngineKind) {
        let host = HostCapacity(
            processorCount: 10, memorySize: 32 << 30,
            virtualization: EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30)))
        let plan = LinuxCreationPlan(engine: engine, host: host)
        switch engine {
        case .hypervisor:
            #expect(plan.firmware == .edk2 && plan.console == .pl011 && !plan.setsSecureBoot)
        case .virtualization:
            #expect(plan.firmware == nil && plan.console == .virtio && plan.setsSecureBoot)
        }
    }

    // The kernel's console is the engine's own, which serial.log keeps from the second boot.
    @Test func theSeedPointsTheKernelAtTheEnginesConsole() throws {
        let seed = CloudInitSeed(
            instanceID: "i", hostname: "dev", user: "me", macAddress: mac, console: .pl011)
        let script = try #require(seed.files["user-data"])
        #expect(script.contains("console=ttyAMA0 console=tty0 systemd.tty.rows.ttyAMA0=24"))
        #expect(!script.contains("console=hvc0"))
        let framework = CloudInitSeed(instanceID: "i", hostname: "dev", user: "me", macAddress: mac)
        #expect(try #require(framework.files["user-data"]).contains("console=hvc0 console=tty0"))
    }
}
