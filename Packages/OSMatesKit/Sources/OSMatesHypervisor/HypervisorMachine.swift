import CryptoKit
import Darwin
import Foundation
import Hypervisor
import OSMatesApplication
import OSMatesDomain
import OSMatesTPM
import Synchronization

// A machine on Hypervisor.framework (ADR-0018). A process has at most one, so it lives in its own worker.
public final class HypervisorMachine: RunningMachine, MachineContext, @unchecked Sendable {
    // The stored properties are set before `start` and read-only after it; `state` guards the rest.
    public let events: AsyncStream<MachineEvent>
    private let continuation: AsyncStream<MachineEvent>.Continuation
    private let spec: VirtualMachineSpec
    private let boot: FirmwareBoot
    private let console: Console
    private let state = Mutex<(running: Bool, stopping: Bool, resets: Int)>((false, false, 0))
    private var cpus: [VirtualCPU] = []
    private var memory: [(pointer: UnsafeMutableRawPointer, size: Int)] = []
    private var uart: PL011?
    private(set) var bus = MMIOBus(devices: [])
    // What a reset starts over: the devices with state, and the device tree the firmware reads.
    private var resettable: [any Resettable] = []
    private var deviceTree = Data()
    private var firstSPI: UInt32 = 0
    // While paused no vCPU runs the guest; `inGuest` counts those that do.
    private let gate = NSCondition()
    private var paused = false
    private var inGuest = 0
    let ram: GuestMemory
    // Disks' namespace UUIDs are named in it, so that a disk keeps its UUID from boot to boot.
    private static let diskNamespace = UUID(
        uuid: (0x0B, 0xCB, 0x16, 0xB9, 0x48, 0x6F, 0x45, 0xF0, 0x86, 0x53, 0xC9, 0x65, 0x23, 0x21, 0xA0, 0xCC))
    // The display, when the spec has one: a ramfb for the firmware and a virtio GPU for the OS.
    let ramfb: Ramfb?
    let display: MachineDisplay?
    let input = USBInput()
    // After `start`, `network` changes only under `state`'s lock.
    private var network: Network?
    private var adapter: USBNetworkAdapter?
    // The guest agent's channel (ADR-0028).
    private let serialPort: USBSerialPort
    private let guestAgent: HypervisorEngine.GuestAgentConnector?

    // The link the machine's network adapter is on, and how to get another to the same network.
    struct Network {
        var link: HypervisorEngine.NetworkLink
        var rebind: @Sendable (NetworkLease?) async throws -> HypervisorEngine.NetworkLink
    }

    init(
        spec: VirtualMachineSpec, boot: FirmwareBoot, network: Network? = nil,
        connectGuestAgent: HypervisorEngine.GuestAgentConnector? = nil
    ) throws {
        self.spec = spec
        self.boot = boot
        self.network = network
        guestAgent = connectGuestAgent
        serialPort = USBSerialPort(serial: Self.serial(of: "\(spec.id)/serial/0"))
        console = try Console(log: spec.serialConsoleLog)
        (events, continuation) = AsyncStream.makeStream(of: MachineEvent.self)
        let size = Int(spec.memorySize)
        guard let pointer = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
            pointer != MAP_FAILED
        else { throw HypervisorError.call("mmap", errno) }
        memory.append((pointer, size))
        let ram = GuestMemory(base: MemoryMap.ram, size: spec.memorySize, pointer: pointer)
        self.ram = ram
        let ramfb = spec.display == nil ? nil : Ramfb(memory: ram)
        self.ramfb = ramfb
        display = ramfb.map { MachineDisplay(ramfb: $0) }
    }

    deinit {
        for region in memory {
            munmap(region.pointer, region.size)
        }
    }

    public var isRunning: Bool {
        get async { state.withLock { $0.running } }
    }

    var isStopping: Bool {
        state.withLock { $0.stopping }
    }

