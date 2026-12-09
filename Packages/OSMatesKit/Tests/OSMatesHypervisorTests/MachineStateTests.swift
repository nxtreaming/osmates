import Darwin
import Foundation
import Hypervisor
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

// ADR-0064: what a machine saves beside its memory, and what a restore checks it against.
@Suite struct MachineStateTests {
    @Test func roundTripsThroughABinaryPropertyList() throws {
        let state = SavedStates.state()
        let data = try state.encoded()

        #expect(data.starts(with: Data("bplist00".utf8)))
        #expect(try MachineState.decoded(from: data) == state)
    }

    @Test func isWrittenForTheUserOnly() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-state-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "machine.plist")

        try SavedStates.state().write(to: file)

        #expect(try MachineState.read(from: file) == SavedStates.state())
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    @Test func refusesADamagedFile() {
        #expect(throws: HypervisorError.self) {
            try MachineState.decoded(from: Data("bplist00 not a property list".utf8))
        }
    }

    @Test func fitsTheMachineItWasSavedFrom() {
        #expect(SavedStates.state().problems(on: SavedStates.host()).isEmpty)
    }

    // ADR-0093 point 12: before 1.0 another engine's state is another format, whatever it decodes as.
    @Test func anotherEngineRevisionIsAnotherFormat() {
        var state = SavedStates.state()
        state.engineRevision = "1a2b3c4d5e6f7a8b9c0d"
        var host = SavedStates.host()
        host.engineRevision = "0f9e8d7c6b5a4f3e2d1c"

        #expect(
            state.problems(on: host) == [
                "it was saved by engine revision 1a2b3c4d5e6f, and this build runs engine revision 0f9e8d7c6b5a"
            ])
        #expect(state.formatProblem(engineRevision: nil) != nil, "a build without a revision is another engine")
        host.engineRevision = state.engineRevision
        #expect(state.problems(on: host).isEmpty)
        #expect(state.formatProblem(engineRevision: state.engineRevision) == nil)
    }

    @Test func refusesAnotherFormat() {
        var state = SavedStates.state()
        state.format = MachineState.currentFormat + 1

        #expect(
            state.problems(on: SavedStates.host()) == [
                "it was saved in format \(MachineState.currentFormat + 1), and this build reads format "
                    + "\(MachineState.currentFormat)"
            ])
    }

    @Test(arguments: ["MIDR_EL1", "CTR_EL0", "CLIDR_EL1", "DCZID_EL0"])
    func refusesAnotherCPUModel(_ register: String) {
        var host = SavedStates.host()
        switch register {
        case "MIDR_EL1": host.processor.midr += 0x10
        case "CTR_EL0": host.processor.cacheType ^= 1 << 16
        case "CLIDR_EL1": host.processor.cacheLevels ^= 1
        default: host.processor.zeroBlock += 1
        }

        let problems = SavedStates.state().problems(on: host)

        #expect(problems.count == 1)
        #expect(problems.first?.hasPrefix("\(register) is ") == true, "\(problems)")
    }

    @Test func refusesAFeatureTheHostLacks() {
        var host = SavedStates.host()
        // ID_AA64ISAR0_EL1.AES, bits 7:4, at 1 instead of 2.
        host.processor.features["ID_AA64ISAR0_EL1"] = 0x0221_1001_1121_0110

        #expect(
            SavedStates.state().problems(on: host) == [
                "ID_AA64ISAR0_EL1 bits 7:4 are 2 in the saved state and 1 here"
            ])
    }

    @Test func acceptsAFeatureTheHostAdded() {
        var host = SavedStates.host()
        host.processor.features["ID_AA64ISAR0_EL1"] = 0x1221_1001_1121_0120
        host.processor.features["ID_AA64ISAR2_EL1"] = 0x11

        #expect(SavedStates.state().problems(on: host).isEmpty)
    }

    // ID_AA64PFR0_EL1.FP, bits 19:16, is signed: 0xF means no floating point, below 0.
    @Test func comparesSignedFieldsAsSigned() {
        var state = SavedStates.state()
        var host = SavedStates.host()
        state.processor.features["ID_AA64PFR0_EL1"] = 0x0001_0000_1100_1111
        host.processor.features["ID_AA64PFR0_EL1"] = 0x0001_0000_110F_1111

        #expect(
            state.problems(on: host) == ["ID_AA64PFR0_EL1 bits 19:16 are 0 in the saved state and 15 here"])

        state.processor.features["ID_AA64PFR0_EL1"] = 0x0001_0000_110F_1111
        host.processor.features["ID_AA64PFR0_EL1"] = 0x0001_0000_1100_1111
        #expect(state.problems(on: host).isEmpty)
    }

    // ID_AA64SMFR0_EL1 has a feature in each of most bits: F32F32 lost at bit 32 is not made up for by BI32I32 at 33.
    @Test func comparesSMEFeaturesBitByBit() {
        var state = SavedStates.state()
        var host = SavedStates.host()
        state.processor.features["ID_AA64SMFR0_EL1"] = 1 << 32
        host.processor.features["ID_AA64SMFR0_EL1"] = 1 << 33

        #expect(state.problems(on: host) == ["ID_AA64SMFR0_EL1 bit 32 is 1 in the saved state and 0 here"])
    }

    // ID_AA64DFR1_EL1 counts breakpoints in bits 15:8.
    @Test func comparesTheDebugCountsWhole() {
        var state = SavedStates.state()
        var host = SavedStates.host()
        state.processor.features["ID_AA64DFR1_EL1"] = 0x0F << 8
        host.processor.features["ID_AA64DFR1_EL1"] = 0x10 << 8

        #expect(state.problems(on: host).isEmpty)
        #expect(
            host.processor.problems(on: state.processor, macOS: .everyFeature) == [
                "ID_AA64DFR1_EL1 bits 15:8 are 16 in the saved state and 15 here"
            ])
    }

    // ADR-0221: before macOS 27, Hypervisor.framework has neither the four newer ID registers nor a pending SError.
    @Test func aMacBeforeMacOS27ListsNoneOfTheFourRegisters() {
        let names = ProcessorIdentity.featureRegisters(on: .floor).map(\.name)
        #expect(names.count == 11 && ProcessorIdentity.macOS27RegisterNames.isDisjoint(with: names))
        if #available(macOS 27.0, *) {
            let every = ProcessorIdentity.featureRegisters(on: .everyFeature).map(\.name)
            #expect(every.count == 15 && ProcessorIdentity.macOS27RegisterNames.isSubset(of: every))
            #expect(Array(every.filter(names.contains)) == names, "the older ones keep their order")
        }
    }

    @Test func aMacBeforeMacOS27RefusesWhatItCannotWriteBack() {
        var state = SavedStates.state()
        state.processor.features["ID_AA64ISAR2_EL1"] = 0x11
        var older = SavedStates.host()
        older.macOS = .floor

        #expect(
            state.problems(on: older) == [
                "ID_AA64ISAR2_EL1 is 0x11 in the saved state, and only macOS 27 or later restores it",
                "vCPU 1's saved memory has a pending SError, which macOS restores from macOS 27 on",
            ])
        var newer = SavedStates.host()
        newer.processor.features["ID_AA64ISAR2_EL1"] = 0x11
        #expect(state.problems(on: newer).isEmpty, "a Mac on macOS 27 restores both")

        state.processor.features["ID_AA64ISAR2_EL1"] = 0
        for index in state.cpus.indices {
            state.cpus[index].hasPendingError = index == 1 ? nil : false
        }
        #expect(state.problems(on: older).isEmpty, "a zero register and an unknown SError restore anywhere")
    }

    // The engine sets ID_AA64DFR0_EL1 at creation, and again at a restore.
    @Test func leavesTheDebugFeaturesToTheEngine() {
        var host = SavedStates.host()
        host.processor.features["ID_AA64DFR0_EL1"] = 0

        #expect(SavedStates.state().problems(on: host).isEmpty)
    }

    @Test func refusesAnotherNumberOfVCPUs() {
        #expect(
            SavedStates.state().problems(on: SavedStates.host(cpuCount: 4)) == ["it has 2 vCPUs and the machine 4"])
    }

    // ADR-0018: the guest's device tree and MADT gave it the redistributors' place, which a restore does not move.
    @Test func refusesAnotherRedistributorRegion() {
        var state = SavedStates.state()
        state.interruptController.redistributorRegion.base = 0x080A_0000
        #expect(
            state.problems(on: SavedStates.host())
                == ["its GIC's redistributor region is 32 MiB at 0x80a0000, and the machine's 32 MiB at 0xa000000"])
        state = SavedStates.state()
        state.interruptController.redistributorRegion.size = 64 << 20
        #expect(
            state.problems(on: SavedStates.host())
                == ["its GIC's redistributor region is 64 MiB at 0xa000000, and the machine's 32 MiB at 0xa000000"])
    }

    @Test func refusesValuesOutOfRange() {
        var state = SavedStates.state()
        state.cpus[1].vectors.removeLast()
        state.cpus[0].matrix?.vectors[3].append(0)
        state.interruptController.distributor.routes.removeLast()
        state.interruptController.redistributors[1].priorities.removeLast()

        #expect(
            state.problems(on: SavedStates.host()) == [
                "vCPU 0's SME registers are not of this host's vector length, 64 bytes",
                "vCPU 1's registers are incomplete",
                "its GIC has other interrupts than this host's, which has 160",
                "a redistributor's registers are missing",
            ])
    }

    @Test func refusesSMEOnAHostWithout() {
        #expect(
            SavedStates.state().problems(on: SavedStates.host(streamingVectorLength: nil)) == [
                "vCPU 0 used SME, which this host lacks", "vCPU 1 used SME, which this host lacks",
            ])
    }

    @Test func refusesAnotherVectorLength() {
        let problems = SavedStates.state().problems(on: SavedStates.host(streamingVectorLength: 32))

        #expect(problems.count == 2)
        #expect(problems.allSatisfy { $0.hasSuffix("are not of this host's vector length, 32 bytes") })
    }

    @Test func refusesASystemRegisterTheVCPUsHereDoNotTake() {
        var host = SavedStates.host()
        host.systemRegisters.remove(UInt32(HV_SYS_REG_CNTP_CVAL_EL0.rawValue))

        #expect(
            SavedStates.state().problems(on: host) == [
                "vCPU 0 holds CNTP_CVAL_EL0, which a vCPU here does not take",
                "vCPU 1 holds CNTP_CVAL_EL0, which a vCPU here does not take",
            ])
    }

    // A save that a reset overtook: vCPU 0 waited out the hold at the gate with the reset already counted.
    @Test func refusesAVCPUOnFromAnEarlierReset() {
        var state = SavedStates.state()
        state.cpus[0].power = .on(generation: 2)

        #expect(
            state.problems(on: SavedStates.host()) == [
                "vCPU 0 is on from reset 2, and the machine had reset 3 times"
            ])
    }

    // A save between a reset's last vCPU off and its vCPU 0 on, which nothing in the restored machine would finish.
    @Test func refusesAStateWithNoVCPUToRun() {
        var state = SavedStates.state()
        state.cpus[0].power = .off(start: nil)
        state.cpus[1].power = .off(start: VirtualCPU.FirmwareStart(entry: 0x4000_0000, context: 0, generation: 2))

        #expect(state.problems(on: SavedStates.host()) == ["no vCPU is on or about to start"])
    }

    // As of the machine's reset 3: a start of an earlier reset is dropped, as the saved machine would have.
    @Test func startsEachVCPUAsItWasSaved() {
        let start = VirtualCPU.FirmwareStart(entry: 0x4000_0000, context: 0x4100_0000, generation: 3)

        #expect(VirtualCPU.Power.on(generation: 3).start(atReset: 3) == .resume)
        #expect(
            VirtualCPU.Power.off(start: start).start(atReset: 3)
                == .firmware(entry: 0x4000_0000, context: 0x4100_0000))
        #expect(VirtualCPU.Power.off(start: start).start(atReset: 4) == nil)
        #expect(VirtualCPU.Power.off(start: nil).start(atReset: 3) == nil)
    }
}

