import Foundation
import OSMatesDomain
import Testing

@Suite struct CameraSettingsTests {
    static func machine(
        _ system: GuestOperatingSystem, engine: VirtualMachineEngineKind? = nil, camera: CameraSettings? = nil
    ) -> MachineConfiguration {
        MachineConfiguration(
            name: "vm", operatingSystem: system, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, network: nil,
            account: GuestAccount(user: "dat"), engine: engine, camera: camera)
    }

    static func spec(of machine: MachineConfiguration) -> VirtualMachineSpec {
        machine.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id))
    }

    // Off until the person turns it on; turned on and back, config.json holds nothing again.
    @Test func turnsOnAndOffAtOnceOnTheEngine() throws {
        var machine = Self.machine(.windows)
        var spec = Self.spec(of: machine)
        #expect(machine.takesCamera && spec.takesCamera)
        #expect(spec.camera == .off)
        for change in [MachineSettingChange.cameraDevice("FaceTime HD Camera"), .camera(true)] {
            #expect(change.timing == .live)
            try change.validate(for: spec)
            change.apply(to: &machine)
            change.apply(to: &spec)
        }
        #expect(machine.camera == CameraSettings(on: true, device: "FaceTime HD Camera"))
        #expect(spec.camera == machine.camera)
        for change in [MachineSettingChange.camera(false), .cameraDevice(nil)] {
            change.apply(to: &machine)
        }
        #expect(machine.camera == nil)
        #expect(MachineSettingChange.camera(true).description == "camera on")
        #expect(MachineSettingChange.cameraDevice(nil).description == "camera macOS's preferred")
    }

    @Test func linuxOnTheEngineHasOneAndVirtualizationNone() throws {
        #expect(Self.spec(of: Self.machine(.linux, engine: .hypervisor)).takesCamera)
        for machine in [Self.machine(.linux), Self.machine(.macOS)] {
            let spec = Self.spec(of: machine)
            #expect(!spec.takesCamera && spec.camera == nil)
            #expect(throws: CameraError.notOnThisMachine) { try MachineSettingChange.camera(true).validate(for: spec) }
            #expect(throws: CameraError.notOnThisMachine) {
                try MachineSettingChange.cameraDevice("x").validate(for: spec)
            }
        }
    }

    @Test func refusesANameNoCameraHas() {
        let spec = Self.spec(of: Self.machine(.windows))
        for name in ["", String(repeating: "a", count: 257), "a\u{7}b"] {
            #expect(throws: CameraError.invalidDevice) {
                try MachineSettingChange.cameraDevice(name).validate(for: spec)
            }
        }
    }

    @Test func roundTripsInConfigJSON() throws {
        let machine = Self.machine(.windows, camera: CameraSettings(on: true, device: "0x1420000005ac8600"))
        let decoded = try JSONDecoder().decode(MachineConfiguration.self, from: JSONEncoder().encode(machine))
        #expect(decoded.camera == machine.camera)
    }

    @Test func agentsReadNoMacCamera() {
        let status = CameraStatus(
            settings: CameraSettings(on: true, device: "Desk View Camera"), state: .live, device: "Desk View Camera")
        #expect(status.withoutMacDevices.settings.device == nil && status.withoutMacDevices.device == nil)
        #expect(status.withoutMacDevices.state == .live)
    }

    // A setting the engine has, which the creator names and `vm info` gives a line of its own.
    @Test func isASettingOfTheEngineTable() {
        #expect(VirtualMachineEngineKind.hypervisor.takesCamera(.windows))
        #expect(VirtualMachineEngineKind.hypervisor.takesCamera(.linux))
        #expect(!VirtualMachineEngineKind.virtualization.takesCamera(.linux))
        #expect(MachineCapability.camera.isSetting)
        #expect(!Self.machine(.windows).engineFacts.has.contains(.camera))
        var spec = Self.spec(of: Self.machine(.windows))
        spec.camera = CameraSettings(on: true)
        #expect(spec.engineFacts.has.contains(.camera))
    }
}

@Suite struct CameraPolicyTests {
    static let start = Duration.seconds(100)

    @Test func turningItOnAsksOnceWhileMacOSHasNotAnswered() {
        var policy = CameraPolicy(setting: false, access: .undetermined)
        #expect(policy.state(at: Self.start) == .off)
        let asks = policy.set(true)
        #expect(asks)
        #expect(policy.state(at: Self.start) == .asking)
        let asksAgain = policy.guestReads(at: Self.start)
        #expect(!asksAgain)
        policy.answered(.granted)
        #expect(policy.state(at: Self.start) == .live)
        let off = policy.set(false)
        let on = policy.set(true)
        #expect(!off && !on)
    }

    @Test func aMachineStartedWithItOnAsksAtTheFirstStream() {
        var policy = CameraPolicy(setting: true, access: .undetermined)
        #expect(policy.state(at: Self.start) == .idle)
        let first = policy.guestReads(at: Self.start)
        let second = policy.guestReads(at: Self.start)
        #expect(first && !second)
    }

    @Test func aRefusalIsKept() {
        var policy = CameraPolicy(setting: true, access: .undetermined)
        _ = policy.guestReads(at: Self.start)
        policy.answered(.denied)
        #expect(policy.state(at: Self.start) == .denied)
        #expect(!policy.captures(at: Self.start))
        #expect(!policy.retries(at: Self.start + .seconds(5)))
    }

    @Test func anAgentHoldsItAndIsNeverAsked() {
        var policy = CameraPolicy(setting: true, access: .undetermined, agentDrives: true)
        let whileHeld = policy.guestReads(at: Self.start)
        #expect(!whileHeld)
        #expect(policy.state(at: Self.start) == .heldForAgent)
        // The person takes control while the guest streams: macOS is asked then.
        let onRelease = policy.setAgentDrives(false, at: Self.start)
        #expect(onRelease)
        policy.answered(.granted)
        let again = policy.setAgentDrives(true, at: Self.start)
        #expect(!again)
        #expect(!policy.captures(at: Self.start))
    }

    @Test func itLingersAfterTheLastReadAndStopsWithTheStream() {
        var policy = CameraPolicy(setting: true, access: .granted)
        _ = policy.guestReads(at: Self.start)
        #expect(policy.captures(at: Self.start + .milliseconds(1999)))
        #expect(!policy.captures(at: Self.start + CameraPolicy.linger))
        _ = policy.guestReads(at: Self.start)
        policy.guestStopped()
        #expect(policy.state(at: Self.start) == .idle)
    }

    @Test func aFailedStartIsTriedAgainASecondLaterWhileTheGuestStreams() {
        var policy = CameraPolicy(setting: true, access: .granted)
        _ = policy.guestReads(at: Self.start)
        policy.cameraFailed(at: Self.start)
        #expect(policy.state(at: Self.start) == .unavailable)
        #expect(!policy.retries(at: Self.start + .milliseconds(999)))
        _ = policy.guestReads(at: Self.start + .milliseconds(1500))
        #expect(policy.retries(at: Self.start + .milliseconds(1500)))
        policy.cameraStarted()
        #expect(policy.state(at: Self.start + .milliseconds(1500)) == .live)
        // Another camera of the Mac's is tried afresh.
        policy.cameraFailed(at: Self.start)
        policy.deviceChanged()
        #expect(policy.state(at: Self.start + .milliseconds(1500)) == .live)
    }
}