    var resets: Int {
        state.withLock { $0.resets }
    }

    public func start() async throws {
        try check(hv_vm_create(nil), "hv_vm_create")
        let interruptController = try InterruptController(cpuCount: spec.cpuCount)
        try check(
            hv_vm_map(
                ram.pointer, ram.base, Int(ram.size),
                hv_memory_flags_t(HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC)),
            "hv_vm_map")
        let code = try Flash(
            base: MemoryMap.codeFlash, memory: map(file: boot.code, writable: false), size: MemoryMap.flashSize,
            writable: false)
        let variables = try Flash(
            base: MemoryMap.variablesFlash, memory: map(file: boot.variables, writable: true),
            size: MemoryMap.flashSize, writable: true)
        try code.mapForReading()
        try variables.mapForReading()
        let console = console
        let uart = PL011(base: MemoryMap.uart) { console.write($0) }
        self.uart = uart
        let tpm = try boot.tpmState.map { try TPMInterface(tpm: TPM(state: $0)) }
        let tables = ACPITables(cpuCount: spec.cpuCount, interruptController: interruptController, hasTPM: tpm != nil)
        let configuration = FirmwareConfiguration(
            base: MemoryMap.firmwareConfiguration, memory: ram,
            files: [ramfb?.file].compactMap(\.self) + tables.files())
        let firstSPI = interruptController.firstSPI
        self.firstSPI = firstSPI
        // The USB controller is in slot 1, the disks follow it.
        let sendMessage: @Sendable (UInt64, UInt32) -> Void = { address, data in
            hv_gic_send_msi(address, data)
        }
        // The keyboard, the tablet, the network adapter and the serial port keep their ports; discs take the ones
        // after.
        var devices: [any USBDevice] = [input.keyboard, input.tablet]
        if let attachment = spec.network, let link = network?.link {
            let adapter = USBNetworkAdapter(macAddress: attachment.macAddress, transmit: link.send)
            link.receive { [weak adapter] frames in adapter?.receive(frames) }
            self.adapter = adapter
            devices.append(adapter)
        }
        devices.append(serialPort)
        devices += try opticalDrives(ports: XHCIController.portCount - devices.count)
        let usb = XHCIController(
            memory: ram, devices: devices,
            interruptLine: { level in hv_gic_set_spi(firstSPI + PCIInterrupts.line(forSlot: 1), level) },
            sendMessage: sendMessage)
        let disks = try spec.disks.filter { $0.media == .disk }.enumerated().map { index, disk in
            let slot = index + 2
            return try NVMeController(
                memory: ram, disk: disk.image, readOnly: disk.readOnly, serial: "OSMATES\(index + 1)",
                namespaceUUID: UUID(name: "\(spec.id)/disk/\(index)", namespace: Self.diskNamespace),
                interruptLine: { level in hv_gic_set_spi(firstSPI + PCIInterrupts.line(forSlot: slot), level) },
                sendMessage: sendMessage)
        }
        // The GPU is the last PCI device, after the USB controller and the disks.
        var gpu: VirtioGPU?
        if let display, let size = spec.display {
            let slot = disks.count + 2
            gpu = VirtioGPU(
                memory: ram, width: size.width, height: size.height,
                presented: { [weak display] in display?.gpuPresented() },
                interruptLine: { level in hv_gic_set_spi(firstSPI + PCIInterrupts.line(forSlot: slot), level) },
                sendMessage: sendMessage)
            gpu.map(display.attach)
        }
        let pci = PCIHost(devices: [usb] + disks + [gpu].compactMap(\.self))
        bus = MMIOBus(
            devices: [
                code, variables, uart, PL031(base: MemoryMap.rtc), configuration, pci, PCIMemoryWindow(host: pci),
            ] + [tpm].compactMap(\.self))
        let optional: [(any Resettable)?] = [ramfb, tpm]
        resettable = [code, variables, uart, configuration, pci] + optional.compactMap(\.self)

        deviceTree = MachineDescription(
            cpuCount: spec.cpuCount, memorySize: spec.memorySize, interruptController: interruptController,
            hasTPM: tpm != nil
        ).deviceTree().encoded()
        ram.write(deviceTree, at: MemoryMap.ram)

        cpus = (0..<spec.cpuCount).map { VirtualCPU(index: $0, machine: self) }
        state.withLock { $0.running = true }
        try await startThreads()
        _ = cpus[0].powerOn(entry: MemoryMap.codeFlash, context: MemoryMap.ram, generation: 0)
    }