// ADR-0064: the machine around the processors, its devices and its shape.
extension MachineStateTests {
    static let shape = MachineState.Shape(
        cpuCount: 2, memorySize: 64 << 20,
        disks: [MachineState.Disk(isReadOnly: false), MachineState.Disk(isReadOnly: true)], discDrives: 1,
        displays: 1, macAddress: "02:00:00:00:00:01", hasTPM: true, hasGenerationCounter: true,
        firmware: Data(repeating: 7, count: 32))

    final class Line: Sendable {
        let level = Mutex(false)
    }

    // Every kind of device on the memory bus, made as a machine makes them, over the same memory, disc and flash.
    struct BusDevices {
        let devices: [any MMIODevice]
        let host: PCIHost
        let gpu: VirtioGPU
        let nvme: NVMeController
        let network: VirtioNet
        let fileSystem: VirtioFileSystem
        let socket: VirtioSocket
        let storage: USBMassStorage
        let ramfb: Ramfb

        init(memory: GuestMemory, bank: UnsafeMutableRawPointer, disc: URL, gpuLine: Line) throws {
            let input = USBInput()
            let time = ContinuousClock.now
            storage = USBMassStorage(
                drive: try OpticalDrive(image: disc, serial: "0123456789AB", now: { time }), serial: "0123456789AB")
            let usb = XHCIController(
                memory: memory,
                devices: [input.keyboard, input.tablet, USBSerialPort(serial: "0123456789AB"), storage],
                interruptLine: { _ in }, sendMessage: { _, _ in }, guestClock: { .zero }, expressEndpoint: true)
            nvme = NVMeController(
                memory: memory, storage: ScriptedBlockStorage(), serial: "TEST", namespaceUUID: UUID(),
                subsystemUUID: UUID(), interruptLine: { _ in }, sendMessage: { _, _ in })
            gpu = VirtioGPU(
                memory: memory, width: 1280, height: 800,
                interruptLine: { level in gpuLine.level.withLock { $0 = level } },
                sendMessage: { _, _ in })
            network = VirtioNet(
                memory: memory, macAddress: try #require(VirtioNetTests.mac), link: VirtioNetTests.FakeLink().link,
                interruptLine: { _ in }, sendMessage: { _, _ in })
            fileSystem = VirtioFileSystem(
                memory: memory, server: VirtioFileSystemTests.FakeServer().server, interruptLine: { _ in },
                sendMessage: { _, _ in })
            socket = VirtioSocket(memory: memory, interruptLine: { _ in }, sendMessage: { _, _ in })
            host = PCIHost(devices: [
                1: PCIRootPort(below: usb, interruptLine: { _ in }), 2: nvme, 3: gpu, 4: network, 5: fileSystem,
                6: socket,
            ])
            ramfb = Ramfb(memory: memory)
            devices = [
                Flash(base: 0x0400_0000, memory: bank, size: 0x40000, writable: true),
                PL011(base: MemoryMap.uart) { _ in }, PL031(base: MemoryMap.rtc, file: nil),
                FirmwareConfiguration(base: MemoryMap.firmwareConfiguration, memory: memory, files: [ramfb.file]), host,
                PCIMemoryWindow(host: host), GenericEventDevice(line: { _ in }, isLineEnabled: { false }),
                PowerSupply(battery: nil) { _ in }, TPMInterface(tpm: TPMInterfaceTests.EchoTPM()), PhysicalPresence(),
            ]
        }

