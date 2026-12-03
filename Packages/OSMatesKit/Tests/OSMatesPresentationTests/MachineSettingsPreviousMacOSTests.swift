import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0219: on a Mac older than macOS 27, a Linux machine on Apple Virtualization keeps its 3D and Secure Boot switches
// so that they can go off, says why, and osmatesd refuses either going on.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct MachineSettingsPreviousMacOSTests {
    let store = FakeMachineStore()
    let memory = MachineSettingsMemory(suite: "com.osmates.tests.settings.\(UUID().uuidString)")

    func model(on host: HostCapacity, graphics: Bool? = nil, secureBoot: Bool? = nil) async throws
        -> MachineSettingsModel
    {
        let library = MachineLibrary.fake(store: store, host: host)
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: library,
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(10)))
        var machine = try await supervisor.createMachine(
            MachineRequest(name: "desk", image: "debian-13", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30))
        machine.display = DisplaySpec(width: 1280, height: 800)
        machine.acceleratedGraphics = graphics
        machine.secureBoot = secureBoot
        try await store.update(machine)
        let model = MachineSettingsModel(
            machine: machine.id, service: ForwardingService(supervisor),
            jobs: JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem()),
            memory: memory, requestedPane: .hardware,
            timing: MachineSettingsModel.Timing(eventWait: .milliseconds(100), retry: .milliseconds(20)))
        #expect(await model.load())
        return model
    }

    @Test func offSwitchesSayWhyAndRefuseToGoOn() async throws {
        let model = try await model(on: .fakeOnTheFloor, secureBoot: false)
        #expect(model.hasAcceleratedGraphics && model.hasSecureBoot)
        #expect(
            model.acceleratedGraphicsRefusal
                == "This Mac doesn't offer 3D acceleration on Apple Virtualization, which needs macOS 27 or later.")
        #expect(
            model.secureBootRefusal
                == "This Mac doesn't offer Secure Boot on Apple Virtualization, which needs macOS 27 or later.")

        await model.setAcceleratedGraphics(true)
        #expect(
            model.error(of: .acceleratedGraphics) as? ServiceError
                == .settingOutOfRange(AcceleratedGraphicsError.needsMacOS.description))
        await model.setSecureBoot(true)
        #expect(
            model.error(of: .secureBoot) as? ServiceError
                == .settingOutOfRange(SecureBootError.needsMacOS.description))
        #expect(!model.acceleratedGraphics && !model.secureBoot)
    }

    // A machine made on a Mac on macOS 27 keeps them on until turned off.
    @Test func onSwitchesStaySoThatTheyCanGoOff() async throws {
        let model = try await model(on: .fakeOnTheFloor, graphics: true, secureBoot: true)
        #expect(model.acceleratedGraphicsRefusal?.hasSuffix(", so the machine starts on the basic display.") == true)
        #expect(model.secureBootRefusal?.hasSuffix(" Turn it off to start the machine.") == true)

        await model.setAcceleratedGraphics(false)
        await model.setSecureBoot(false)
        #expect(!model.acceleratedGraphics && !model.secureBoot)
        #expect(model.error(of: .acceleratedGraphics) == nil && model.error(of: .secureBoot) == nil)
    }

    @Test func aMacOnMacOS27SaysNothing() async throws {
        let model = try await model(on: .fake)
        #expect(model.acceleratedGraphicsRefusal == nil && model.secureBootRefusal == nil)
        await model.setAcceleratedGraphics(true)
        #expect(model.acceleratedGraphics && model.error(of: .acceleratedGraphics) == nil)
    }
}