    // Optical discs are in USB drives, on the root hub ports that are left.
    private func opticalDrives(ports: Int) throws -> [any USBDevice] {
        let discs = spec.disks.filter { $0.media == .opticalDisc }
        guard discs.count <= ports else { throw HypervisorError.unsupported("more than \(ports) optical discs") }
        return try discs.enumerated().map { index, disc in
            let serial = Self.serial(of: "\(spec.id)/optical/\(index)")
            return USBMassStorage(drive: try OpticalDrive(image: disc.image, serial: serial), serial: serial)
        }
    }

    // A device keeps its serial number from boot to boot, as a guest tells its devices apart by it.
    private static func serial(of name: String) -> String {
        String(UUID(name: name, namespace: diskNamespace).uuidString.filter(\.isHexDigit).prefix(12))
    }

    // Every vCPU exists before any runs, because the interrupt controller's topology is fixed once one does.
    private func startThreads() async throws {
        let created = DispatchGroup()
        let failure = Mutex<(any Error)?>(nil)
        let finished = DispatchGroup()
        for cpu in cpus {
            created.enter()
            finished.enter()
            let thread = Thread {
                do {
                    try cpu.create()
                    created.leave()
                    cpu.run()
                } catch {
                    failure.withLock { $0 = error }
                    created.leave()
                }
                finished.leave()
            }
            thread.name = "vCPU \(cpu.index)"
            thread.start()
        }
        await withCheckedContinuation { continuation in created.notify(queue: .global()) { continuation.resume() } }
        if let error = failure.withLock({ $0 }) {
            stopThreads()
            throw error
        }
        finished.notify(queue: .global()) { [self] in finish() }
    }

    func cpu(withAffinity mpidr: UInt64) -> VirtualCPU? {
        cpus.first { $0.mpidr & 0xFF_00FF_FFFF == mpidr }
    }

    func powerOff() {
        stopThreads()
    }

    // PSCI SYSTEM_RESET: every vCPU leaves the guest, the interrupt controller and the devices start over, and the
    // firmware runs again on vCPU 0. Guest memory keeps its contents, as in a warm reset.
    func reset() {
        let (generation, stopping) = state.withLock { state in
            state.resets += 1
            return (state.resets, state.stopping)
        }
        guard !stopping else { return }
        let thread = Thread { [self] in restart(generation: generation) }
        thread.name = "Reset"
        thread.start()
    }

    private func restart(generation: Int) {
        // A vCPU leaves the guest when kicked, and finds the reset before it enters again.
        while cpus.contains(where: \.isPoweredOn), !isStopping {
            for cpu in cpus {
                cpu.wake()
            }
            var handles = cpus.map(\.handle)
            hv_vcpus_exit(&handles, UInt32(handles.count))
            Thread.sleep(forTimeInterval: 0.01)
        }
        guard !isStopping, resets == generation else { return }
        do {
            try check(hv_gic_reset(), "hv_gic_reset")
        } catch {
            fail(String(describing: error))
            return
        }
        for device in resettable {
            device.reset()
        }
        ram.write(deviceTree, at: MemoryMap.ram)
        _ = cpus[0].powerOn(entry: MemoryMap.codeFlash, context: MemoryMap.ram, generation: generation)
    }