        func stop() {
            network.stop()
            fileSystem.stop()
            socket.stop()
            nvme.close()
        }
    }

    // Each device restored into a new machine's captures what was saved: the GPU's BAR decodes where it did, its
    // legacy line is driven again, and the DVD drive goes on with the data phase it was in.
    @Test func roundTripsEveryDeviceKind() throws {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 4096)
        defer { pointer.deallocate() }
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 20)
        let memory = GuestMemory(base: 0x4000_0000, size: 1 << 20, pointer: pointer)
        let bank = UnsafeMutableRawPointer.allocate(byteCount: 0x40000, alignment: 4096)
        defer { bank.deallocate() }
        let disc = FileManager.default.temporaryDirectory.appending(path: "osmates-disc-\(UUID().uuidString).iso")
        try Data(count: 8 * OpticalDrive.blockSize).write(to: disc)
        defer { try? FileManager.default.removeItem(at: disc) }
        let saving = try BusDevices(memory: memory, bank: bank, disc: disc, gpuLine: Line())
        defer { saving.stop() }
        let bar = try #require(saving.gpu.barSizes.first)
        let address: UInt64 = 0x1000_0000
        let configuration = UInt64(3 << 15)
        saving.host.write(address & 0xFFFF_FFFF, at: configuration + 0x10 + UInt64(bar.index * 4), width: 4)
        saving.host.write(address >> 32, at: configuration + 0x14 + UInt64(bar.index * 4), width: 4)
        saving.host.write(0b110, at: configuration + 0x04, width: 2)
        saving.gpu.raiseInterrupt(true)
        #expect(saving.storage.control(USBSetup(requestType: 0x00, request: 0x09, value: 1), data: Data()) != nil)
        var wrapper = Data("USBC".utf8) + Data([0x78, 0x56, 0x34, 0x12, 0, 0x10, 0, 0, 0x80, 0, 10])
        wrapper += Data([0x28, 0, 0, 0, 0, 0, 0, 0, 2, 0]) + Data(count: 6)
        #expect(saving.storage.transferOut(endpoint: 2, data: wrapper) == .completed(Data()))
        _ = saving.storage.transferInWhenReady(endpoint: 1, length: 2048)
        guard case .rootPort(let port) = try saving.host.functions[1]?.capture(), case .xhci(let usb) = port.below,
            case .massStorage(let storage) = usb.devices[3], case .dataIn(let phase) = storage.phase
        else {
            Issue.record("the DVD drive is in no data phase")
            return
        }
        #expect(phase.sent == 2048 && phase.left == 2048)

        var state = SavedStates.state()
        state.machine = MachineState.Machine(
            shape: Self.shape, devices: try saving.devices.map { try $0.capture() },
            displays: [MachineDisplay(ramfb: saving.ramfb, scale: 2).saved],
            generation: GenerationCounter.SavedState(address: 0x4000_8028, value: UUID()))
        let decoded = try MachineState.decoded(from: state.encoded())
        #expect(decoded == state)
        #expect(decoded.machine?.tpmVolatileState == Data([0x76, 0x6F, 0x6C]))
        let line = Line()
        let restored = try BusDevices(memory: memory, bank: bank, disc: disc, gpuLine: line)
        defer { restored.stop() }
        let saved = try #require(decoded.machine?.devices)
        for (device, state) in zip(restored.devices, saved) {
            try device.restore(state)
        }
        #expect(try restored.devices.map { try $0.capture() } == saved)
        #expect(restored.host.target(address)?.0 === restored.gpu, "the GPU's BAR decodes")
        #expect(line.level.withLock { $0 }, "the GPU's legacy line is driven again")
    }

    @Test func takesTheTPMsVolatileStateFromEitherInterface() throws {
        let fifo = try TPMInterface(tpm: TPMInterfaceTests.EchoTPM()).capture()
        let crb = try TPMCommandResponseBuffer(tpm: TPMInterfaceTests.EchoTPM()).capture()
        for device in [fifo, crb] {
            var state = SavedStates.state()
            state.machine = MachineState.Machine(shape: Self.shape, devices: [.stateless, device])
            let decoded = try MachineState.decoded(from: state.encoded())
            #expect(decoded == state, "\(device.kind)")
            #expect(decoded.machine?.tpmVolatileState == Data([0x76, 0x6F, 0x6C]), "\(device.kind)")
        }
        #expect(MachineState.Machine(shape: Self.shape, devices: [.stateless]).tpmVolatileState == nil)
    }

    // A restore builds the GPU its memory was saved with (ADR-0248).
    @Test func namesTheGPUWith3DItsMemoryHolds() throws {
        let harness = try AcceleratedGPUHarness(system: .windows, framebuffer: true)
        defer { harness.device.stop() }
        let accelerated = try harness.device.capture()
        let host = { (gpu: DeviceState) in DeviceState.pciHost(PCIHost.SavedState(functions: [0: .stateless, 3: gpu])) }
        #expect(MachineState.Machine(shape: Self.shape, devices: [.stateless, host(accelerated)]).hasAcceleratedGPU)
        #expect(!MachineState.Machine(shape: Self.shape, devices: [.stateless, host(.stateless)]).hasAcceleratedGPU)
        #expect(!MachineState.Machine(shape: Self.shape, devices: [accelerated]).hasAcceleratedGPU, "only on the bus")
        var state = SavedStates.state()
        state.machine = MachineState.Machine(shape: Self.shape, devices: [host(accelerated)])
        #expect(try MachineState.decoded(from: state.encoded()) == state)
    }

    @Test func fitsTheSameMachine() {
        #expect(Self.shape.problems(on: Self.shape).isEmpty)
    }

    @Test(arguments: [
        "vCPUs", "bytes of memory", "disks", "a disk read-only", "DVD drives", "display", "MAC address", "TPM",
        "VM generation counter", "other firmware",
    ])
    func refusesAnotherMachine(_ change: String) {
        var machine = Self.shape
        switch change {
        case "vCPUs": machine.cpuCount = 4
        case "bytes of memory": machine.memorySize = 8 << 30
        case "disks": machine.disks.removeLast()
        case "a disk read-only": machine.disks[0].isReadOnly = true
        case "DVD drives": machine.discDrives = 2
        case "display": machine.displays = 0
        case "MAC address": machine.macAddress = "02:00:00:00:00:02"
        case "TPM": machine.hasTPM = false
        case "VM generation counter": machine.hasGenerationCounter = false
        default: machine.firmware = Data(repeating: 8, count: 32)
        }
        let named = change == "a disk read-only" ? "disks" : change
        let problems = Self.shape.problems(on: machine)
        #expect(problems.count == 1 && problems[0].contains(named), "\(problems)")
    }

    // A drive's disc is reconciled at a restore, the number of drives is the machine's (ADR-0152).
    @Test func namesTheDrivesItWasSavedWith() {
        var machine = Self.shape
        machine.discDrives = 0
        #expect(Self.shape.problems(on: machine) == ["it was saved with 1 DVD drives, and the machine has no"])
    }

    @Test func roundTripsAnEmptyDrive() throws {
        let drive = OpticalDrive(disc: nil, serial: "0123456789AB")
        let saved = USBMassStorage(drive: drive, serial: "0123456789AB").capture()
        let decoded = try PropertyListDecoder().decode(DeviceState.self, from: PropertyListEncoder().encode(saved))
        #expect(decoded == saved)
        guard case .massStorage(let storage) = decoded else {
            Issue.record("not a drive's state")
            return
        }
        #expect(storage.drive.disc == nil)
    }

    // A device is given only its own kind's state.
    @Test func refusesAnotherDevicesState() {
        let uart = PL011(base: MemoryMap.uart) { _ in }
        #expect(throws: HypervisorError.self) { try uart.restore(.clock(PL031.SavedState(offset: 0))) }
    }
}
