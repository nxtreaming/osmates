import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// ADR-0193: each boot of a Windows machine with a virtio GPU, before the agent serves, the accelerated GPU gets the
// Windows 3D driver package on its device alone, a start on the 2D GPU takes the package away, and TdrDebugMode goes
// back to Windows' default.
@Suite(.timeLimit(.minutes(1))) struct RunnerWindowsGraphicsDriverTests {
    let engine = FakeEngine()
    let files = FakeWindowsDriverFiles()
    let package = FakeWindowsDriverFiles.graphicsDriver
    let logged = Locked<[String]>([])

    static let accelerated = #"PCI\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_02\3&11583659&0&18"#
    static let standard = #"PCI\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_01\3&11583659&0&18"#
    static let viogpudo = "100.103.104.30200"
    static let version = "100.6.101.58000"

    static func spec() -> VirtualMachineSpec {
        VirtualMachineSpec(
            name: "win", cpuCount: 4, memorySize: 4 << 30,
            boot: .firmware(
                FirmwareBoot(
                    code: URL(filePath: "/win/firmware.fd"), variables: URL(filePath: "/win/nvram.bin"),
                    processor: .standard)),
            disks: [DiskSpec(image: URL(filePath: "/win/disk.img"))],
            network: .nat(macAddress: .randomLocallyAdministered()), display: DisplaySpec(width: 1920, height: 1200),
            guestSystem: .windows, acceleratedGraphics: true)
    }

    // Each command line that holds a key exits with its code; any other exits 0.
    static func exits(_ codes: [String: Int32]) -> FakeGuestAgent.Responder {
        { command in
            let line = command.arguments.joined(separator: " ")
            return GuestCommandResult(exitCode: codes.first { line.contains($0.key) }?.value ?? 0)
        }
    }

    func running(
        _ gpu: VirtioGPUKind?, devices: [GuestDeviceDriver], codes: [String: Int32] = [:],
        package: WindowsGraphicsDriver? = nil, spec: VirtualMachineSpec = RunnerWindowsGraphicsDriverTests.spec(),
        prepare: @escaping @Sendable (FakeGuestAgent) -> Void = { _ in }
    ) async throws -> (machine: FakeMachine, coordinator: FakeWorkerCoordinator, run: Task<Void, Never>) {
        engine.virtioGPU = gpu
        engine.prepareGuest = { guest in
            guest.identity = FakeGuestAgent.identity(system: .windows)
            guest.responder = Self.exits(codes)
            guest.devices = devices
            prepare(guest)
        }
        let assignment = MachineAssignment(spec: spec)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let timing = VirtualMachineRunner.Timing(
            guestAgentWait: .seconds(5), heartbeatInterval: .milliseconds(20), heartbeatTimeout: .milliseconds(200),
            agentLostAfter: .seconds(10), unresponsiveAfter: .seconds(20), pasteWait: .milliseconds(100),
            driverRemovalRetryEvery: .milliseconds(10), gpuDrawsAfterLogin: .seconds(30))
        let logged = logged
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)], timing: timing, guestAgents: .success(FakeGuestAgent.packages),
            log: { line in logged.withLock { $0.append(line) } }, windowsDriverFiles: files,
            driverSet: FakeWindowsDriverFiles.set, graphicsDriver: package ?? self.package)
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.last)
        return (machine, coordinator, run)
    }

    func stop(_ machine: FakeMachine, _ run: Task<Void, Never>) async throws {
        machine.finish(with: .stopped)
        try await value(of: run)
    }

    func connected(_ coordinator: FakeWorkerCoordinator) async throws {
        try await eventually { coordinator.events.contains { if case .agentConnected = $0 { true } else { false } } }
    }

    static func started(_ machine: FakeMachine) -> [String] {
        machine.guest.journal.filter { $0.hasPrefix("start ") }
    }

    static let resetsTimeouts =
        #"reg.exe delete HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers /v TdrDebugMode /f"#

    // Staged by digest, unpacked by Windows' tar, installed on the accelerated GPU's hardware ID, then TdrDebugMode
    // goes and the staging folder with it, all before the agent is announced.
    @Test func installsThePackageOnTheAcceleratedGPUAlone() async throws {
        let devices = [
            GuestDeviceDriver(instance: Self.accelerated, present: true, inf: "oem0.inf", version: Self.viogpudo),
            GuestDeviceDriver(instance: Self.standard, present: false, inf: "oem0.inf", version: Self.viogpudo),
        ]
        let (machine, coordinator, run) = try await running(.accelerated, devices: devices)
        try await connected(coordinator)

        let journal = machine.guest.journal
        let write = journal.firstIndex { $0.hasPrefix("write \(package.stagedFile) 0") }
        let digest = journal.firstIndex { $0 == "digest \(package.stagedFile)" }
        let unpack = journal.firstIndex { $0.contains(#"System32\tar.exe -x -f "#) }
        let reset = journal.firstIndex { $0.contains(Self.resetsTimeouts) }
        let clean = journal.firstIndex { $0.contains("rmdir /s /q \(package.stagingFolder)") }
        #expect(write != nil && digest != nil && unpack != nil && reset != nil && clean != nil, "\(journal)")
        #expect(write! < digest! && digest! < unpack! && unpack! < reset! && reset! < clean!, "\(journal)")
        #expect(
            machine.guest.driverInstalls == ["\(package.stagedSetupFile) on \(WindowsGraphicsDriver.acceleratedGPUID)"])
        #expect(files.reads == [package.file.description])
        #expect(
            machine.guest.devices == [
                GuestDeviceDriver(instance: Self.accelerated, present: true, inf: "oem9.inf", version: Self.version),
                GuestDeviceDriver(instance: Self.standard, present: false, inf: "oem0.inf", version: Self.viogpudo),
            ], "the 2D GPU's instance keeps viogpudo")
        for command in machine.guest.commands {
            #expect(command.arguments[0].hasPrefix(#"C:\Windows\System32\"#), "\(command.arguments)")
            #expect(command.environment == WindowsGuestTool.environment && command.user == nil)
        }
        #expect(logged.value.contains { $0.contains("is installed on the accelerated GPU") })
        try await stop(machine, run)
    }

    // Every boot checks again: the package stays, and TdrDebugMode, which a reinstall by Windows writes again, goes.
    @Test func eachBootKeepsThePackageAndResetsTheTimeouts() async throws {
        let devices = [
            GuestDeviceDriver(instance: Self.accelerated, present: true, inf: "oem4.inf", version: Self.version)
        ]
        let (machine, coordinator, run) = try await running(.accelerated, devices: devices)
        try await connected(coordinator)
        #expect(Self.started(machine).filter { $0.contains(Self.resetsTimeouts) }.count == 1)

        machine.guest.restartAgent()
        machine.emit(.restarted(lastScreen: nil))
        try await eventually { machine.guestAgentConnections >= 2 }
        try await eventually { Self.started(machine).filter { $0.contains(Self.resetsTimeouts) }.count == 2 }

        #expect(machine.guest.deviceDriverReads == 2)
        #expect(machine.guest.driverInstalls.isEmpty)
        #expect(!machine.guest.journal.contains { $0.hasPrefix("write ") })
        try await stop(machine, run)
    }

    #if DEBUG
        // ADR-0193 point 11: a Debug build's clone with Secure Boot off runs its developer's test-signed driver, so no
        // boot installs the package over it, removes anything or resets TdrDebugMode, on either GPU.
        @Test func aCloneWithItsOwnGraphicsDriverIsLeftAlone() async throws {
            var spec = Self.spec()
            spec.ownGraphicsDriver = true
            let own = GuestDeviceDriver(instance: Self.accelerated, present: true, inf: "oem5.inf", version: "1.0.0.1")
            let shipped = GuestDeviceDriver(
                instance: Self.standard, present: true, inf: "oem4.inf", version: Self.version)
            let cases: [(VirtioGPUKind, [GuestDeviceDriver])] = [(.accelerated, [own]), (.standard, [shipped])]
            for (gpu, devices) in cases {
                logged.withLock { $0 = [] }
                let (machine, coordinator, run) = try await running(
                    gpu, devices: devices, spec: spec, prepare: Self.publishes("oem4.inf"))
                try await connected(coordinator)
                #expect(machine.guest.deviceDriverReads == 0, "\(gpu)")
                #expect(machine.guest.driverInstalls.isEmpty, "\(gpu)")
                #expect(!machine.guest.journal.contains { $0.hasPrefix("write ") }, "\(gpu)")
                let tools = ["pnputil.exe", "reg.exe", "tar.exe"]
                #expect(!Self.started(machine).contains { line in tools.contains { line.contains($0) } }, "\(gpu)")
                #expect(machine.guest.devices == devices, "\(gpu)")
                #expect(logged.value.contains { $0.contains("leaves the GPU's driver as it is") }, "\(gpu)")
                try await stop(machine, run)
            }
        }
    #endif

    // A reconnection within one boot checks nothing again.
    @Test func oneCheckABoot() async throws {
        let devices = [
            GuestDeviceDriver(instance: Self.accelerated, present: true, inf: "oem4.inf", version: Self.version)
        ]
        let (machine, coordinator, run) = try await running(.accelerated, devices: devices)
        try await connected(coordinator)

        machine.guest.restartAgent()
        try await eventually { machine.guestAgentConnections >= 2 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(machine.guest.deviceDriverReads == 1)
        try await stop(machine, run)
    }

    static func publishes(_ inf: String) -> @Sendable (FakeGuestAgent) -> Void {
        { guest in
            guest[file: WindowsGraphicsDriver.publishedSetupFile(inf)] = FakeWindowsDriverFiles.publishedSetupFile
        }
    }

    // Round 0's code 43: a start with 3D off finds the package on the 2D GPU too. pnputil takes it off every device
    // and out of the store, and viogpudo drives the 2D GPU again.
    @Test func theTwoDimensionalGPURemovesThePackage() async throws {
        let devices = [
            GuestDeviceDriver(instance: Self.accelerated, present: false, inf: "oem4.inf", version: Self.version),
            GuestDeviceDriver(
                instance: Self.standard, present: true, inf: "oem4.inf", version: Self.version, problem: 43),
        ]
        let (machine, coordinator, run) = try await running(
            .standard, devices: devices, prepare: Self.publishes("oem4.inf"))
        try await connected(coordinator)
        #expect(machine.guest.journal.contains("digest \(WindowsGraphicsDriver.publishedSetupFile("oem4.inf"))"))

        #expect(
            Self.started(machine).filter { $0.contains("pnputil.exe /delete-driver oem4.inf /uninstall") }.count == 1)
        #expect(machine.guest.driverInstalls.isEmpty)
        #expect(!Self.started(machine).contains { $0.contains("TdrDebugMode") })
        #expect(logged.value.contains { $0.contains("oem4.inf is removed") })
        try await stop(machine, run)
    }

    // Windows refuses the delete as in use while it restarts the 2D GPU on viogpudo: tried again, at most 10 times.
    @Test func theDeleteIsTriedAgainWhileWindowsHoldsIt() async throws {
        let devices = [
            GuestDeviceDriver(instance: Self.accelerated, present: false, inf: "oem4.inf", version: Self.version),
            GuestDeviceDriver(instance: Self.standard, present: true, inf: "oem0.inf", version: Self.viogpudo),
        ]
        let held = VirtualMachineRunner.infInUseByDevices
        for (inUse, removed) in [(2, true), (Int.max, false)] {
            logged.withLock { $0 = [] }
            let deletes = Locked(0)
            let (machine, coordinator, run) = try await running(.standard, devices: devices) { guest in
                Self.publishes("oem4.inf")(guest)
                guest.responder = { command in
                    guard command.arguments.joined(separator: " ").contains("/delete-driver oem4.inf") else {
                        return GuestCommandResult(exitCode: 0)
                    }
                    let tried = deletes.withLock { count in
                        count += 1
                        return count
                    }
                    return GuestCommandResult(exitCode: tried <= inUse ? held : 0)
                }
            }
            try await connected(coordinator)

            let tries = removed ? 3 : VirtualMachineRunner.removalTries
            #expect(
                Self.started(machine).filter { $0.contains("pnputil.exe /delete-driver oem4.inf /uninstall") }.count
                    == tries)
            #expect(logged.value.contains { $0.contains(removed ? "oem4.inf is removed" : "oem4.inf was not removed") })
            try await stop(machine, run)
        }
    }

    // An absent device keeps a freed INF name, which another package may have taken: only the package's bytes go.
    @Test func aNameAnotherPackageTookIsLeftAlone() async throws {
        let devices = [
            GuestDeviceDriver(instance: Self.accelerated, present: false, inf: "oem3.inf", version: Self.version),
            GuestDeviceDriver(instance: Self.standard, present: true, inf: "oem0.inf", version: Self.viogpudo),
        ]
        for other in [Data("[Version]\r\nClass=Printer\r\n".utf8), nil] {
            let (machine, coordinator, run) = try await running(.standard, devices: devices) { guest in
                guest[file: WindowsGraphicsDriver.publishedSetupFile("oem3.inf")] = other
            }
            try await connected(coordinator)

            #expect(machine.guest.journal.contains("digest \(WindowsGraphicsDriver.publishedSetupFile("oem3.inf"))"))
            #expect(Self.started(machine).isEmpty, "\(Self.started(machine))")
            #expect(!logged.value.contains { $0.contains("Windows 3D driver") })
            try await stop(machine, run)
        }
    }

    @Test func viogpudoOnTheTwoDimensionalGPUIsLeftAlone() async throws {
        let devices = [
            GuestDeviceDriver(instance: Self.standard, present: true, inf: "oem0.inf", version: Self.viogpudo)
        ]
        let (machine, coordinator, run) = try await running(.standard, devices: devices)
        try await connected(coordinator)

        #expect(machine.guest.deviceDriverReads == 1)
        #expect(Self.started(machine).isEmpty && machine.guest.driverInstalls.isEmpty)
        try await stop(machine, run)
    }

    // Windows refuses the package, or the agent cannot list the drivers: the machine runs on viogpudo, and the agent
    // serves as before.
    @Test func aRefusalLeavesTheMachineOnViogpudo() async throws {
        let devices = [
            GuestDeviceDriver(instance: Self.accelerated, present: true, inf: "oem0.inf", version: Self.viogpudo)
        ]
        let (machine, coordinator, run) = try await running(.accelerated, devices: devices) { guest in
            guest.failDriverInstall(with: .guestRequestFailed("UpdateDriverForPlugAndPlayDevices: access denied"))
        }
        try await connected(coordinator)

        #expect(Self.started(machine).contains { $0.contains("rmdir /s /q \(package.stagingFolder)") })
        #expect(!Self.started(machine).contains { $0.contains("TdrDebugMode") })
        #expect(logged.value.contains { $0.contains("was not installed: Windows refused it") })
        try await stop(machine, run)

        let (other, otherCoordinator, otherRun) = try await running(.accelerated, devices: devices) { guest in
            guest.failDeviceDrivers(with: .guestRequestFailed("the configuration manager answered 13"))
        }
        try await connected(otherCoordinator)
        #expect(Self.started(other).isEmpty && other.guest.driverInstalls.isEmpty)
        try await stop(other, otherRun)
    }

    // A file whose SHA-256 is not the package's is never handed on.
    @Test func aChangedPackageIsNotInstalled() async throws {
        var changed = package
        changed.file.sha256 = String(repeating: "0", count: 64)
        let devices = [
            GuestDeviceDriver(instance: Self.accelerated, present: true, inf: "oem0.inf", version: Self.viogpudo)
        ]
        let (machine, coordinator, run) = try await running(.accelerated, devices: devices, package: changed)
        try await connected(coordinator)

        #expect(machine.guest.driverInstalls.isEmpty)
        #expect(!machine.guest.journal.contains { $0.hasPrefix("write ") })
        #expect(logged.value.contains { $0.contains("was not installed: The app's viogpu3d/") })
        try await stop(machine, run)
    }

    // No GPU, as on the basic display, has nothing to check.
    @Test func noGPUNoCheck() async throws {
        let (machine, coordinator, run) = try await running(nil, devices: [])
        try await connected(coordinator)
        #expect(machine.guest.deviceDriverReads == 0)
        try await stop(machine, run)
    }
}