    func fail(_ reason: String) {
        continuation.yield(.failed(reason))
        stopThreads()
    }

    func enterGuest() -> Bool {
        gate.withLock {
            while paused, !isStopping {
                gate.wait()
            }
            guard !isStopping else { return false }
            inGuest += 1
            return true
        }
    }

    func leaveGuest() {
        gate.withLock {
            inGuest -= 1
            gate.broadcast()
        }
    }

    // Holds every vCPU out of the guest, and so the disks and the TPM, which only the guest's accesses change.
    private func pause() {
        gate.withLock { paused = true }
        var handles = cpus.map(\.handle)
        while gate.withLock({ inGuest > 0 }), !isStopping {
            for cpu in cpus {
                cpu.wake()
            }
            hv_vcpus_exit(&handles, UInt32(handles.count))
            gate.withLock { _ = gate.wait(until: Date.now.addingTimeInterval(0.01)) }
        }
    }

    private func resume() {
        gate.withLock {
            paused = false
            gate.broadcast()
        }
    }

    private func stopThreads() {
        state.withLock { $0.stopping = true }
        gate.withLock { gate.broadcast() }
        for cpu in cpus {
            cpu.wake()
        }
        var handles = cpus.map(\.handle)
        hv_vcpus_exit(&handles, UInt32(handles.count))
    }

    private func finish() {
        state.withLock { _ in network?.link }?.stop()
        hv_vm_destroy()
        state.withLock { $0.running = false }
        continuation.yield(.stopped)
        continuation.finish()
    }

    // A press of the power button, which the OS answers by shutting down; the firmware ignores it.
    public func requestStop() async throws {
        guard state.withLock({ $0.running && !$0.stopping }) else { return }
        let line = firstSPI + MemoryMap.powerButtonInterrupt
        hv_gic_set_spi(line, true)
        hv_gic_set_spi(line, false)
    }

    public func stop() async throws {
        stopThreads()
    }

    public func restore(from savedState: URL) async throws {
        throw HypervisorError.unsupported("restoring saved memory")
    }

    // A shared network ends with the daemon that owned it; the adapter moves to the one that replaced it.
    public func reconnectNetwork(to sharedNetwork: NetworkLease?) async throws {
        guard let adapter, let rebind = state.withLock({ _ in network?.rebind }) else { return }
        let link = try await rebind(sharedNetwork)
        adapter.attach(transmit: link.send)
        link.receive { [weak adapter] frames in adapter?.receive(frames) }
        let previous = state.withLock { _ in
            defer { network?.link = link }
            return network?.link
        }
        previous?.stop()
    }

    public func screenshot() async throws -> Screenshot {
        guard let display else { throw HypervisorError.unsupported("screenshots of a machine without a display") }
        let frame = display.frame
        guard let image = display.png() else {
            throw HypervisorError.unsupported("screenshots before the firmware draws")
        }
        return Screenshot(png: image.data, width: image.width, height: image.height, frame: frame)
    }

    public func displayState() async throws -> DisplayState {
        guard let display else { throw HypervisorError.unsupported("a machine without a display") }
        let size = currentSize
        return DisplayState(frame: display.frame, width: size.width, height: size.height, pointer: input.pointer)
    }

    public func waitForDisplay(_ condition: DisplayCondition, timeout: Duration) async throws -> DisplayWait {
        guard let display else { throw HypervisorError.unsupported("a machine without a display") }
        let (frame, isSatisfied) = try await display.wait(for: condition, timeout: timeout)
        let size = currentSize
        return DisplayWait(
            state: DisplayState(frame: frame, width: size.width, height: size.height, pointer: input.pointer),
            isSatisfied: isSatisfied)
    }

    // The display's current mode, which the firmware or the guest chose.
    private var currentSize: (width: Int, height: Int) {
        display?.size ?? (spec.display?.width ?? 0, spec.display?.height ?? 0)
    }

