import Darwin
import Foundation
import Hypervisor
import OSMatesApplication
import OSMatesDomain
import OSMatesTPM
import Synchronization
import os

// A machine on Hypervisor.framework (ADR-0018). A process has at most one, so it lives in its own worker.
public final class HypervisorMachine: RunningMachine, MachineContext, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")
    // The stored properties are set before vCPU 0 first powers on and read-only after it; `running` guards the rest.
    public let events: AsyncStream<MachineEvent>
    private let continuation: AsyncStream<MachineEvent>.Continuation
    public let windowInputs: AsyncStream<InputAction>
    private let windowInputContinuation: AsyncStream<InputAction>.Continuation
    private let spec: VirtualMachineSpec
    private let boot: FirmwareBoot
    private let console: Console
    private let running = Mutex(false)
    // Every vCPU reads these on every exit.
    private let stopping = Atomic(false)
    private let resetCount = Atomic(0)
    // Not .global(), which starts nothing while every cooperative thread is busy.
    private let queue = DispatchQueue(label: "com.osmates.hypervisor.machine")
    // A snapshot's hold, which lasts as long as APFS takes to give the copies their own data (ADR-0053).
    private let snapshotQueue = DispatchQueue(label: "com.osmates.hypervisor.snapshot", qos: .userInitiated)
    private let diskImages: any DiskImageCopier
    private var cpus: [VirtualCPU] = []
    private var memory: [(pointer: UnsafeMutableRawPointer, size: Int)] = []
    private var uart: PL011?
    private(set) var bus = MMIOBus(devices: [])
    // What a reset starts over: the devices with state, and the device tree the firmware reads.
    private var resettable: [any Resettable] = []
    private var deviceTree = Data()
    // While anything holds the vCPUs none runs the guest; `inGuest` counts those that do.
    private let gate = NSCondition()
    private var holds = MachineHolds()
    private var inGuest = 0
    private var disks: [NVMeController] = []
    private var tpm: TPMInterface?
    private var realTimeClock: PL031?
    let ram: GuestMemory
    private let identity: MachineIdentity
    // The display, when the spec has one: a ramfb for the firmware and a virtio GPU for the OS.
    let ramfb: Ramfb?
    let display: MachineDisplay?
    private var gpu: VirtioGPU?
    let input = USBInput()
    private var usb: XHCIController?
    // After `start`, `network` changes only under `running`'s lock.
    private var network: Network?
    private var networkDevice: VirtioNet?
    // The shares' file server, from creation on, and its device (ADR-0043).
    private let fileServer: HypervisorEngine.FileServer?
    private var fileSystem: VirtioFileSystem?
    private let shareQueue = DispatchQueue(label: "com.osmates.hypervisor.shares")
    // The guest agent's channel (ADR-0028).
    private let serialPort: USBSerialPort
    private let guestAgent: HypervisorEngine.GuestAgentConnector?
    // The Mac's battery, which the battery and the AC adapter follow, notified through the event selector (ADR-0050).
    private let powerSource: HypervisorEngine.PowerSource
    private var genericEvents: GenericEventDevice?

    // The link the machine's network device is on, and how to get another to the same network.
    struct Network {
        var link: HypervisorEngine.NetworkLink
        var rebind: @Sendable (NetworkLease?) async throws -> HypervisorEngine.NetworkLink
    }

    init(
        spec: VirtualMachineSpec, boot: FirmwareBoot, powerSource: HypervisorEngine.PowerSource,
        diskImages: any DiskImageCopier, network: Network? = nil, fileServer: HypervisorEngine.FileServer? = nil,
        connectGuestAgent: HypervisorEngine.GuestAgentConnector? = nil,
        serialPortID: USBDeviceID
    ) throws {
        self.spec = spec
        self.boot = boot
        self.powerSource = powerSource
        self.diskImages = diskImages
        identity = MachineIdentity(machine: spec.id)
        self.network = network
        self.fileServer = fileServer
        guestAgent = connectGuestAgent
        serialPort = USBSerialPort(serial: identity.serial(of: "serial/0"), id: serialPortID)
        console = try Console(log: spec.serialConsoleLog)
        (events, continuation) = AsyncStream.makeStream(of: MachineEvent.self)
        (windowInputs, windowInputContinuation) = AsyncStream.makeStream(of: InputAction.self)
        let size = Int(spec.memorySize)
        guard let pointer = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
            pointer != MAP_FAILED
        else { throw HypervisorError.call("mmap", errno) }
        memory.append((pointer, size))
        let ram = GuestMemory(base: MemoryMap.ram, size: spec.memorySize, pointer: pointer)
        self.ram = ram
        let ramfb = spec.display == nil ? nil : Ramfb(memory: ram)
        self.ramfb = ramfb
        display = ramfb.map { MachineDisplay(ramfb: $0, scale: spec.display?.scale ?? 1) }
    }

    deinit {
        for region in memory {
            munmap(region.pointer, region.size)
        }
    }

    public var isRunning: Bool {
        get async { running.withLock { $0 } }
    }

    public var canRequestStop: Bool {
        get async { running.withLock { $0 } && !isStopping }
    }

    public var diskWrites: UInt64? {
        get async { disks.reduce(0) { $0 + $1.bytesWritten } }
    }

    var isStopping: Bool {
        stopping.load(ordering: .sequentiallyConsistent)
    }

    var resets: Int {
        resetCount.load(ordering: .sequentiallyConsistent)
    }

    public func start() async throws {
        // A TPM whose state is damaged stops the start before any VM exists (ADR-0051).
        let tpm = try boot.tpmState.map { state in
            try TPMInterface(tpm: TPM(state: state) { [weak self] failure in self?.tpmStalled(failure) })
        }
        self.tpm = tpm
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
        let realTimeClock = PL031(base: MemoryMap.rtc, file: boot.realTimeClock)
        self.realTimeClock = realTimeClock
        let tables = ACPITables(
            cpuCount: spec.cpuCount, interruptController: interruptController, hasTPM: tpm != nil,
            batterySerial: identity.serial(of: "battery/0"))
        let firstSPI = interruptController.firstSPI
        // Whether the machine has a battery is decided here, for the whole run.
        let battery = powerSource.battery()
        let eventInterrupt = firstSPI + MemoryMap.genericEventInterrupt
        let events = GenericEventDevice(
            line: { level in hv_gic_set_spi(eventInterrupt, level) },
            isLineEnabled: { InterruptController.isEnabled(eventInterrupt) })
        let supply = PowerSupply(battery: battery) { events.raise($0) }
        genericEvents = events
        let sendMessage: @Sendable (UInt64, UInt32) -> Void = { address, data in
            hv_gic_send_msi(address, data)
        }
        func interruptLine(forSlot slot: Int) -> @Sendable (Bool) -> Void {
            { level in hv_gic_set_spi(firstSPI + PCIInterrupts.line(forSlot: slot), level) }
        }
        // The keyboard, the tablet and the serial port keep their ports; discs take the ones after, where Windows
        // Setup's boot option looks for the first (ADR-0051).
        let devices: [any USBDevice] = [input.keyboard, input.tablet, serialPort]
        // A remote wakeup waits by the guest's counter, which a hold stops (ADR-0059).
        let usb = XHCIController(
            memory: ram, devices: devices + (try opticalDrives(ports: XHCIController.portCount - devices.count)),
            interruptLine: interruptLine(forSlot: PCISlots.usb), sendMessage: sendMessage,
            guestClock: { [weak self] in self?.guestTime ?? .zero })
        self.usb = usb
        let diskSpecs = spec.disks.filter { $0.media == .disk }
        guard let slots = PCISlots(diskCount: diskSpecs.count) else {
            throw HypervisorError.unsupported("more than \(PCISlots.diskLimit) disks")
        }
        var functions: [Int: PCIFunction] = [PCISlots.usb: usb]
        for (index, disk) in diskSpecs.enumerated() {
            let controller = NVMeController(
                memory: ram, storage: try FileBlockStorage(url: disk.image, readOnly: disk.readOnly),
                serial: "OSMATES\(index + 1)", namespaceUUID: identity.namespaceUUID(ofDisk: index),
                subsystemUUID: identity.subsystemUUID(ofDisk: index),
                interruptLine: interruptLine(forSlot: slots.disk(index)), sendMessage: sendMessage,
                stalled: { [weak self] path in self?.holdForStorage(path, reason: .volumeFull(path: path)) },
                recovered: { [weak self] in self?.releaseStorage(disk.image.path) })
            disks.append(controller)
            functions[slots.disk(index)] = controller
        }
        if let display, let size = spec.display {
            let gpu = VirtioGPU(
                memory: ram, width: size.width, height: size.height,
                presented: { [weak display] width, height, isDrawn in
                    display?.gpuPresented(width: width, height: height, isDrawn: isDrawn)
                },
                changed: { [weak display] in display?.changed() },
                interruptLine: interruptLine(forSlot: slots.display), sendMessage: sendMessage)
            display.attach(gpu) { [weak self] width, height in self?.displayShows(width: width, height: height) }
            self.gpu = gpu
            functions[slots.display] = gpu
        }
        if let attachment = spec.network, let link = network?.link {
            let device = VirtioNet(
                memory: ram, macAddress: attachment.macAddress, link: link,
                interruptLine: interruptLine(forSlot: slots.network), sendMessage: sendMessage)
            networkDevice = device
            functions[slots.network] = device
        }
        if let fileServer {
            let device = VirtioFileSystem(
                memory: ram, server: fileServer, interruptLine: interruptLine(forSlot: slots.fileSystem),
                sendMessage: sendMessage)
            fileSystem = device
            functions[slots.fileSystem] = device
        }
        let pci = PCIHost(devices: functions)

        deviceTree = MachineDescription(
            cpuCount: spec.cpuCount, memorySize: spec.memorySize, interruptController: interruptController,
            hasTPM: tpm != nil
        ).deviceTree().encoded()
        ram.write(deviceTree, at: MemoryMap.ram)

        cpus = (0..<spec.cpuCount).map { VirtualCPU(index: $0, machine: self) }
        running.withLock { $0 = true }
        try await startThreads()
        // SMBIOS needs vCPU 0's MIDR_EL1, which only a created vCPU has. Nothing below throws: the vCPUs wait for
        // vCPU 0 to power on.
        let configuration = FirmwareConfiguration(
            base: MemoryMap.firmwareConfiguration, memory: ram,
            files: [ramfb?.file].compactMap(\.self) + tables.files()
                + SMBIOSTables(spec: spec, processorID: cpus[0].midr).files())
        let trustedPlatform: [any MMIODevice] = tpm.map { [$0, PhysicalPresence()] } ?? []
        bus = MMIOBus(
            devices: [
                code, variables, uart, realTimeClock, configuration, pci, PCIMemoryWindow(host: pci),
                events, supply,
            ] + trustedPlatform)
        let optional: [(any Resettable)?] = [ramfb, tpm]
        resettable = [code, variables, uart, configuration, pci, events] + optional.compactMap(\.self)
        if battery != nil {
            let source = powerSource
            source.onChange { supply.update(source.battery()) }
        }
        _ = cpus[0].powerOn(entry: MemoryMap.codeFlash, context: MemoryMap.ram, generation: 0)
    }

    // Optical discs are in USB drives, on the root hub ports that are left.
    private func opticalDrives(ports: Int) throws -> [any USBDevice] {
        let discs = spec.disks.filter { $0.media == .opticalDisc }
        guard discs.count <= ports else { throw HypervisorError.unsupported("more than \(ports) optical discs") }
        return try discs.enumerated().map { index, disc in
            let serial = identity.serial(of: "optical/\(index)")
            return USBMassStorage(drive: try OpticalDrive(image: disc.image, serial: serial), serial: serial)
        }
    }

    // Every vCPU exists before any runs, because the interrupt controller's topology is fixed once one does.
    private func startThreads() async throws {
        let created = DispatchGroup()
        let failure = Mutex<(any Error)?>(nil)
        let finished = DispatchGroup()
        for cpu in cpus {
            created.enter()
            finished.enter()
            let thread = Thread { [self] in
                withExtendedLifetime(self) {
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
            }
            thread.name = "vCPU \(cpu.index)"
            thread.start()
        }
        await withCheckedContinuation { continuation in created.notify(queue: queue) { continuation.resume() } }
        if let error = failure.withLock({ $0 }) {
            stopThreads()
            throw error
        }
        finished.notify(queue: queue) { [self] in finish() }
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
        let generation = resetCount.wrappingAdd(1, ordering: .sequentiallyConsistent).newValue
        guard !isStopping else { return }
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
        // The frame before the reset is Windows' stop screen when it crashed, which the runner reads (ADR-0060).
        let lastScreen = spec.guestSystem == .windows ? display?.png(maxPixelSize: 1920)?.data : nil
        do {
            try check(hv_gic_reset(), "hv_gic_reset")
        } catch {
            fail(String(describing: error))
            return
        }
        for device in resettable {
            device.reset()
        }
        do {
            try tpm?.restartTPM()
        } catch {
            fail(String(describing: error))
            return
        }
        ram.write(deviceTree, at: MemoryMap.ram)
        _ = cpus[0].powerOn(entry: MemoryMap.codeFlash, context: MemoryMap.ram, generation: generation)
        continuation.yield(.restarted(lastScreen: lastScreen))
    }

    func fail(_ reason: String) {
        continuation.yield(.failed(reason))
        stopThreads()
    }

    func enterGuest() -> UInt64? {
        gate.withLock {
            while !holds.allowsGuest, !isStopping {
                gate.wait()
            }
            guard !isStopping else { return nil }
            inGuest += 1
            return holds.frozenTicks
        }
    }

    // Only a hold waits for the last vCPU to leave.
    func leaveGuest() {
        gate.withLock {
            inGuest -= 1
            guard inGuest == 0, !holds.allowsGuest else { return }
            holds.guestStopped(at: mach_absolute_time())
            gate.broadcast()
        }
    }

    // Without a vCPU in the guest, the TPM and the disks get no new work; returns once none runs it. The guest's
    // counter stands still meanwhile (ADR-0053).
    private func holdForSnapshot() {
        gate.withLock {
            holds.holdForSnapshot()
            if inGuest == 0 { holds.guestStopped(at: mach_absolute_time()) }
        }
        waitForVCPUsToLeave()
    }

    private func releaseSnapshot() {
        gate.withLock {
            holds.releaseSnapshot(at: mach_absolute_time())
            gate.broadcast()
        }
    }

    private func waitForVCPUsToLeave() {
        var handles = cpus.map(\.handle)
        while gate.withLock({ inGuest > 0 }), !isStopping {
            kickCPUs(&handles)
            gate.withLock { _ = gate.wait(until: Date.now.addingTimeInterval(0.01)) }
        }
    }

    // The person's pause: the guest's counter stands still from when the last vCPU leaves, as for a full volume; returns
    // once none runs the guest (ADR-0048).
    public func pause() async throws {
        guard running.withLock({ $0 }), !isStopping else {
            throw HypervisorError.unsupported("pausing a stopped machine")
        }
        gate.withLock {
            let event = holds.holdForPerson()
            if inGuest == 0 { holds.guestStopped(at: mach_absolute_time()) }
            if let event { continuation.yield(event) }
        }
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                waitForVCPUsToLeave()
                continuation.resume()
            }
        }
    }

    public func resume() async throws {
        gate.withLock {
            if let event = holds.releasePerson(at: mach_absolute_time()) { continuation.yield(event) }
            gate.broadcast()
        }
    }

    private func kickCPUs(_ handles: inout [hv_vcpu_t]) {
        for cpu in cpus {
            cpu.wake()
        }
        hv_vcpus_exit(&handles, UInt32(handles.count))
    }

    // Each store calls from a queue of its own, so the events go out under `gate`, in the order the holds changed.
    private func holdForStorage(_ key: String, reason: PauseReason) {
        gate.withLock {
            let event = holds.stall(key, reason: reason)
            if inGuest == 0 { holds.guestStopped(at: mach_absolute_time()) }
            if let event { continuation.yield(event) }
        }
        var handles = cpus.map(\.handle)
        kickCPUs(&handles)
    }

    private func releaseStorage(_ key: String) {
        gate.withLock {
            if let event = holds.free(key, at: mach_absolute_time()) { continuation.yield(event) }
            gate.broadcast()
        }
    }

    // On the TPM's queue, which waits and saves again until the state is saved (ADR-0051).
    private func tpmStalled(_ failure: TPM.SaveFailure?) {
        guard let failure else {
            releaseStorage(Self.tpmStateKey)
            return
        }
        holdForStorage(Self.tpmStateKey, reason: failure.pauseReason)
    }

    private static let tpmStateKey = "tpm"

    private func stopThreads() {
        stopping.store(true, ordering: .sequentiallyConsistent)
        tpm?.stop()
        gate.withLock { gate.broadcast() }
        for cpu in cpus {
            cpu.wake()
        }
        var handles = cpus.map(\.handle)
        hv_vcpus_exit(&handles, UInt32(handles.count))
    }

    private func finish() {
        powerSource.onChange(nil)
        tpm?.drain()
        // The disks, the GPU, the network device, the file system and the USB controller work off the vCPU threads, on
        // guest memory that goes with the machine.
        for disk in disks {
            disk.close()
        }
        gpu?.stop()
        usb?.stop()
        networkDevice?.stop()
        fileSystem?.stop()
        running.withLock { _ in network?.link }?.stop()
        hv_vm_destroy()
        // The daemon's commit, revert or next start reads the clock's last offset (ADR-0065).
        realTimeClock?.flush()
        running.withLock { $0 = false }
        continuation.yield(.stopped)
        // The guest agent's connection ends with the guest, and its pumps with it. After the stop, so that a request it
        // leaves unanswered fails on a machine that no longer runs.
        serialPort.reset()
        continuation.finish()
        windowInputContinuation.finish()
    }

    // A press of the power button. The firmware takes no interrupt, so it is dropped there, and a Windows whose display
    // is off only turns the display on, which the runner's input does first (ADR-0049, ADR-0060).
    public func requestStop() async throws {
        guard await canRequestStop else { return }
        genericEvents?.press()
    }

    public func stop() async throws {
        stopThreads()
    }

    public func restore(from savedState: URL) async throws {
        throw HypervisorError.unsupported("restoring saved memory")
    }

    // A shared network ends with the daemon that owned it; the device moves to the one that replaced it.
    public func reconnectNetwork(to sharedNetwork: NetworkLease?) async throws {
        guard let networkDevice, let rebind = running.withLock({ _ in network?.rebind }) else { return }
        let link = try await rebind(sharedNetwork)
        networkDevice.replaceLink(link)
        let previous = running.withLock { _ in
            defer { network?.link = link }
            return network?.link
        }
        previous?.stop()
    }

    public func screenshot(maxPixelSize: Int?) async throws -> Screenshot {
        guard let display else { throw HypervisorError.unsupported("screenshots of a machine without a display") }
        let frame = display.frame
        guard let image = display.png(maxPixelSize: maxPixelSize) else {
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

    // MARK: - Display size (ADR-0044)

    // How long the GPU's driver gets to read a new size: viogpudo asks for it on its configuration interrupt.
    static let acknowledgementTimeout = Duration.seconds(1)

    public func resizeDisplay(to requested: DisplaySpec) async throws -> DisplayDeviceResult {
        guard let gpu, let display else { throw HypervisorError.unsupported("resizing a machine without a display") }
        do {
            try requested.validate(engine: .hypervisor, system: spec.guestSystem)
        } catch {
            return .failed(String(describing: error))
        }
        let change = gpu.setPreferredSize(width: requested.width, height: requested.height)
        var state = change.state
        let deadline = ContinuousClock.now + Self.acknowledgementTimeout
        while state == .announced, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
            guard let current = gpu.state(ofChange: change.number) else {
                return .failed("a later size replaced it")
            }
            state = current
        }
        let result: DisplayDeviceResult =
            switch state {
            case .announced: .pending("no display driver read it within a second")
            case .acknowledged: .acknowledged
            case .pending(let reason): .pending(reason)
            case .failed(let reason): .failed(reason)
            }
        if case .failed = result {
            return result
        }
        display.scale = requested.scale
        return result
    }

    func windowInput(_ action: InputAction) {
        windowInputContinuation.yield(action)
    }

    // The GPU's scanout took a size of the engine's rule; Windows put its pointer somewhere of its own choosing.
    private func displayShows(width: Int, height: Int) {
        input.forgetPointer()
        continuation.yield(.displayChanged(DisplaySpec(width: width, height: height, scale: display?.scale ?? 1)))
    }

    // With every vCPU held and each disk's commands done and synced (ADR-0013, ADR-0046); a revert is a cold boot. The
    // hold runs off the cooperative pool until each copy has its own data (ADR-0053).
    public func snapshot(into directory: URL, includingMemory: Bool) async throws {
        guard !includingMemory else { throw HypervisorError.unsupported("snapshots with memory") }
        if let stall = gate.withLock({ holds.stalls.first }) {
            throw HypervisorError.snapshotFailed(stall.reason.cause)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            snapshotQueue.async { [self] in
                continuation.resume(with: Result { try holdAndCopy(into: directory) })
            }
        }
    }

    private func holdAndCopy(into directory: URL) throws {
        let writable = disks.filter { !$0.isReadOnly }
        let clock = ContinuousClock()
        let started = clock.now
        var splitting = Duration.zero
        var copies: [String] = []
        defer {
            Self.logger.notice(
                "The snapshot held \(self.spec.name, privacy: .public) for \((clock.now - started) / .seconds(1), format: .fixed(precision: 1), privacy: .public) s, \(splitting / .seconds(1), format: .fixed(precision: 1), privacy: .public) s of it splitting the copies of \(copies.joined(separator: ", "), privacy: .public)"
            )
        }
        holdForSnapshot()
        defer { releaseSnapshot() }
        // A command the guest sent before the hold may still be saving the TPM's state.
        while tpm?.isExecuting == true {
            if let stall = gate.withLock({ holds.stalls.first }) {
                throw HypervisorError.snapshotFailed(stall.reason.cause)
            }
            Thread.sleep(forTimeInterval: 0.001)
        }
        defer {
            for disk in writable {
                disk.resume()
            }
        }
        for disk in writable {
            switch disk.quiesce() {
            case .done:
                break
            case .full:
                throw HypervisorError.snapshotFailed(MachineHolds.fullVolume(holding: disk.path))
            case .failed(let error):
                throw HypervisorError.snapshotFailed("cannot flush \(disk.path): \(String(cString: strerror(error)))")
            }
        }
        try Self.flush(boot.variables)
        for file in writable.map({ URL(filePath: $0.path) }) + [boot.variables] {
            let copy = directory.appending(path: file.lastPathComponent)
            do {
                splitting += try diskImages.clone(file, to: copy)
            } catch {
                throw HypervisorError.snapshotFailed("cannot copy \(file.path): \(String(describing: error))")
            }
            copies.append(file.lastPathComponent)
        }
        // A folder of a few small files, which COPYFILE_CLONE_FORCE refuses.
        if let tpmState = boot.tpmState {
            try Self.clone(tpmState, into: directory)
        }
        if let file = boot.realTimeClock, let realTimeClock {
            let copy = directory.appending(path: file.lastPathComponent)
            do {
                try realTimeClock.save(to: copy)
            } catch {
                throw HypervisorError.snapshotFailed("cannot write \(copy.path): \(String(describing: error))")
            }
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

    // On a queue of its own: opening a folder may wait for the person to answer macOS.
    public func setShares(_ shares: [SharedFolder], outside protected: [URL]) async throws -> [ShareStatus] {
        guard let fileServer else { throw HypervisorError.unsupported("shares on a machine without a file system") }
        return await withCheckedContinuation { continuation in
            shareQueue.async { continuation.resume(returning: fileServer.setShares(shares, protected)) }
        }
    }

    public func setRealTimeClock(_ offset: RealTimeClockOffset) async throws {
        guard let realTimeClock else {
            throw HypervisorError.unsupported("setting the clock of a machine that has not started")
        }
        realTimeClock.load(offset.seconds)
    }

    public func connectGuestAgent() async throws -> GuestAgentConnection {
        guard let guestAgent, await isRunning else { throw HypervisorError.guestAgentUnreachable("the machine is off") }
        return try await guestAgent(serialPort.open()) { [weak self] in self?.frozenTime ?? .zero }
    }

    // How long the guest's counter has stood still so far.
    private var frozenTime: Duration {
        Self.duration(ofTicks: gate.withLock { holds.frozenTicks(at: mach_absolute_time()) })
    }

    // The guest's counter, from one reading of the host's, so that it stands exactly still during a hold.
    private var guestTime: Duration {
        Self.duration(ofTicks: gate.withLock { holds.guestTicks(at: mach_absolute_time()) })
    }

    private static func duration(ofTicks ticks: UInt64) -> Duration {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let product = ticks.multipliedFullWidth(by: UInt64(timebase.numer))
        return .nanoseconds(UInt64(timebase.denom).dividingFullWidth(product).quotient)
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

    // On a vCPU thread: what cannot be written, as on a full volume, is dropped.
    func write(_ byte: UInt8) {
        try? handle?.write(contentsOf: Data([byte]))
    }
}
