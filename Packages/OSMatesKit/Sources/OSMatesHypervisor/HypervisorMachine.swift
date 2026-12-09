import CryptoKit
import Darwin
import Foundation
import Hypervisor
import OSMatesApplication
import OSMatesDomain
import OSMatesGPU
import OSMatesScanout
import OSMatesTPM
import Synchronization
import os

// A machine on Hypervisor.framework (ADR-0018). A process has at most one, so it lives in its own worker.
public final class HypervisorMachine: RunningMachine, MachineContext, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")
    // The stored properties are set before vCPU 0 first powers on and read-only after it; `running` guards the rest.
    public let events: AsyncStream<MachineEvent>
    private let continuation: AsyncStream<MachineEvent>.Continuation
    public let windowInputs: AsyncStream<WindowInput>
    private let windowInputContinuation: AsyncStream<WindowInput>.Continuation
    private let spec: VirtualMachineSpec
    // This Mac's, as osmatesd read it (ADR-0221).
    private let macOS: HostMacOS
    // What the machine's saved state records and a restore needs to be the same (ADR-0093 point 12).
    private let engineRevision: String?
    private let boot: FirmwareBoot
    // No device touches a file on a vCPU thread: the consoles append to their log, which a thread of its own writes
    // (ADR-0073), line by line (ADR-0223).
    private let console: ConsoleMerge?
    private let faults: ConsoleFaults
    private let running = Mutex(false)
    // Every vCPU reads it on every exit.
    private let resetCount = Atomic(0)
    // Not .global(), which starts nothing while every cooperative thread is busy. User-initiated for the activity
    // meter's timer, which reads the vCPUs right after it kicks them (ADR-0076).
    private let queue: DispatchQueue
    private let meter: ActivityMeter
    // A snapshot's hold, which lasts as long as APFS takes to give the copies their own data (ADR-0053).
    private let snapshotQueue = DispatchQueue(label: "com.osmates.hypervisor.snapshot", qos: .userInitiated)
    // Where the camera's wakes for its next frame come from (ADR-0198).
    private let cameraWakes = DispatchQueue(label: "com.osmates.hypervisor.camera.wake", qos: .userInitiated)
    private let diskImages: any DiskImageCopier
    private var cpus: [VirtualCPU] = []
    private var firmwareMappings: [(pointer: UnsafeMutableRawPointer, size: Int)] = []
    private(set) var bus = MMIOBus(devices: [])
    // What a reset starts over: the devices with state, and the device tree the firmware reads.
    private var resettable: [any Resettable] = []
    private var deviceTree = Data()
    let gate = MachineGate()
    private var disks: [NVMeController] = []
    private var tpm: (any TPMDevice)?
    private var realTimeClock: PL031?
    private let guestRAM: GuestRAM
    let ram: GuestMemory
    private let identity: MachineIdentity
    // The drives on ports 4 to 8, by drive from 0, which alone hold their discs: an ejected disc closes once its reads
    // end (ADR-0152).
    let drives: [USBMassStorage]
    // The display, when the spec has one: a ramfb for the firmware and a virtio GPU for the OS. The GPU's other
    // scanouts are displays of their own, without a ramfb (ADR-0188), each a port a monitor connects to where the guest
    // draws every scanout (ADR-0226).
    let ramfb: Ramfb?
    let displays: [MachineDisplay]
    var display: MachineDisplay? { displays.first }
    // The guest's cursor shape, which every display's view puts on the Mac's pointer (ADR-0226).
    let cursorShapes = GuestCursorShapes()
    // Which ports have a monitor, and the desktop's layout the pointer maps by (ADR-0226).
    private let desktop: Mutex<DesktopState>
    private var gpu: (any MachineGPU)?
    private(set) var hostVisible: HostVisibleRegion?
    private(set) var framebuffer: HostVisibleRegion?
    // Starts the renderer of the accelerated GPU, which the worker hands the engine (ADR-0193).
    private let makeGPURenderer: HypervisorEngine.GPURendererMaker?
    let input: USBInput
    private var usb: XHCIController?
    // The Mac's devices on the controller's ports for them, when the worker can open devices (ADR-0192).
    private let openUSB: MachineUSBPassthrough.Opener?
    private var usbPassthrough: MachineUSBPassthrough?
    // After `start`, `network` changes only under `running`'s lock.
    private var network: Network?
    private var networkDevice: VirtioNet?
    // The shares' file server, from creation on, and its device (ADR-0043).
    private let fileServer: HypervisorEngine.FileServer?
    private var fileSystem: VirtioFileSystem?
    private let shareQueue = DispatchQueue(label: "com.osmates.hypervisor.shares")
    // The guest agent's channel: Windows' serial port (ADR-0028), or a Linux guest's socket device (ADR-0187).
    let transport: GuestAgentTransport
    private let serialPort: USBSerialPort
    private var socket: VirtioSocket?
    // A Linux guest's hvc0, and the installer's console input that answers its prompts (ADR-0223).
    private var virtioConsole: VirtioConsole?
    private var entropy: VirtioEntropy?
    private var consolePrompts: ConsolePrompts?
    private let guestAgent: HypervisorEngine.GuestAgentEndpoint?
    // The Mac's battery, which the battery and the AC adapter follow, notified through the event selector (ADR-0050).
    private let powerSource: HypervisorEngine.PowerSource
    // The sound of the audio device on port 9, for the whole run (ADR-0099).
    private let sound: MachineSound
    // The camera on port 11 while its setting is on, for a Windows or Linux machine (ADR-0198).
    private let camera: MachineCamera
    private var cameraDevice: USBVideoDevice?
    // The security key on port 12 while its setting is on, which the worker opens at each build (ADR-0199).
    private let makeSecurityKey: HypervisorEngine.SecurityKeyMaker?
    private var securityKey: USBSecurityKey?
    private let makeVideo: HypervisorEngine.VideoMaker?
    private let makeViewSource: HypervisorEngine.ViewSourceMaker?
    // Made at the first view, for the run (ADR-0174).
    private let views = Mutex<(any ViewSource)?>(nil)
    private var genericEvents: GenericEventDevice?
    private var supply: PowerSupply?
    private var interruptController: InterruptController?
    private var variablesFlash: Flash?
    // The VM Generation ID, when the spec has one (ADR-0064).
    private var generationCounter: GenerationCounter?
    // The last reset whose firmware vCPU 0 started: a save waits for a reset under way to get there.
    private let startedResets = Atomic(0)
    private let firmwareDigest = Mutex<Data?>(nil)
    // A suspend saved the machine, whose events then end with `suspended` (ADR-0064).
    private let isSuspended = Atomic(false)
    // Whether this Mac gives a VM EL2; nil gives no machine nested virtualization (ADR-0205).
    private let nestedVirtualization: (any NestedVirtualizationSupport)?
    // How this Mac's GPU aligns a Windows guest's surfaces; nil keeps a Windows machine on the 2D GPU (ADR-0193).
    private let linearTextures: (any LinearTextureSupport)?

    private struct DesktopState {
        var connected: Set<Int>
        // The guest agent's report, which every display takes the pointer by; nil until one came.
        var reported: DesktopLayout?
        var source: DesktopLayoutSource = .device
    }

    // The link the machine's network device is on, and how to get another for a join.
    struct Network {
        var link: HypervisorEngine.NetworkLink
        var rebind: @Sendable (NetworkLease?) async throws -> HypervisorEngine.NetworkLink
        var leave: @Sendable () async -> Void = {}
    }

    init(
        spec: VirtualMachineSpec, boot: FirmwareBoot, powerSource: HypervisorEngine.PowerSource,
        diskImages: any DiskImageCopier, network: Network? = nil, fileServer: HypervisorEngine.FileServer? = nil,
        guestAgent: HypervisorEngine.GuestAgentEndpoint? = nil,
        serialPortID: USBDeviceID, sound: HypervisorEngine.SoundHost? = nil,
        makeVideo: HypervisorEngine.VideoMaker? = nil, makeViewSource: HypervisorEngine.ViewSourceMaker? = nil,
        makeGPURenderer: HypervisorEngine.GPURendererMaker? = nil, consoleLogs: any ConsoleLogs,
        engineRevision: String?, discs: [OpenedDisc?] = [], openUSB: MachineUSBPassthrough.Opener? = nil,
        camera: HypervisorEngine.CameraHost? = nil, makeSecurityKey: HypervisorEngine.SecurityKeyMaker? = nil,
        nestedVirtualization: (any NestedVirtualizationSupport)? = nil,
        linearTextures: (any LinearTextureSupport)? = nil, macOS: HostMacOS = .everyFeature
    ) throws {
        self.spec = spec
        self.macOS = macOS
        self.linearTextures = linearTextures
        self.makeSecurityKey = makeSecurityKey
        self.nestedVirtualization = nestedVirtualization
        self.makeGPURenderer = makeGPURenderer
        self.openUSB = openUSB
        self.makeVideo = makeVideo
        self.makeViewSource = makeViewSource
        self.engineRevision = engineRevision
        self.boot = boot
        self.powerSource = powerSource
        self.diskImages = diskImages
        identity = MachineIdentity(machine: spec.id)
        input = USBInput(sinceHold: { [gate] in gate.sinceLastHold })
        self.network = network
        self.fileServer = fileServer
        self.guestAgent = guestAgent
        transport = GuestAgentTransport(guestSystem: spec.guestSystem)
        serialPort = USBSerialPort(serial: identity.serial(of: "serial/0"), id: serialPortID)
        let (events, continuation) = AsyncStream.makeStream(of: MachineEvent.self)
        (self.events, self.continuation) = (events, continuation)
        drives = try Self.opticalDrives(of: spec, discs: discs, identity: identity, events: continuation)
        self.sound = MachineSound(settings: spec.sound ?? .quiet, host: sound) { continuation.yield($0) }
        self.camera = MachineCamera(settings: spec.camera ?? .off, host: camera) { continuation.yield($0) }
        let faults = ConsoleFaults { continuation.yield(.guestKernelFault($0)) }
        self.faults = faults
        console = try spec.serialConsoleLog.map { log in
            ConsoleMerge(log: try consoleLogs.open(log, lines: faults.read))
        }
        (windowInputs, windowInputContinuation) = AsyncStream.makeStream(of: WindowInput.self)
        let guestRAM = try GuestRAM(base: MemoryMap.ram, size: spec.memorySize)
        self.guestRAM = guestRAM
        let ram = guestRAM.memory
        self.ram = ram
        let ramfb = spec.display == nil ? nil : Ramfb(memory: ram)
        self.ramfb = ramfb
        let scale = spec.display?.scale ?? 1
        displays =
            ramfb.map { ramfb in
                [MachineDisplay(ramfb: ramfb, scale: scale)]
                    + (1..<max(spec.scanouts, 1)).map { _ in MachineDisplay(ramfb: nil, scale: scale) }
            } ?? []
        let connected = Set(0..<max(spec.displays, 1))
        desktop = Mutex(DesktopState(connected: connected))
        for (index, display) in displays.enumerated() {
            display.setConnected(connected.contains(index))
        }
        let queue = DispatchQueue(label: "com.osmates.hypervisor.machine", qos: .userInitiated)
        self.queue = queue
        meter = ActivityMeter(queue: queue, readsGuestTime: VirtualCPU.waitTimeReader(on: macOS) != nil)
    }

    deinit {
        for mapping in firmwareMappings {
            munmap(mapping.pointer, mapping.size)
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

    public var activity: MachineActivity? {
        get async { meter.activity }
    }

    var resets: Int {
        resetCount.load(ordering: .sequentiallyConsistent)
    }

    public func start() async throws {
        try await build(accelerated: spec.hasAcceleratedGraphics)
        ram.write(deviceTree, at: MemoryMap.ram)
        _ = cpus[0].powerOn(entry: MemoryMap.codeFlash, context: MemoryMap.ram, generation: 0)
        sound.announce()
        followCameraSetting()
        plugSecurityKey()
        watchDisplaySource()
    }

    // A Windows guest with its virtio GPU, whose display the engine checks twice a second watched or not (ADR-0114).
    var checksDisplaySource: Bool {
        spec.guestSystem == .windows && display != nil && spec.hasVirtioGPU
    }

    // Ends with the machine.
    private func watchDisplaySource() {
        guard checksDisplaySource else { return }
        Task { [weak self] in
            while true {
                guard let self, self.running.withLock({ $0 }), let display = self.display else { return }
                if let source = display.checkSource() {
                    self.continuation.yield(.displaySourceChanged(source))
                }
                try? await Task.sleep(for: MachineDisplay.sampleInterval)
            }
        }
    }

    // Writes nothing into guest memory: a restore reads the saved image into memory nothing touched (ADR-0064).
    // `accelerated` is the spec's 3D setting for a start, and for a restore the GPU the save had.
    private func build(
        accelerated: Bool, restoring: Bool = false, tpmVolatileState volatileState: Data? = nil
    ) async throws {
        // A start and a restore alike make the vCPUs and SMBIOS from the machine's processor (ADR-0096).
        guard let processor = boot.processor else { throw VirtualMachineSpecError.noProcessor }
        // A TPM whose state is damaged stops the start before any VM exists (ADR-0051).
        let tpmInterface = TPMInterfaceKind(guestSystem: spec.guestSystem)
        let trustedPlatformModule = try boot.tpmState.map { state in
            try TPM(state: state, bufferSize: tpmInterface.bufferSize, restoring: volatileState) { [weak self] in
                self?.tpmStalled($0)
            }
        }
        let limits = try HypervisorLimits.host()
        // Only an entitled process may ask, so the log keeps them for diagnostics (ADR-0100 point 4).
        Self.logger.notice(
            "Hypervisor.framework on this Mac: \(limits.maximumCPUCount) vCPUs, guest addresses of \(limits.defaultAddressBits) to \(limits.maximumAddressBits) bits, a \(limits.redistributorRegionSize >> 20) MiB redistributor region"
        )
        let graphics = Self.acceleratedGraphics(
            for: spec, accelerated: accelerated, displays: displays.count, connected: connectedDisplays.count,
            limits: limits, linearTextures: linearTextures, makeRenderer: makeGPURenderer)
        if restoring, accelerated, graphics == nil {
            throw MachineRestoreFailure.notRestored(
                "its memory holds the GPU with 3D acceleration, which this run could not start; the log says why")
        }
        // A build that does not finish lets the renderer go, as virglrenderer keeps one renderer a process.
        var isBuilt = false
        defer {
            if !isBuilt { graphics?.gpu.stop() }
        }
        let addressBits = try limits.addressBits(
            cpuCount: spec.cpuCount, memorySize: spec.memorySize, highWindow: graphics?.highWindow)
        let hasEL2 = spec.nestedVirtualization == true
        let addressSpace = try VirtualMachineConfiguration(
            addressBits: addressBits, nestedVirtualization: hasEL2, granule: graphics?.granule ?? .sixteenKiB
        ).make(support: nestedVirtualization)
        try check(hv_vm_create(addressSpace), "hv_vm_create")
        let interruptController = try InterruptController()
        let el2 = hasEL2 ? try GuestEL2.host() : nil
        if let el2 {
            Self.logger.notice(
                "\(self.spec.name, privacy: .public) runs at EL2: the GIC's maintenance interrupt is INTID \(el2.maintenanceInterrupt), the EL2 physical timer's \(el2.physicalTimerInterrupt) (ADR-0205)"
            )
        }
        self.interruptController = interruptController
        let tpmInterrupt = interruptController.firstSPI + MemoryMap.tpmInterrupt
        let tpm = trustedPlatformModule.map {
            tpmInterface.makeDevice(tpm: $0) { level in hv_gic_set_spi(tpmInterrupt, level) }
        }
        self.tpm = tpm
        try guestRAM.map()
        let code = try Flash(
            base: MemoryMap.codeFlash, memory: map(file: boot.code, writable: false), size: MemoryMap.flashSize,
            writable: false)
        let variables = try Flash(
            base: MemoryMap.variablesFlash, memory: map(file: boot.variables, writable: true),
            size: MemoryMap.flashSize, writable: true)
        try code.mapForReading()
        try variables.mapForReading()
        variablesFlash = variables
        let console = console
        let uart = PL011(base: MemoryMap.uart) { byte in
            withUnsafeBytes(of: byte) { console?.append($0, from: .uart) }
        }
        let realTimeClock = PL031(base: MemoryMap.rtc, file: boot.realTimeClock)
        self.realTimeClock = realTimeClock
        let caches = Self.processorCaches()
        let tables = ACPITables(
            cpuCount: spec.cpuCount, caches: caches, interruptController: interruptController, tpm: tpm?.kind,
            batterySerial: identity.serial(of: "battery/0"), hasGenerationCounter: spec.generation != nil,
            highPCIMemory: graphics?.highWindow, el2: el2)
        let generationCounter = spec.generation.map { GenerationCounter(memory: ram, generation: $0) }
        self.generationCounter = generationCounter
        let firstSPI = interruptController.firstSPI
        // Whether the machine has a battery is decided here, for the whole run.
        let battery = powerSource.battery()
        let eventInterrupt = firstSPI + MemoryMap.genericEventInterrupt
        let events = GenericEventDevice(
            line: { level in hv_gic_set_spi(eventInterrupt, level) },
            isLineEnabled: { InterruptController.isEnabled(eventInterrupt) })
        let supply = PowerSupply(battery: battery) { events.raise($0) }
        genericEvents = events
        self.supply = supply
        let sendMessage: @Sendable (UInt64, UInt32) -> Void = { address, data in
            hv_gic_send_msi(address, data)
        }
        let legacyLines = PCILegacyLines { line, level in hv_gic_set_spi(firstSPI + line, level) }
        func interruptLine(forSlot slot: Int, below: Bool = false) -> @Sendable (Bool) -> Void {
            legacyLines.line(forSlot: slot, below: below)
        }
        // Windows has no sleep state on the engine, and its installed USB devices stay where they were (ADR-0178).
        let usbBelowRootPort = spec.guestSystem != .windows
        let virtioPowerManaged = spec.guestSystem != .windows
        let ports = try XHCIController.ports(
            fixed: [input.keyboard, input.tablet, serialPort], discs: drives,
            trailing: [USBAudioDevice(sound: sound), input.mouse])
        // The camera comes and goes on its own port with its setting (ADR-0198).
        let cameraDevice =
            spec.takesCamera
            ? USBVideoDevice(
                source: camera, serial: identity.serial(of: "camera/0"),
                now: { [weak self] in self?.gate.guestTime ?? .zero },
                after: { [wakes = cameraWakes] delay, work in
                    wakes.asyncAfter(deadline: .now() + .nanoseconds(Int(delay / .nanoseconds(1))), execute: work)
                }) : nil
        self.cameraDevice = cameraDevice
        // The security key, while its setting is on, with the passkeys its file holds (ADR-0199).
        let securityKey = try spec.securityKey.map { file in
            guard let makeSecurityKey else { throw HypervisorError.unsupported("a security key in this process") }
            return USBSecurityKey(
                link: try makeSecurityKey(spec, file), serial: identity.serial(of: "security-key/0"))
        }
        self.securityKey = securityKey
        var switched: [Int: any USBDevice] = [:]
        switched[XHCIController.cameraPort] = cameraDevice
        switched[XHCIController.securityKeyPort] = securityKey
        // A remote wakeup waits by the guest's counter, which a hold stops (ADR-0059).
        let usb = XHCIController(
            memory: ram, devices: ports, switched: switched,
            interruptLine: interruptLine(forSlot: PCISlots.usb, below: usbBelowRootPort), sendMessage: sendMessage,
            guestClock: { [weak self] in self?.gate.guestTime ?? .zero }, expressEndpoint: usbBelowRootPort)
        self.usb = usb
        usbPassthrough = openUSB.map { open in
            MachineUSBPassthrough(
                controller: usb, open: open,
                limit: USBNetworkLimit(egress: spec.egressPolicy.mode, sandbox: spec.isSandbox == true)
            ) { [continuation] registryID in
                continuation.yield(.usbDeviceLeft(registryID: registryID))
            }
        }
        let diskSpecs = spec.disks
        let linuxDevices = transport == .socket
        guard
            let slots = PCISlots(
                diskCount: diskSpecs.count, socket: linuxDevices, console: linuxDevices, entropy: linuxDevices)
        else {
            throw HypervisorError.unsupported("more than \(PCISlots.diskLimit - (linuxDevices ? 3 : 0)) disks")
        }
        var functions: [Int: any PCIFunction & StatefulDevice] = [
            PCISlots.usb:
                usbBelowRootPort ? PCIRootPort(below: usb, interruptLine: interruptLine(forSlot: PCISlots.usb)) : usb
        ]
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
        if let graphics, let size = spec.display, let slot = slots.gpu(of: spec) {
            let page = graphics.granule.bytes
            let gpu = AcceleratedVirtioGPU(
                memory: ram, ram: guestRAM, gpu: graphics.gpu, display: size, system: spec.guestSystem,
                connected: connectedDisplays.count, highDynamicRange: spec.highDynamicRange == true,
                hostVisible: graphics.highWindow.map { HostVisibleRegion(window: $0, page: page) },
                framebuffer: spec.guestSystem == .windows
                    ? graphics.highWindow.map { AcceleratedVirtioGPU.framebuffer(window: $0, page: page) } : nil,
                powerManaged: virtioPowerManaged,
                venusDriverReady: { [continuation] in continuation.yield(.gpuDriverReady(blobAlignment: $0)) },
                interruptLine: interruptLine(forSlot: slot), sendMessage: sendMessage)
            // Only the first display's size is the machine's (ADR-0044, ADR-0188).
            let shown = AcceleratedDisplays(
                displays: displays, sources: gpu.scanouts,
                sizeChanged: { [weak self] width, height in self?.displayShows(width: width, height: height) })
            graphics.gpu.onDisplayChange { scanout, change in shown.take(change, on: scanout) }
            graphics.gpu.onCursorShape { [cursorShapes] scanout, shape in
                guard let shape, let image = GuestCursorShape.image(of: shape.pixels) else {
                    return cursorShapes.hide(on: scanout)
                }
                cursorShapes.set(image, hotX: shape.hotX, hotY: shape.hotY, on: scanout)
            }
            self.gpu = gpu
            hostVisible = gpu.hostVisible
            framebuffer = gpu.framebuffer
            functions[slot] = gpu
        } else if let display, let size = spec.display, let slot = slots.gpu(of: spec) {
            let gpu = VirtioGPU(
                memory: ram, width: size.width, height: size.height, scale: size.scale, system: spec.guestSystem,
                highDynamicRange: spec.highDynamicRange == true, scanouts: displays.count,
                ports: spec.hasDisplayPorts, connected: connectedDisplays.count,
                presented: { [weak self] scanout, width, height, isDrawn in
                    self?.displays[scanout].gpuPresented(width: width, height: height, isDrawn: isDrawn)
                },
                changed: { [weak self] scanout in self?.displays[scanout].changed() },
                cursorChanged: { [cursorShapes] scanout, shape in
                    guard let shape else { return cursorShapes.hide(on: scanout) }
                    cursorShapes.set(shape.image, hotX: shape.hotX, hotY: shape.hotY, on: scanout)
                }, powerManaged: virtioPowerManaged, interruptLine: interruptLine(forSlot: slot),
                sendMessage: sendMessage)
            // Only the first display's size is the machine's (ADR-0044, ADR-0188).
            display.attach(gpu) { [weak self] width, height in self?.displayShows(width: width, height: height) }
            for (index, other) in displays.enumerated().dropFirst() {
                other.attach(gpu.display(index))
            }
            self.gpu = gpu
            functions[slot] = gpu
        }
        if let attachment = spec.network, let link = network?.link {
            let device = VirtioNet(
                memory: ram, macAddress: attachment.macAddress, link: link, powerManaged: virtioPowerManaged,
                interruptLine: interruptLine(forSlot: slots.network), sendMessage: sendMessage)
            networkDevice = device
            functions[slots.network] = device
        }
        if let fileServer {
            let device = VirtioFileSystem(
                memory: ram, server: fileServer, powerManaged: virtioPowerManaged,
                interruptLine: interruptLine(forSlot: slots.fileSystem), sendMessage: sendMessage)
            fileSystem = device
            functions[slots.fileSystem] = device
        }
        if let slot = slots.socket {
            let device = VirtioSocket(
                memory: ram, powerManaged: virtioPowerManaged, interruptLine: interruptLine(forSlot: slot),
                sendMessage: sendMessage)
            socket = device
            functions[slot] = device
        }
        if let slot = slots.console {
            let prompts = spec.consoleInput.map { words in
                ConsolePrompts(words, type: { [weak self] reply in self?.virtioConsole?.receive(reply) })
            }
            let device = VirtioConsole(
                memory: ram, powerManaged: virtioPowerManaged,
                output: { bytes in
                    console?.append(bytes, from: .virtio)
                    prompts?.read(bytes)
                }, interruptLine: interruptLine(forSlot: slot), sendMessage: sendMessage)
            consolePrompts = prompts
            virtioConsole = device
            functions[slot] = device
        }
        if let slot = slots.entropy {
            let device = VirtioEntropy(
                memory: ram, powerManaged: virtioPowerManaged, interruptLine: interruptLine(forSlot: slot),
                sendMessage: sendMessage)
            entropy = device
            functions[slot] = device
        }
        let pci = PCIHost(devices: functions)

        // Written where vCPU 0 enters the firmware, by `start` and each reset, never by a restore.
        deviceTree = MachineDescription(
            cpuCount: spec.cpuCount, memorySize: spec.memorySize, interruptController: interruptController,
            tpm: tpm?.kind, highPCIMemory: graphics?.highWindow, el2: el2
        ).deviceTree().encoded()

        cpus = (0..<spec.cpuCount).map {
            VirtualCPU(index: $0, processorID: processor.midr, machine: self, hasEL2: hasEL2, macOS: macOS)
        }
        running.withLock { $0 = true }
        try await startThreads()
        // Nothing below throws: the vCPUs wait for vCPU 0 to power on.
        let configuration = FirmwareConfiguration(
            base: MemoryMap.firmwareConfiguration, memory: ram, items: BootManagerWait.items,
            files: [ramfb?.file].compactMap(\.self) + tables.files() + (generationCounter?.files ?? [])
                + SMBIOSTables(spec: spec, processor: processor, caches: caches).files() + BootManagerWait.files)
        let trustedPlatform: [any MMIODevice] = tpm.map { [$0, PhysicalPresence()] } ?? []
        let highWindow: [any MMIODevice] =
            graphics?.highWindow.map { [PCIMemoryWindow(host: pci, base: $0.lowerBound, size: UInt64($0.count))] } ?? []
        bus = MMIOBus(
            devices: [
                code, variables, uart, realTimeClock, configuration, pci, PCIMemoryWindow(host: pci),
                events, supply,
            ] + trustedPlatform + highWindow)
        let optional: [(any Resettable)?] = [ramfb, tpm, generationCounter]
        resettable = [code, variables, uart, configuration, pci, events] + optional.compactMap(\.self)
        if !restoring {
            followTheBattery()
        }
        isBuilt = true
    }

    // Without them the guest is told of no cache, as before ADR-0076.
    private static func processorCaches() -> [ProcessorCache] {
        do {
            return try ProcessorCache.hypervisor()
        } catch {
            logger.error("The vCPU's caches cannot be read: \(String(describing: error), privacy: .public)")
            return []
        }
    }

    private func followTheBattery() {
        guard let supply, supply.devices != 0 else { return }
        let source = powerSource
        source.onChange { supply.update(source.battery()) }
    }

    // The drives are USB devices for the run, whatever discs come and go; a required drive's disc is there or the
    // machine is not made (ADR-0152).
    private static func opticalDrives(
        of spec: VirtualMachineSpec, discs: [OpenedDisc?], identity: MachineIdentity,
        events: AsyncStream<MachineEvent>.Continuation
    ) throws -> [USBMassStorage] {
        try (spec.discDrives ?? []).enumerated().map { index, drive in
            let disc = discs.indices.contains(index) ? discs[index] : nil
            if drive.required, disc == nil {
                throw HypervisorError.diskUnavailable(drive.disc?.path ?? "drive \(index + 1)", "it did not open")
            }
            let serial = identity.serial(of: "optical/\(index)")
            return USBMassStorage(
                drive: OpticalDrive(disc: disc.map { OpticalDisc($0) }, serial: serial), serial: serial
            ) { ejected in events.yield(.discEjectedByGuest(drive: index, disc: ejected.image)) }
        }
    }

    public var takesDiscs: Bool {
        get async { !(spec.discDrives ?? []).isEmpty }
    }

    // The drive reads the descriptor itself.
    public func prepareDisc(_ disc: OpenedDisc, for index: Int, within limit: Duration) async throws
        -> any PreparedDisc
    {
        _ = try discDrive(index)
        return ReadyDisc(disc)
    }

    public func insertDisc(_ disc: any PreparedDisc, into index: Int, within limit: Duration) async throws
        -> DiscStatus
    {
        let drive = try discDrive(index)
        drive.insert(OpticalDisc(disc.opened))
        return DiscStatus(drive: index + 1, disc: disc.opened.path, isHeldByGuest: drive.disc.isHeld)
    }

    public func ejectDisc(from index: Int, force: Bool) async throws -> DiscEject {
        switch try discDrive(index).eject(force: force) {
        case .ejected: .ejected
        case .askedGuest: .askedGuest
        case .empty: .empty
        }
    }

    public func discs() async -> [DiscStatus] {
        drives.enumerated().map { index, drive in
            let (disc, isHeld) = drive.disc
            return DiscStatus(drive: index + 1, disc: disc?.image.path, isHeldByGuest: isHeld)
        }
    }

    // MARK: - USB passthrough (ADR-0192)

    public var usbRefusal: USBRefusal? {
        get async { openUSB == nil ? .notOnThisEngine : nil }
    }

    public func attachUSB(_ device: HostUSBDevice) async throws {
        guard openUSB != nil else { throw USBRefusal.notOnThisEngine }
        guard running.withLock({ $0 }), !isStopping, let usbPassthrough else {
            throw USBAttachFailure.refused("the machine is not running")
        }
        try await usbPassthrough.attach(device)
    }

    public func detachUSB(registryID: UInt64) async throws {
        usbPassthrough?.detach(registryID)
    }

    public func limitUSB(_ limit: USBNetworkLimit?) async -> [UInt64: USBRefusal] {
        usbPassthrough?.limit(limit) ?? [:]
    }

    private func discDrive(_ index: Int) throws -> USBMassStorage {
        guard running.withLock({ $0 }) else {
            throw HypervisorError.unsupported("changing a disc of a stopped machine")
        }
        guard drives.indices.contains(index) else { throw HypervisorError.unsupported("disc drive \(index + 1)") }
        return drives[index]
    }

    // Every vCPU exists before any runs, because the interrupt controller's topology is fixed once one does.
    private func startThreads() async throws {
        let cpus = cpus
        let threads = DispatchGroup()
        let creation = await withCheckedContinuation { continuation in
            queue.async {
                // Ahead of the Mac's default-QoS work, behind its interface (ADR-0070).
                continuation.resume(
                    returning: Result {
                        try VirtualCPUThreads.start(cpus, qualityOfService: .userInitiated, running: threads)
                    })
            }
        }
        do {
            try creation.get()
        } catch {
            stopThreads()
            throw error
        }
        meter.start(cpus)
        threads.notify(queue: queue) { [self] in finish() }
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
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    private func restart(generation: Int) {
        // A vCPU leaves the guest when kicked, and finds the reset before it enters again.
        while cpus.contains(where: \.isPoweredOn), !isStopping {
            VirtualCPU.kick(cpus)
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
        for display in displays {
            display.guestRestarted()
        }
        // The firmware and the boot draw on display 0 alone, which is the whole tablet until the agent reports again.
        desktop.withLock { state in
            state.reported = nil
            state.source = .device
        }
        followPointerAccess()
        do {
            try tpm?.restartTPM()
        } catch {
            fail(String(describing: error))
            return
        }
        ram.write(deviceTree, at: MemoryMap.ram)
        _ = cpus[0].powerOn(entry: MemoryMap.codeFlash, context: MemoryMap.ram, generation: generation)
        startedResets.store(generation, ordering: .sequentiallyConsistent)
        faults.guestRestarted()
        continuation.yield(.restarted(lastScreen: lastScreen))
    }

    func fail(_ reason: String) {
        continuation.yield(.failed(reason))
        stopThreads()
    }

    // The person's pause: the guest's counter stands still from when the last vCPU leaves, as for a full volume; returns
    // once none runs the guest (ADR-0048).
    public func pause() async throws {
        guard await hold({ $0.holdForPerson() }) else {
            throw HypervisorError.unsupported("pausing a stopped machine")
        }
    }

    public func resume() async throws {
        gate.change { holds, now in
            if let event = holds.releasePerson(at: now) { continuation.yield(event) }
        }
    }

    // No disk sync: a guest's Flush already reaches permanent storage (ADR-0046 point 7, ADR-0109).
    public func holdForHostSleep() async -> Bool {
        await hold { $0.holdForSleep() }
    }

    public func releaseHostSleep() async {
        gate.change { holds, now in
            if let event = holds.releaseSleep(at: now) { continuation.yield(event) }
        }
    }

    // Returns once no vCPU runs the guest; false for a machine that does not run.
    private func hold(_ take: (inout MachineHolds) -> MachineEvent?) async -> Bool {
        guard running.withLock({ $0 }), !isStopping else { return false }
        gate.change { holds, _ in
            if let event = take(&holds) { continuation.yield(event) }
        }
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                gate.waitForVCPUsToLeave(cpus)
                continuation.resume()
            }
        }
        return true
    }

    // A guest whose write the volume refused waits at it and answers nothing until there is room (ADR-0046).
    public func resumeForShutdown(within limit: Duration) async throws {
        throw HypervisorError.unsupported("lifting a hold for room: the guest waits at its failed write")
    }

    // Each store calls from a queue of its own, so the events go out under `gate`, in the order the holds changed.
    private func holdForStorage(_ key: String, reason: PauseReason) {
        gate.change { holds, _ in
            if let event = holds.stall(key, reason: reason) { continuation.yield(event) }
        }
        VirtualCPU.kick(cpus)
    }

    private func releaseStorage(_ key: String) {
        gate.change { holds, now in
            if let event = holds.free(key, at: now) { continuation.yield(event) }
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
        meter.stop()
        gate.stop()
        tpm?.stop()
        VirtualCPU.kick(cpus)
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
        usbPassthrough?.stop()
        usb?.stop()
        sound.stop()
        camera.stop()
        securityKey?.stop()
        networkDevice?.stop()
        fileSystem?.stop()
        socket?.stop()
        virtioConsole?.stop()
        entropy?.stop()
        running.withLock { _ in network?.link }?.stop()
        hv_vm_destroy()
        // The daemon's commit, revert or next start reads the clock's last offset (ADR-0065), and the console's end.
        realTimeClock?.flush()
        console?.close()
        consolePrompts?.end()
        running.withLock { $0 = false }
        continuation.yield(isSuspended.load(ordering: .sequentiallyConsistent) ? .suspended : .stopped)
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

    // MARK: - Saved states (ADR-0064)

    // A machine of another shape is refused before anything is made; one whose state this host does not take is torn
    // down before its guest runs. Either is notRestored (ADR-0064).
    // An engine run is never detached: its policy applies in its filter.
    public func restore(
        from savedState: SavedStateFiles, detached: Bool, onceRead: @escaping @Sendable () throws -> Void
    ) async throws -> RestoredMemory {
        let state: MachineState
        let saved: MachineState.Machine
        // Nothing is built yet, so a state that does not fit lets the machine boot instead (ADR-0079).
        do {
            state = try MachineState.read(from: savedState.machineState)
            if let problem = state.formatProblem(engineRevision: engineRevision) {
                throw HypervisorError.savedStateUnusable(problem)
            }
            guard let machine = state.machine else {
                throw HypervisorError.savedStateUnusable("it holds the processors and memory but no machine")
            }
            saved = machine
            let problems = saved.shape.problems(on: try shape())
            guard problems.isEmpty else { throw HypervisorError.savedStateUnusable(problems.joined(separator: "; ")) }
        } catch {
            throw MachineRestoreFailure.notRestored(String(describing: error))
        }
        let clock = ContinuousClock()
        let started = clock.now
        gate.change { holds, _ in holds.holdForSnapshot() }
        do {
            try await build(
                accelerated: saved.hasAcceleratedGPU, restoring: true, tpmVolatileState: saved.tpmVolatileState)
            let read: Int
            let path: InterruptController.RestorePath
            let notifies: Bool
            // The hold keeps the guest from running, so a state this host does not take leaves a suspension in place.
            do {
                read = try MemoryImage.read(from: savedState.memory, into: ram)
                path = try restoreProcessors(state)
                notifies = try restoreDevices(saved)
            } catch {
                throw MachineRestoreFailure.notRestored(String(describing: error))
            }
            try onceRead()
            for disk in disks {
                disk.resume()
            }
            // The ports take this run's connections, which a change while the machine was saved may have moved; a
            // difference is a hot-plug the guest hears of as it runs again (ADR-0226).
            if spec.hasDisplayPorts {
                gpu?.setConnections(connectedDisplays, places: [:])
            }
            resumeDevices()
            gate.releaseSnapshot()
            for display in displays {
                display.announceRestoredScanout()
            }
            sound.announce()
            followCameraSetting()
            plugSecurityKey()
            watchDisplaySource()
            if notifies { genericEvents?.raise(.generation) }
            Self.logger.notice(
                "Restored \(self.spec.name, privacy: .public) from memory saved \(state.savedAt.formatted(.iso8601), privacy: .public) on \(state.hostBuild, privacy: .public), \(read >> 20) MiB, the GIC through its \(path.rawValue, privacy: .public), in \((clock.now - started) / .seconds(1), format: .fixed(precision: 2), privacy: .public) s"
            )
            return RestoredMemory(
                savedAt: state.savedAt, interruptController: path == .data ? .frameworkState : .registers)
        } catch {
            stopThreads()
            throw error
        }
    }

    // A Windows guest's accelerated GPU has the Direct3D capability set, which its 3D driver needs (ADR-0193).
    public var virtioGPU: VirtioGPUKind? {
        get async {
            switch gpu {
            case is AcceleratedVirtioGPU: .accelerated
            case is VirtioGPU: .standard
            default: nil
            }
        }
    }

    // Saved devices without the GPU would have to come back without it at every restore (ADR-0114). The accelerated
    // GPU saves only once its driver let it go, which only a Windows guest's agent can ask for (ADR-0248).
    public var memorySaving: MemorySaving {
        get async {
            if spec.basicDisplay == true {
                return .unsupported("it runs on its basic display, without its virtio GPU")
            }
            guard gpu is AcceleratedVirtioGPU else { return .supported }
            return spec.guestSystem == .windows ? .whileGuestStopsGPU : .unsupported(AcceleratedGraphics.memoryNotSaved)
        }
    }

    // As a snapshot's save, without the disks' copies; the hold then stays, and the vCPUs end without running the
    // guest again, nor do the disks or other devices take the requests rung meanwhile, which the saved queues hold
    // (ADR-0064).
    public func suspend(into files: SavedStateFiles, commit: @escaping @Sendable (SavedMachine) throws -> Void)
        async throws -> SavedMachine
    {
        if let stall = gate.read({ holds, _ in holds.stalls.first }) {
            throw HypervisorError.snapshotFailed(stall.reason.cause)
        }
        await awaitGPULetGo()
        return try await withCheckedThrowingContinuation { continuation in
            snapshotQueue.async { [self] in
                continuation.resume(with: Result { try holdAndSuspend(into: files, commit: commit) })
            }
        }
    }

    static let gpuLetGoWait = Duration.seconds(10)

    // A 3D driver that Windows stopped ends its contexts as the programs that used the GPU let go of it, which can come
    // after the stop returned; the guest runs meanwhile (ADR-0248).
    private func awaitGPULetGo() async {
        guard let gpu = gpu as? AcceleratedVirtioGPU else { return }
        let clock = ContinuousClock()
        let end = clock.now + Self.gpuLetGoWait
        while !gpu.holdsNoContext, clock.now < end {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    private func holdAndSuspend(into files: SavedStateFiles, commit: (SavedMachine) throws -> Void) throws
        -> SavedMachine
    {
        let clock = ContinuousClock()
        let started = clock.now
        try holdBetweenResets(savingMemory: true)
        var isSaved = false
        defer {
            if !isSaved {
                resumeDevices()
                for disk in disks {
                    disk.resume()
                }
                gate.releaseSnapshot()
            }
        }
        try settle(disks)
        quiesceDevices()
        let saved = try save(into: files)
        try variablesFlash?.synchronize()
        try Self.flush(boot.variables)
        // A forced stop during the save turned the machine off: it ends stopped, not suspended.
        guard !isStopping else { throw HypervisorError.snapshotFailed("the machine was turned off during the save") }
        try commit(saved)
        isSaved = true
        isSuspended.store(true, ordering: .sequentiallyConsistent)
        Self.logger.notice(
            "Suspended \(self.spec.name, privacy: .public): held \((clock.now - started) / .seconds(1), format: .fixed(precision: 1), privacy: .public) s, \(saved.bytes >> 20) MiB saved"
        )
        stopThreads()
        return saved
    }

    private var processors: MachineProcessors? {
        interruptController.map { MachineProcessors(cpus: cpus, interruptController: $0) }
    }

    private func restoreProcessors(_ state: MachineState) throws -> InterruptController.RestorePath {
        guard let processors, let interruptController else {
            throw HypervisorError.savedStateUnusable("the machine has no processors to restore")
        }
        // A vCPU with EL2 has no SME (ADR-0205).
        let host = MachineState.Host(
            processor: try ProcessorIdentity.host(midr: cpus[0].midr, features: try processors.features()),
            cpuCount: cpus.count, interrupts: interruptController.layout,
            streamingVectorLength: cpus[0].hasEL2 ? nil : VirtualCPU.streamingVectorLength,
            systemRegisters: Set(cpus[0].acceptedRegisters.map { UInt32($0.rawValue) }),
            hypervisorInterfaceRegisters: Set(cpus[0].acceptedHypervisorInterface.map(\.id)),
            engineRevision: engineRevision, macOS: macOS)
        let offset = gate.continueCounter(from: state.guestCounter)
        return try processors.restore(state, on: host, counterOffset: offset)
    }

    // After the GIC, so that the lines the devices drive again reach it; true when the generation changed.
    private func restoreDevices(_ saved: MachineState.Machine) throws -> Bool {
        guard saved.devices.count == bus.devices.count else {
            throw HypervisorError.savedStateUnusable(
                "it has \(saved.devices.count) devices on the memory bus, and the machine \(bus.devices.count)")
        }
        for (device, state) in zip(bus.devices, saved.devices) {
            try device.restore(state)
        }
        guard saved.displays.count == displays.count else {
            throw HypervisorError.savedStateUnusable(
                "it has \(saved.displays.count) displays, and the machine \(displays.count)")
        }
        for (display, state) in zip(displays, saved.displays) {
            try display.restore(state)
        }
        let notifies = try saved.generation.map { try generationCounter?.restore($0) ?? false } ?? false
        input.releaseAfterRestore()
        followTheBattery()
        return notifies
    }

    // The disks quiesce in the snapshot's own step.
    private func quiesceDevices() {
        genericEvents?.quiesce()
        usb?.quiesce()
        networkDevice?.quiesce()
        gpu?.quiesce()
        fileSystem?.quiesce()
        socket?.quiesce()
        virtioConsole?.quiesce()
        entropy?.quiesce()
    }

    private func resumeDevices() {
        entropy?.resume()
        virtioConsole?.resume()
        socket?.resume()
        fileSystem?.resume()
        gpu?.resume()
        networkDevice?.resume()
        usb?.resume()
        genericEvents?.resume()
    }

    private func shape() throws -> MachineState.Shape {
        MachineState.Shape(
            cpuCount: spec.cpuCount, memorySize: spec.memorySize,
            disks: spec.disks.map { MachineState.Disk(isReadOnly: $0.readOnly) },
            discDrives: spec.discDrives?.count ?? 0,
            displays: displays.count, macAddress: spec.network?.macAddress.description,
            hasTPM: boot.tpmState != nil, hasGenerationCounter: spec.generation != nil, firmware: try firmware(),
            nestedVirtualization: spec.nestedVirtualization == true ? true : nil)
    }

    // Read once a run: the firmware does not change while it runs.
    private func firmware() throws -> Data {
        if let digest = firmwareDigest.withLock({ $0 }) { return digest }
        let contents: Data
        do {
            contents = try Data(contentsOf: boot.code, options: .alwaysMapped)
        } catch {
            throw HypervisorError.firmwareUnavailable(boot.code.path, error.localizedDescription)
        }
        let digest = Data(SHA256.hash(data: contents))
        firmwareDigest.withLock { $0 = digest }
        return digest
    }

    public func detachNetwork() async {}
    public func attachNetwork() async {}

    // A join after the Mac woke or osmatesd restarted: the device moves to a new link, on the network it has unless the
    // lease names the one that replaced it (ADR-0010, ADR-0109).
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

    // The link's interface stops, and the run lets go of the network it joined (ADR-0078, amended 2026-12-08).
    public func leaveNetwork() async {
        guard let networkDevice, let current = running.withLock({ _ in network }) else { return }
        let unlinked = HypervisorEngine.NetworkLink.unlinked(maximumFrameSize: current.link.maximumFrameSize)
        networkDevice.dropLink(for: unlinked)
        let previous = running.withLock { _ in
            defer { network?.link = unlinked }
            return network?.link
        }
        previous?.stop()
        await current.leave()
    }

    // Displays count from 0; one the machine lacks throws (ADR-0188), as does a port without a monitor (ADR-0226).
    private func display(_ index: Int, for what: String) throws -> MachineDisplay {
        guard !displays.isEmpty else { throw HypervisorError.unsupported(what) }
        guard displays.indices.contains(index) else {
            throw DisplayError.noSuchDisplay(index: index, count: displays.count)
        }
        let connected = connectedDisplays
        guard connected.contains(index) else { throw DisplayError.notConnected(index: index, connected: connected) }
        return displays[index]
    }

    // A full screenshot is of the size the display settles at, with its frame; a thumbnail has none (ADR-0108). A
    // display after the first has nothing to show until the guest's driver sets its scanout up.
    public func screenshot(display index: Int, maxPixelSize: Int?) async throws -> Screenshot {
        let display = try display(index, for: "screenshots of a machine without a display")
        let before =
            index == 0 ? "screenshots before the firmware draws" : "screenshots of a display the guest has not set up"
        if let maxPixelSize {
            guard let image = await display.readPNG(maxPixelSize: maxPixelSize) else {
                throw HypervisorError.unsupported(before)
            }
            return Screenshot(png: image.data, width: image.width, height: image.height, display: index)
        }
        guard let image = await display.capture() else { throw HypervisorError.unsupported(before) }
        return Screenshot(png: image.png, width: image.width, height: image.height, frame: image.frame, display: index)
    }

    // The pointer is where input last put it, on its own display (ADR-0226).
    public func displayState(display index: Int) async throws -> DisplayState {
        let display = try display(index, for: "a machine without a display")
        return state(of: display.current(fallback: specSize), display: index)
    }

    public var countedFrame: FrameID? {
        get async { display?.frame }
    }

    public func waitForDisplay(_ condition: DisplayCondition, timeout: Duration, display index: Int) async throws
        -> DisplayWait
    {
        let display = try display(index, for: "a machine without a display")
        let (shown, isSatisfied) = try await display.wait(for: condition, timeout: timeout, fallback: specSize)
        return DisplayWait(state: state(of: shown, display: index), isSatisfied: isSatisfied)
    }

    private func state(of shown: MachineDisplay.Shown, display index: Int = 0) -> DisplayState {
        let pointer = input.pointer.flatMap { $0.display == index ? $0 : nil }
        return DisplayState(
            frame: shown.frame, width: shown.width, height: shown.height, pointer: pointer,
            isResizing: shown.isResizing, source: shown.isGPU ? .gpu : .firmware)
    }

    // What the display shows before the firmware or the guest chose a mode.
    private var specSize: (width: Int, height: Int) {
        (spec.display?.width ?? 0, spec.display?.height ?? 0)
    }

    // The frame is compared in the read whose size scales the points: the frame's display's, the first point's.
    public func perform(_ actions: [InputAction], shown frame: FrameID?) async throws {
        let map = try checkFrame(of: actions, frame)
        try await input.perform(actions, map: map)
    }

    // In the read whose size scales the points, as the window's; each press, move and scroll's report inside the gate.
    public func performViewInput(_ actions: [InputAction], shown frame: FrameID?, deadline: InputDeadline) async throws
    {
        let map = try checkFrame(of: actions, frame)
        try await input.perform(actions, map: map, deadline: deadline)
    }

    private func checkFrame(of actions: [InputAction], _ frame: FrameID?) throws -> TabletMap {
        let index = InputAction.frameDisplay(of: actions) ?? 0
        if frame != nil, displays.indices.contains(index) {
            try InputAction.check(
                actions, against: frame, shown: state(of: displays[index].current(fallback: specSize)))
        }
        return tabletMap()
    }

    // Each display the machine shows now, at its current size, on the layout the pointer maps by: the agent's report,
    // else the engine's guess, which display 0 alone goes by (ADR-0226).
    private func tabletMap() -> TabletMap {
        let state = desktop.withLock { $0 }
        var sizes: [Int: (width: Int, height: Int)] = [:]
        for (index, display) in displays.enumerated() {
            if index == 0 {
                let shown = display.current(fallback: specSize)
                sizes[0] = (shown.width, shown.height)
            } else if state.connected.contains(index), let shown = display.shownFramebuffer {
                sizes[index] = (shown.width, shown.height)
            }
        }
        if displays.isEmpty {
            sizes[0] = specSize
        }
        if let reported = state.reported, state.source.takesEveryDisplay {
            return TabletMap(sizes: sizes, layout: reported, takesEveryDisplay: true)
        }
        return TabletMap(sizes: sizes, layout: guessedLayout(sizes: sizes), takesEveryDisplay: false)
    }

    // The GPU's set-up scanouts while display 0 shows the GPU's; nil while the firmware's ramfb shows, whose display is
    // the whole tablet.
    private func guessedLayout(sizes: [Int: (width: Int, height: Int)]) -> DesktopLayout? {
        guard let gpu, display?.shownFramebuffer?.isGPU == true else { return nil }
        let placements = gpu.placements.filter { sizes[$0.display] != nil }
        guard placements.count > 1 else { return nil }
        return DesktopLayout.guessed(from: placements)
    }

    // MARK: - Displays as ports (ADR-0226)

    // A port connects or disconnects as a monitor plugs in; port 0 stays. Throws for a machine without ports.
    public func setConnectedDisplays(_ connected: Set<Int>) async throws {
        guard spec.hasDisplayPorts, let gpu else {
            throw HypervisorError.unsupported("connecting a display to a machine whose guest draws one")
        }
        let wanted = connected.filter { displays.indices.contains($0) }.union([0])
        desktop.withLock { $0.connected = wanted }
        // Before the guest hears of it, so that its set-up of a port finds the port connected.
        for (index, display) in displays.enumerated() {
            display.setConnected(wanted.contains(index))
        }
        gpu.setConnections(wanted, places: [:])
        followPointerAccess()
    }

    // The layout the guest agent reported, or why it can't read one; nil goes back to the engine's guess.
    public func setDesktopLayout(_ layout: DesktopLayout?, source: DesktopLayoutSource) async {
        desktop.withLock { state in
            state.reported = layout
            state.source = layout == nil && source == .agent ? .device : source
        }
        followPointerAccess()
    }

    // Each display's view shows the Mac's pointer where the guest takes none through it.
    private func followPointerAccess() {
        let state = desktop.withLock { $0 }
        for (index, display) in displays.enumerated() where index > 0 {
            let access: DisplayPointerAccess =
                switch state.source {
                case .agent where state.connected.contains(index) && state.reported?.display(index) != nil: .takes
                case .agent, .device: .waitsForAgent
                case .unreadable: .desktopUnreadable
                }
            display.setPointerAccess(access)
        }
    }

    public var connectedDisplays: Set<Int> {
        desktop.withLock { $0.connected }
    }

    public func machineDisplays() async -> MachineDisplays? {
        guard !displays.isEmpty else { return nil }
        let state = desktop.withLock { $0 }
        let layout: DesktopLayout? =
            state.source.takesEveryDisplay
            ? state.reported : guessedLayout(sizes: tabletMap().sizes)
        let entries = displays.enumerated().map { index, display in
            let shown = display.shownFramebuffer
            let cursor = gpu?.pointer(onScanout: index).map { DisplayPoint(x: $0.x, y: $0.y, display: index) }
            return MachineDisplays.Entry(
                display: index, connected: state.connected.contains(index), width: shown?.width,
                height: shown?.height, scale: display.scale,
                place: layout?.display(index).map(MachineDisplays.Place.init),
                guestCursor: shown?.isGPU == true ? cursor : nil,
                takesPointer: index == 0 || display.takesPointer)
        }
        return MachineDisplays(displays: entries, source: state.source, units: layout?.units, desktop: layout?.desktop)
    }

    // The framebuffer the window and screenshots show, on its frame ids: the engine draws it with the Mac locked or
    // asleep, so nothing in the guest takes part (ADR-0174 point 3).
    public func viewSource() async throws -> any ViewSource {
        guard let display, spec.display != nil else {
            throw HypervisorError.unsupported("a view of a machine without a display")
        }
        guard let makeViewSource else { throw HypervisorError.unsupported("a view without the worker's encoder") }
        let fallback = specSize
        return views.withLock { views in
            if let views { return views }
            let made = makeViewSource(
                { [weak display] last in
                    guard let display else { return nil }
                    let frame = display.frame
                    guard frame != last, let image = await display.readImage() else { return nil }
                    return (image, frame)
                },
                { [weak self, weak display] in
                    guard let self, let display else { return nil }
                    return self.state(of: display.current(fallback: fallback))
                })
            views = made
            return made
        }
    }

    // At the display's size, which the zoom's point is in.
    public func perform(_ windowPointer: WindowPointer) async throws {
        switch windowPointer {
        case .mouse(let report):
            try await input.perform(report)
        case .zoom(let point, let notches, let ends):
            try await input.zoom(at: point, notches: notches, ends: ends, map: tabletMap())
        }
    }

    public func releaseHeldInput() async {
        input.releaseAll()
    }

    // MARK: - Display size (ADR-0044)

    // How long the GPU's driver gets to read a new size: viogpudo asks for it on its configuration interrupt.
    static let acknowledgementTimeout = Duration.seconds(1)

    // Each display is a scanout of the GPU, whose window asks for its own size; only display 0's is the machine's. A
    // port takes a size while it has a monitor, also one plugged in after the start (ADR-0226).
    public func resizeDisplay(_ index: Int, to requested: DisplaySpec) async throws -> DisplayDeviceResult {
        guard let gpu, display != nil else {
            throw HypervisorError.unsupported(
                spec.basicDisplay == true
                    ? "resizing the basic display, which keeps the firmware's size"
                    : "resizing a machine without a display")
        }
        guard displays.indices.contains(index) else {
            throw DisplayError.noSuchDisplay(index: index, count: displays.count)
        }
        let connected = connectedDisplays
        guard connected.contains(index) else { throw DisplayError.notConnected(index: index, connected: connected) }
        do {
            try requested.validate(engine: .hypervisor, system: spec.guestSystem)
        } catch {
            return .failed(String(describing: error))
        }
        let change = gpu.setPreferredSize(requested, scanout: index)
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
        displays[index].scale = requested.scale
        return result
    }

    func windowInput(_ windowInput: WindowInput) {
        windowInputContinuation.yield(windowInput)
    }

    func wheelResolution(ofMouse: Bool) -> USBInput.WheelResolution {
        input.wheelResolution(ofMouse: ofMouse)
    }

    // Where the guest's cursor points on a display while its GPU's scanout shows it (ADR-0113).
    func guestCursor(display index: Int = 0) -> DisplayPoint? {
        guard displays.indices.contains(index), displays[index].shownFramebuffer?.isGPU == true,
            let pointer = gpu?.pointer(onScanout: index)
        else { return nil }
        return DisplayPoint(x: pointer.x, y: pointer.y, display: index)
    }

    // The GPU's scanout took a size of the engine's rule; Windows put its pointer somewhere of its own choosing.
    func displayShows(width: Int, height: Int) {
        input.forgetPointer()
        continuation.yield(.displayChanged(DisplaySpec(width: width, height: height, scale: display?.scale ?? 1)))
    }

    // With every vCPU held and each disk's commands done and synced (ADR-0013, ADR-0046). With memory, the GIC, the
    // vCPUs, every device and the memory are saved in the hold too (ADR-0064). The hold runs off the cooperative pool
    // until each copy has its own data (ADR-0053).
    public func snapshot(into directory: URL, includingMemory: Bool) async throws {
        if let stall = gate.read({ holds, _ in holds.stalls.first }) {
            throw HypervisorError.snapshotFailed(stall.reason.cause)
        }
        if includingMemory {
            await awaitGPULetGo()
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            snapshotQueue.async { [self] in
                continuation.resume(with: Result { try holdAndCopy(into: directory, savingMemory: includingMemory) })
            }
        }
    }

    private func holdAndCopy(into directory: URL, savingMemory: Bool) throws {
        // A save of memory has every disk's reads done too: they write the guest's memory.
        let quiesced = savingMemory ? disks : disks.filter { !$0.isReadOnly }
        let writable = disks.filter { !$0.isReadOnly }
        let clock = ContinuousClock()
        let started = clock.now
        var splitting = Duration.zero
        var saving = Duration.zero
        var copies: [String] = []
        defer {
            Self.logger.notice(
                "The snapshot held \(self.spec.name, privacy: .public) for \((clock.now - started) / .seconds(1), format: .fixed(precision: 1), privacy: .public) s, \(saving / .seconds(1), format: .fixed(precision: 1), privacy: .public) s of it saving its memory and \(splitting / .seconds(1), format: .fixed(precision: 1), privacy: .public) s splitting the copies of \(copies.joined(separator: ", "), privacy: .public)"
            )
        }
        // Without a vCPU in the guest, the TPM and the disks get no new work.
        try holdBetweenResets(savingMemory: savingMemory)
        defer { gate.releaseSnapshot() }
        defer {
            for disk in quiesced {
                disk.resume()
            }
        }
        try settle(quiesced)
        if savingMemory {
            let began = clock.now
            quiesceDevices()
            defer { resumeDevices() }
            try save(into: SavedStateFiles(url: directory))
            saving = clock.now - began
        }
        try variablesFlash?.synchronize()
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

    // A save during a reset would have no vCPU to start again, and the reset waits for the hold to end.
    private func holdBetweenResets(savingMemory: Bool) throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            gate.holdForSnapshot(cpus)
            guard savingMemory, resets != startedResets.load(ordering: .sequentiallyConsistent) else { return }
            gate.releaseSnapshot()
            guard ContinuousClock.now < deadline, !isStopping else {
                throw HypervisorError.snapshotFailed("the machine was still resetting")
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    // A command the guest sent before the hold may still be saving the TPM's state; then each disk's commands end and
    // are synced.
    private func settle(_ quiesced: [NVMeController]) throws {
        while tpm?.isExecuting == true {
            if let stall = gate.read({ holds, _ in holds.stalls.first }) {
                throw HypervisorError.snapshotFailed(stall.reason.cause)
            }
            Thread.sleep(forTimeInterval: 0.001)
        }
        for disk in quiesced {
            switch disk.quiesce() {
            case .done:
                break
            case .full:
                throw HypervisorError.snapshotFailed(MachineHolds.fullVolume(holding: disk.path))
            case .failed(let error):
                throw HypervisorError.snapshotFailed("cannot flush \(disk.path): \(String(cString: strerror(error)))")
            }
        }
    }

    // With the devices quiesced: the snapshot's save resumes them after, a suspend's never does.
    @discardableResult
    private func save(into files: SavedStateFiles) throws -> SavedMachine {
        guard let processors else { throw HypervisorError.snapshotFailed("the machine has not started") }
        let saved = try processors.save(host: try ProcessorIdentity.host(midr: cpus[0].midr, features: [:]))
        let machine = MachineState.Machine(
            shape: try shape(), devices: try bus.devices.map { try $0.capture() }, displays: displays.map(\.saved),
            generation: generationCounter?.saved)
        let state = MachineState(
            engineRevision: engineRevision, savedAt: .now, hostBuild: MachineState.currentHostBuild,
            processor: saved.processor,
            guestCounter: gate.read { holds, now in holds.guestTicks(at: now) }, resets: resets,
            interruptController: saved.interruptController, cpus: saved.cpus, machine: machine)
        let written = try MemoryImage.write(ram, to: files.memory)
        do {
            try state.write(to: files.machineState)
        } catch {
            unlink(files.memory.path)
            throw error
        }
        Self.logger.notice("Saved \(self.spec.name, privacy: .public)'s memory, \(written >> 20) MiB written")
        let plist = (try? FileManager.default.attributesOfItem(atPath: files.machineState.path)[.size] as? UInt64) ?? 0
        return SavedMachine(savedAt: state.savedAt, bytes: UInt64(written) + plist)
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

    public func setSound(_ settings: SoundSettings) async throws {
        sound.set(settings)
    }

    public func setAgentDrives(_ drives: Bool) async {
        sound.setAgentDrives(drives)
        camera.setAgentDrives(drives)
    }

    public func soundStatus() async -> SoundStatus? {
        sound.status()
    }

    // MARK: - Security key (ADR-0199)

    // In the guest for the whole run once the controller runs; a restore has it where the save had it.
    private func plugSecurityKey() {
        guard let usb, securityKey != nil else { return }
        do {
            try usb.plug(switchedPort: XHCIController.securityKeyPort)
        } catch {
            Self.logger.notice("The security key was not plugged in: \(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - Camera (ADR-0198)

    public func setCamera(_ settings: CameraSettings) async throws {
        guard spec.takesCamera else { throw CameraError.notOnThisMachine }
        camera.set(settings)
        followCameraSetting()
    }

    public func cameraStatus() async -> CameraStatus? {
        spec.takesCamera ? camera.status() : nil
    }

    // The camera is in the guest while its setting is on: plugged in once the controller runs or restored, taken out
    // when it goes off. A saved or stopped controller takes no plug, and the next start or restore follows again.
    private func followCameraSetting() {
        guard let usb, let cameraDevice else {
            camera.announce()
            return
        }
        let port = XHCIController.cameraPort
        if camera.isOn {
            do {
                try usb.plug(switchedPort: port)
            } catch {
                Self.logger.notice("The camera was not plugged in: \(String(describing: error), privacy: .public)")
            }
        } else if usb.unplug(port: port) != nil {
            cameraDevice.stop()
        }
        camera.announce()
    }

    // From the framebuffer the window and screenshots show (ADR-0101 point 13), of one display (ADR-0188).
    public func recordVideo(display index: Int, into file: URL, limits: VideoLimits) async throws
        -> any VideoRecording
    {
        let display = try display(index, for: "a video of a machine without a display")
        guard let displaySpec = spec.display else {
            throw HypervisorError.unsupported("a video of a machine without a display")
        }
        guard let makeVideo else { throw HypervisorError.unsupported("a video without the worker's writer") }
        let size = display.videoSize(of: displaySpec)
        return try makeVideo(file, size.width, size.height, limits) { [weak display] last in
            guard let display else { return nil }
            let frame = display.frame
            guard frame != last, let image = await display.readImage() else { return nil }
            return (image, frame)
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
        let connection = try await openTransport(port: guestAgent.port)
        return try await guestAgent.connect(connection) { [weak self] in self?.gate.frozenTime ?? .zero }
    }

    // Another connection to the agent's port, which `dns/open` turns into the guest's DNS (ADR-0015, amended).
    public func openGuestDNS() async throws -> any GuestDNSChannel {
        guard transport == .socket, let guestAgent, let open = guestAgent.openDNS else {
            throw GuestDNSOpenFailure.unavailable
        }
        return try await open(try await openTransport(port: guestAgent.port))
    }

    // A guest whose driver has not taken the device, or with nothing listening, is refused at once instead.
    static let socketAnswer = Duration.seconds(5)

    private func openTransport(port: UInt32) async throws -> FileHandle {
        switch transport {
        case .serialPort:
            return try serialPort.open()
        case .socket:
            guard let socket, await isRunning else {
                throw HypervisorError.guestAgentUnreachable("the machine is off")
            }
            return try await socket.connect(toPort: port, within: Self.socketAnswer)
        }
    }

    public func connectSetUpAgent() async throws -> GuestAgentConnection {
        throw HypervisorError.unsupported("macOS")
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
        firmwareMappings.append((pointer, size))
        return pointer
    }
}

extension PCISlots {
    // A run on the basic display leaves the GPU's slot empty, and the other devices keep theirs (ADR-0114).
    func gpu(of spec: VirtualMachineSpec) -> Int? {
        spec.display != nil && spec.hasVirtioGPU ? display : nil
    }
}

// Windows and FreeBSD have no driver for virtio's socket device; Windows' agent keeps the USB serial port, which
// FreeBSD's umodem(4) binds (ADR-0187, ADR-0207).
enum GuestAgentTransport: Equatable, Sendable {
    case serialPort
    case socket

    init(guestSystem: GuestOperatingSystem?) {
        self = guestSystem == .windows || guestSystem == .freeBSD ? .serialPort : .socket
    }
}