    public func perform(_ actions: [InputAction]) async throws {
        let size = currentSize
        for action in actions {
            try await input.perform(action, width: size.width, height: size.height)
        }
    }

    // The writable disks, the variable store and the TPM's state, as they are with every vCPU held out of the guest
    // (ADR-0013); returning to it is a cold boot.
    public func snapshot(into directory: URL, includingMemory: Bool) async throws {
        guard !includingMemory else { throw HypervisorError.unsupported("snapshots with memory") }
        let files = spec.disks.filter { !$0.readOnly && $0.media == .disk }.map(\.image) + [boot.variables]
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        pause()
        defer { resume() }
        for file in files {
            try Self.flush(file)
            try Self.clone(file, into: directory)
        }
        if let tpmState = boot.tpmState {
            try Self.clone(tpmState, into: directory)
        }
    }

    private static func clone(_ item: URL, into directory: URL) throws {
        let destination = directory.appending(path: item.lastPathComponent)
        guard copyfile(item.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE | COPYFILE_RECURSIVE)) == 0
        else {
            throw HypervisorError.snapshotFailed("cannot copy \(item.path): \(String(cString: strerror(errno)))")
        }
    }

    // So that the copy holds every write the guest made.
    private static func flush(_ file: URL) throws {
        let descriptor = open(file.path, O_RDWR)
        guard descriptor >= 0, fcntl(descriptor, F_FULLFSYNC) != -1 else {
            let reason = String(cString: strerror(errno))
            if descriptor >= 0 { close(descriptor) }
            throw HypervisorError.snapshotFailed("cannot flush \(file.path): \(reason)")
        }
        close(descriptor)
    }

    public func connectGuestAgent() async throws -> any GuestAgent {
        guard let guestAgent, await isRunning else { throw HypervisorError.guestAgentUnreachable("the machine is off") }
        return try await guestAgent(serialPort.open())
    }

    // MARK: - Memory

    // The variable store is shared with its file, so what the firmware writes persists.
    private func map(file: URL, writable: Bool) throws -> UnsafeMutableRawPointer {
        let descriptor = open(file.path, writable ? O_RDWR : O_RDONLY)
        guard descriptor >= 0 else {
            throw HypervisorError.firmwareUnavailable(file.path, String(cString: strerror(errno)))
        }
        defer { close(descriptor) }
        let size = Int(MemoryMap.flashSize)
        guard lseek(descriptor, 0, SEEK_END) == size else {
            throw HypervisorError.firmwareUnavailable(file.path, "it is not \(size) bytes")
        }
        let protection = writable ? PROT_READ | PROT_WRITE : PROT_READ
        guard let pointer = mmap(nil, size, protection, writable ? MAP_SHARED : MAP_PRIVATE, descriptor, 0),
            pointer != MAP_FAILED
        else { throw HypervisorError.firmwareUnavailable(file.path, String(cString: strerror(errno))) }
        memory.append((pointer, size))
        return pointer
    }
}

// The serial console's output, written to the machine's console log as it comes: a prompt has no line end.
final class Console: Sendable {
    private let handle: FileHandle?

    init(log: URL?) throws {
        guard let log else {
            handle = nil
            return
        }
        try Data().write(to: log)
        handle = try FileHandle(forWritingTo: log)
    }

    func write(_ byte: UInt8) {
        handle?.write(Data([byte]))
    }
}

extension UUID {
    // A name-based UUID, version 5 (RFC 9562, 5.5).
    init(name: String, namespace: UUID) {
        var hash = Insecure.SHA1()
        hash.update(data: withUnsafeBytes(of: namespace.uuid, Array.init))
        hash.update(data: Data(name.utf8))
        var bytes = Array(hash.finalize().prefix(16))
        bytes[6] = bytes[6] & 0x0F | 0x50
        bytes[8] = bytes[8] & 0x3F | 0x80
        self = bytes.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
    }
}
