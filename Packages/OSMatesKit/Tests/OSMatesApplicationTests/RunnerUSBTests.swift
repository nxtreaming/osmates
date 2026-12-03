import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The devices macOS gives OSMates, as a running machine's worker follows, attaches, remembers and refuses them
// (ADR-0191, ADR-0086 decision 17).
extension VirtualMachineRunnerTests {
    struct USBRun {
        let runner: VirtualMachineRunner
        let machine: FakeMachine
        let run: Task<Void, Never>
        let coordinator: FakeWorkerCoordinator
        let accessories: FakeUSBAccessories

        func end() async {
            machine.finish(with: .stopped)
            await run.value
        }
    }

    func usbRun(
        given: [HostUSBDevice] = [], remembered: [USBDeviceKey] = [], egress: EgressPolicy? = nil,
        sandbox: Bool = false,
        unavailable: String? = nil, macOS: HostMacOS = .everyFeature
    ) async throws -> USBRun {
        var spec = spec
        spec.usbDevices = remembered.isEmpty ? nil : remembered
        spec.egress = egress
        spec.isSandbox = sandbox ? true : nil
        let assignment = MachineAssignment(spec: spec, macOS: macOS)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let accessories = FakeUSBAccessories(given: given, unavailable: unavailable)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)], guestAgents: .success(FakeGuestAgent.packages),
            usbAccessories: accessories)
        let made = engine.machines.count
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates.last == .running }
        let machine = try #require(engine.machines.dropFirst(made).first)
        try await eventually {
            (try? await runner.usbDevices())?.availability != .notNow(.starting)
                && (accessories.isFollowed || !macOS.has(.usbPassthrough))
        }
        return USBRun(runner: runner, machine: machine, run: run, coordinator: coordinator, accessories: accessories)
    }

    static let blocked = EgressPolicy(mode: .blocked, rules: [])

    // ADR-0221: on a Mac older than macOS 27 nothing follows the devices, every listing and attach says why, and the
    // machine keeps what it remembers.
    @Test func aMacBeforeMacOS27TakesNoDeviceAndKeepsWhatItRemembers() async throws {
        let drive = FakeUSBDevices.flashDrive(registryID: 1, serial: "4C530001")
        let key = USBDeviceKey(vendorID: 0x0781, productID: 0x5581, serial: "4C530001", name: "Ultra")
        let run = try await usbRun(given: [drive], remembered: [key], macOS: .floor)

        let listing = try await run.runner.usbDevices()
        #expect(listing.availability == .needsMacOS(MacOSVersion(27)))
        #expect(listing.devices.isEmpty && listing.remembered == [USBRememberedDevice(key: key, present: false)])
        #expect(!listing.pointsToAccessoriesMenu)
        #expect(run.accessories.follows == 0)
        #expect(run.machine.usbSteps.isEmpty)
        let name = await run.runner.machineName
        await #expect(throws: ServiceError.usbNotNow(machine: name, .needsMacOS(MacOSVersion(27)))) {
            _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581"))
        }
        await run.end()
    }

    @Test func eachRunTakesTheMacOSItsAssignmentGives() async throws {
        let run = try await usbRun(macOS: .floor)
        #expect(engine.macOSOfRuns.last == .floor)
        await run.end()
    }

    @Test func listsTheGivenDevicesWithTheirSerialsWarningsAndRefusals() async throws {
        let one = FakeUSBDevices.flashDrive(registryID: 1, serial: "4C530001")
        let two = FakeUSBDevices.flashDrive(registryID: 2, serial: "4C530002")
        let run = try await usbRun(
            given: [one, two, FakeUSBDevices.webcam(), FakeUSBDevices.ethernetAdapter()], egress: Self.blocked)

        let listing = try await run.runner.usbDevices()
        #expect(listing.availability == .ready)
        #expect(
            listing.devices.map(\.label) == [
                "Ultra (serial 4C530001)", "Ultra (serial 4C530002)", "HD Pro Webcam C920", "USB 10/100/1000 LAN",
            ])
        #expect(listing.devices[2].warnings == [.isochronous])
        #expect(listing.devices[3].refusal == .networkClass(.vendorSpecific, sandbox: false))
        #expect(listing.devices.prefix(3).allSatisfy { $0.refusal == nil && !$0.attached && !$0.remembered })
        #expect(run.accessories.follows == 1)
        await run.end()
    }

    @Test func pointsToTheMenuWhileNothingIsGiven() async throws {
        let run = try await usbRun()
        let listing = try await run.runner.usbDevices()
        #expect(listing.pointsToAccessoriesMenu)
        await #expect(throws: ServiceError.noSuchUSBDevice(device: "0781:5581", given: [])) {
            _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581"))
        }
        await run.end()
    }

    @Test func anAttachRemembersTheDeviceAndRecordsIt() async throws {
        let drive = FakeUSBDevices.flashDrive()
        let run = try await usbRun(given: [drive])

        let change = try await run.runner.attachUSB(USBDeviceSelector("0781:5581"))

        #expect(run.machine.usbSteps == ["attach 1"])
        #expect(change.entry?.attached == true && change.entry?.remembered == true && change.remembered)
        #expect(change.key == USBDeviceKey(vendorID: 0x0781, productID: 0x5581, serial: "4C530001", name: "Ultra"))
        #expect(await run.runner.assignment?.spec.usbDevices == [change.key])
        #expect(run.coordinator.events.contains(.usbAttached(device: "Ultra", again: false)))
        // A second attach of a device in the machine changes nothing.
        _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581"))
        #expect(run.machine.usbSteps == ["attach 1"])
        await run.end()
    }

    @Test func aLimitedMachineRefusesANetworkAdapterByNameAndReason() async throws {
        let run = try await usbRun(given: [FakeUSBDevices.ethernetAdapter()], egress: Self.blocked)

        let refusal = ServiceError.usbDeviceRefused(
            machine: spec.name, device: "USB 10/100/1000 LAN", reason: .networkClass(.vendorSpecific, sandbox: false),
            remembered: false)
        await #expect(throws: refusal) { _ = try await run.runner.attachUSB(USBDeviceSelector("0bda:8153")) }
        #expect(run.machine.usbSteps.isEmpty)
        let words = Explanation(refusal).description
        #expect(words.contains("USB 10/100/1000 LAN") && words.contains("vendor-specific"))
        #expect(await run.runner.assignment?.spec.usbDevices == nil)
        await run.end()
    }

    @Test func aSandboxRefusesANetworkAdapterWhateverItsPolicy() async throws {
        let run = try await usbRun(given: [FakeUSBDevices.ethernetAdapter()], sandbox: true)
        await #expect(
            throws: ServiceError.usbDeviceRefused(
                machine: spec.name, device: "USB 10/100/1000 LAN",
                reason: .networkClass(.vendorSpecific, sandbox: true), remembered: false)
        ) { _ = try await run.runner.attachUSB(USBDeviceSelector("0bda:8153")) }
        // A drive is no network adapter.
        run.accessories.give(FakeUSBDevices.flashDrive())
        try await eventually { (try? await run.runner.usbDevices())?.devices.count == 2 }
        _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581"))
        #expect(run.machine.usbSteps == ["attach 1"])
        await run.end()
    }

    @Test func twoDevicesOfOneModelAreNamedByTheirSerials() async throws {
        let one = FakeUSBDevices.flashDrive(registryID: 1, serial: "4C530001")
        let two = FakeUSBDevices.flashDrive(registryID: 2, serial: "4C530002")
        let run = try await usbRun(given: [one, two])

        await #expect(throws: ServiceError.ambiguousUSBDevice(device: "0781:5581", serials: ["4C530001", "4C530002"])) {
            _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581"))
        }
        _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581", serial: "4C530002"))
        #expect(run.machine.usbSteps == ["attach 2"])
        #expect(run.coordinator.events.contains(.usbAttached(device: "Ultra (serial 4C530002)", again: false)))
        await run.end()
    }

    @Test func theFrameworksFailureNamesTheDeviceAndTheReason() async throws {
        let run = try await usbRun(given: [FakeUSBDevices.webcam()])
        run.machine.usbAttachFailure = USBAttachFailure.refused(
            "A USB passthrough device with isochronous endpoints is not supported")

        let failure = ServiceError.usbDeviceNotAttached(
            machine: spec.name, device: "HD Pro Webcam C920",
            reason: .refused("A USB passthrough device with isochronous endpoints is not supported"))
        await #expect(throws: failure) { _ = try await run.runner.attachUSB(USBDeviceSelector("046d:082d")) }
        let words = Explanation(failure).description
        #expect(words.contains("HD Pro Webcam C920") && words.contains("isochronous endpoints is not supported"))
        #expect(await run.runner.assignment?.spec.usbDevices == nil, "a failed attach remembers nothing")

        run.machine.usbAttachFailure = USBAttachFailure.inUse
        await #expect(
            throws: ServiceError.usbDeviceNotAttached(machine: spec.name, device: "HD Pro Webcam C920", reason: .inUse)
        ) { _ = try await run.runner.attachUSB(USBDeviceSelector("046d:082d")) }
        #expect(
            Explanation(ServiceError.usbDeviceNotAttached(machine: "m", device: "d", reason: .inUse)).kind == .temporary
        )
        await run.end()
    }

    @Test func aRememberedDeviceGoesInAgainWhenItComesBack() async throws {
        let drive = FakeUSBDevices.flashDrive()
        var key = drive.key
        key.name = "Ultra"
        let run = try await usbRun(remembered: [key])

        run.accessories.give(drive)
        try await eventually { run.machine.usbSteps == ["attach 1"] }
        try await eventually { run.coordinator.events.contains(.usbAttached(device: "Ultra", again: true)) }
        #expect(try await run.runner.usbDevices().remembered == [USBRememberedDevice(key: key, present: true)])

        run.accessories.takeBack(1)
        try await eventually { run.coordinator.events.contains(.usbDetached(device: "Ultra", reason: .unplugged)) }
        #expect(try await run.runner.usbDevices().remembered == [USBRememberedDevice(key: key, present: false)])
        // The machine still remembers it, and takes it again.
        run.accessories.give(drive)
        try await eventually { run.machine.usbSteps.filter { $0 == "attach 1" }.count == 2 }
        await run.end()
    }

    @Test func aRememberedDeviceGivenAtTheStartGoesInAtOnce() async throws {
        let drive = FakeUSBDevices.flashDrive()
        let run = try await usbRun(given: [drive], remembered: [drive.key])
        try await eventually { run.machine.usbSteps == ["attach 1"] }
        await run.end()
    }

    @Test func aRememberedDeviceALimitedMachineRefusesIsAnEventWithTheReason() async throws {
        let adapter = FakeUSBDevices.ethernetAdapter()
        let run = try await usbRun(given: [adapter], remembered: [adapter.key], egress: Self.blocked)
        let reason = USBRefusal.networkClass(.vendorSpecific, sandbox: false).reason
        try await eventually {
            run.coordinator.events.contains(.usbNotAttached(device: "USB 10/100/1000 LAN", reason: reason))
        }
        #expect(run.machine.usbSteps.isEmpty)
        await run.end()
    }

    @Test func aPolicyThatLimitsTheNetworkTakesANetworkAdapterOut() async throws {
        let run = try await usbRun(given: [FakeUSBDevices.ethernetAdapter(), FakeUSBDevices.flashDrive()])
        _ = try await run.runner.attachUSB(USBDeviceSelector("0bda:8153"))
        _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581"))

        try await run.runner.apply(.egress(.mode(.blocked)))

        #expect(run.machine.usbSteps == ["attach 4", "attach 1", "detach 4"])
        #expect(run.coordinator.events.contains(.usbDetached(device: "USB 10/100/1000 LAN", reason: .policy)))
        let listing = try await run.runner.usbDevices()
        #expect(listing.devices.first { $0.device.registryID == 1 }?.attached == true)
        await run.end()
    }

    // An engine that reads every configuration of a device refuses those macOS does not report.
    @Test func theEngineIsHeldToThePolicyOverEveryConfiguration() async throws {
        let run = try await usbRun(given: [FakeUSBDevices.flashDrive()])
        #expect(run.machine.usbLimit == nil)
        run.machine.usbOtherClasses = [1: [.massStorage, .communications]]
        _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581"))

        try await run.runner.apply(.egress(.mode(.blocked)))

        #expect(run.machine.usbLimit == USBNetworkLimit(egress: .blocked, sandbox: false))
        #expect(run.machine.usbSteps == ["attach 1", "detach 1"])
        #expect(run.coordinator.events.contains(.usbDetached(device: "Ultra", reason: .policy)))
        await #expect(
            throws: ServiceError.usbDeviceRefused(
                machine: spec.name, device: "Ultra", reason: .networkClass(.communications, sandbox: false),
                remembered: false)
        ) { _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581")) }
        await run.end()
    }

    @Test func aNetworkAdapterThatStaysInTurnsOffAMachineItsPolicyNowLimits() async throws {
        let run = try await usbRun(given: [FakeUSBDevices.ethernetAdapter()])
        _ = try await run.runner.attachUSB(USBDeviceSelector("0bda:8153"))
        let failure = USBAttachFailure.refused("the device did not answer")
        run.machine.usbDetachFailure = failure

        try await run.runner.apply(.egress(.mode(.blocked)))
        await run.run.value

        #expect(run.machine.stops == 1)
        let detail = VirtualMachineRunner.usbStayed(
            "USB 10/100/1000 LAN", refusal: .networkClass(.vendorSpecific, sandbox: false), error: failure)
        #expect(run.coordinator.reports.last == .init(state: .failed, detail: detail))
        #expect(detail.contains("the device did not answer") && detail.contains("vendor-specific"))
        #expect(!run.coordinator.events.contains(.usbDetached(device: "USB 10/100/1000 LAN", reason: .policy)))
    }

    @Test func aDetachThatFailsKeepsTheDeviceAttachedAndRemembered() async throws {
        let run = try await usbRun(given: [FakeUSBDevices.flashDrive()])
        _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581"))
        run.machine.usbDetachFailure = USBAttachFailure.refused("the device did not answer")

        await #expect(throws: ServiceError.self) { _ = try await run.runner.detachUSB(USBDeviceSelector("0781:5581")) }

        let listing = try await run.runner.usbDevices()
        #expect(listing.devices.first?.attached == true && listing.devices.first?.remembered == true)
        #expect(await run.runner.savedMemoryRefusal() == .usbDevicesAttached(["Ultra"]))
        run.machine.usbDetachFailure = nil
        _ = try await run.runner.detachUSB(USBDeviceSelector("0781:5581"))
        #expect(run.machine.usbSteps == ["attach 1", "detach 1"])
        await run.end()
    }

    @Test func aDetachTakesTheDeviceOutAndForgetsIt() async throws {
        let run = try await usbRun(given: [FakeUSBDevices.flashDrive()])
        _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581"))

        let change = try await run.runner.detachUSB(USBDeviceSelector("0781:5581"))

        #expect(run.machine.usbSteps == ["attach 1", "detach 1"])
        #expect(change.entry?.attached == false && !change.remembered)
        #expect(await run.runner.assignment?.spec.usbDevices == nil)
        #expect(run.coordinator.events.contains(.usbDetached(device: "Ultra", reason: .asked)))
        await #expect(
            throws: ServiceError.usbDeviceNotRemembered(machine: spec.name, device: "0781:5581", remembered: [])
        ) { _ = try await run.runner.detachUSB(USBDeviceSelector("0781:5581")) }
        await run.end()
    }

    @Test func aDetachOfARememberedDeviceThatIsAwayOnlyForgetsIt() async throws {
        let key = USBDeviceKey(vendorID: 0x1050, productID: 0x0407, name: "YubiKey OTP+FIDO+CCID")
        let run = try await usbRun(remembered: [key])

        let change = try await run.runner.detachUSB(USBDeviceSelector("1050:0407"))

        #expect(change.entry == nil && change.key == key)
        #expect(run.machine.usbSteps.isEmpty)
        #expect(await run.runner.assignment?.spec.usbDevices == nil)
        await run.end()
    }

    @Test func aDeviceTheFrameworkLetGoOfIsRecordedOnce() async throws {
        let run = try await usbRun(given: [FakeUSBDevices.flashDrive()])
        _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581"))

        run.machine.unplugUSB(1)
        try await eventually { run.coordinator.events.contains(.usbDetached(device: "Ultra", reason: .unplugged)) }
        run.accessories.takeBack(1)
        try await eventually { (try? await run.runner.usbDevices())?.devices.isEmpty == true }
        #expect(run.coordinator.events.filter { $0 == .usbDetached(device: "Ultra", reason: .unplugged) }.count == 1)
        await run.end()
    }

    @Test func noMemoryIsSavedWhileADeviceIsAttached() async throws {
        let run = try await usbRun(given: [FakeUSBDevices.flashDrive()])
        _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581"))

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        await #expect(throws: ServiceError.self) {
            _ = try await run.runner.snapshot(into: folder, includingMemory: true)
        }
        #expect(await run.runner.savedMemoryRefusal() == .usbDevicesAttached(["Ultra"]))
        #expect(SavedMemoryRefusal.usbDevicesAttached(["Ultra"]).description.contains("detach them first"))

        _ = try await run.runner.detachUSB(USBDeviceSelector("0781:5581"))
        #expect(await run.runner.savedMemoryRefusal() == nil)
        await run.end()
    }

    @Test func aRunWithoutTheControllerRemembersTheDeviceForTheNextStart() async throws {
        let run = try await usbRun(given: [FakeUSBDevices.flashDrive()])
        run.machine.usbRefusalValue = .noController

        await #expect(
            throws: ServiceError.usbDeviceRefused(
                machine: spec.name, device: "Ultra", reason: .noController, remembered: true)
        ) { _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581")) }
        #expect(await run.runner.assignment?.spec.usbDevices?.map(\.hexID) == ["0781:5581"])
        #expect(try await run.runner.usbDevices().availability == .refused(.noController))
        #expect(run.machine.usbSteps.isEmpty)
        await run.end()
    }

    @Test func aSourceMacOSRefusedSaysWhy() async throws {
        let run = try await usbRun(unavailable: "macOS's accessory service did not answer: no entitlement")
        #expect(
            try await run.runner.usbDevices().availability
                == .unavailable("macOS's accessory service did not answer: no entitlement"))
        await #expect(
            throws: ServiceError.usbNotNow(
                machine: spec.name, .unavailable("macOS's accessory service did not answer: no entitlement"))
        ) { _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581")) }
        await run.end()
    }

    @Test func aPausedMachineTakesNoDevice() async throws {
        let run = try await usbRun(given: [FakeUSBDevices.flashDrive()])
        try await run.runner.pause()
        try await eventually { (try? await run.runner.usbDevices())?.availability == .notNow(.paused) }
        await #expect(throws: ServiceError.usbNotNow(machine: spec.name, .notNow(.paused))) {
            _ = try await run.runner.attachUSB(USBDeviceSelector("0781:5581"))
        }
        #expect(run.machine.usbSteps.isEmpty)
        await run.end()
    }
}
