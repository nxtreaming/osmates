import Foundation
import OSMatesDomain
import OSMatesGPU
import Synchronization
import os

// What the machine asks of its virtio GPU, the 2D one or the accelerated one (ADR-0193).
protocol MachineGPU: AnyObject, Sendable {
    // A scanout's new preferred size, which the driver learns of at once when it has MSI-X, and otherwise when it
    // starts next.
    func setPreferredSize(_ display: DisplaySpec, scanout: Int) -> (number: Int, state: VirtioGPU.ChangeState)
    // Nil once a later size of its scanout replaced it.
    func state(ofChange number: Int) -> VirtioGPU.ChangeState?
    // Where the guest's cursor points on a scanout, nil while it shows none there.
    func pointer(onScanout index: Int) -> (x: Int, y: Int)?
    // Which ports have a monitor, and the places the host suggests, in one display event (ADR-0226).
    func setConnections(_ connected: Set<Int>, places: [Int: (x: Int, y: Int)])
    // The resource and rectangle each set-up scanout shows.
    var placements: [ScanoutPlacement] { get }
    func quiesce()
    func resume()
    func stop()
}

extension VirtioGPU: MachineGPU {
    func setPreferredSize(_ display: DisplaySpec, scanout: Int) -> (number: Int, state: ChangeState) {
        setPreferredSize(width: display.width, height: display.height, scale: display.scale, scanout: scanout)
    }
}

// The virtio GPU of a machine with 3D acceleration on the engine (VIRTIO 1.4, 5.7): VIRGL, EDID, RESOURCE_BLOB,
// CONTEXT_INIT and BLOB_ALIGNMENT, a scanout for each display, and the host-visible region, shared memory region 1,
// behind BAR 2 (ADR-0193). For a Windows guest BAR 0 is all memory, as a VGA device's framebuffer BAR, which the 3D
// driver hands to Windows' basic display when it stops, and the structures have BAR 4, 32 KiB of their own, as a
// driver that maps only small BARs finds them. Its queues go to
// `VirglGPU`, as GPUTransport's go on Virtualization.framework: a doorbell schedules the work, which copies each
// request out of guest memory once, on the device's queue, with `deviceLock` held. Replies come back from the
// renderer's thread through that queue, which returns their chains unless the driver reset the device since; the
// renderer's thread never waits for `deviceLock`, which a reset holds while it waits for the renderer.
final class AcceleratedVirtioGPU: VirtioPCIFunction, StatefulDevice, MachineGPU, @unchecked Sendable {
    // `displays`, `events` and `changes` are guarded by `deviceLock`; `isScheduled` guards itself.
    static let hostVisibleBAR = 2
    // A Windows guest's, beside BAR 0's framebuffer.
    static let structuresBAR = 4
    // VIRTIO_GPU_EVENT_DISPLAY.
    static let displayEvent: UInt32 = 1
    // As the 2D GPU's: viogpudo gives its framebuffers as much memory as BAR 0 has.
    static let barSize = VirtioGPU.barSize

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    private struct Change {
        var number: Int
        // GET_DISPLAY_INFO answered with the size, and the driver cleared the display event; either may come first.
        var isServed = false
        var isCleared = false
        var state = VirtioGPU.ChangeState.announced
    }

    // A scanout's preferred size, the last the renderer took and what GET_DISPLAY_INFO answered since, and whether a
    // monitor is connected at the place the host suggests (ADR-0226).
    private struct Display {
        var preferred: DisplaySpec
        var applied: (number: Int, display: DisplaySpec)?
        var served: DisplaySpec?
        var change: Change?
        var isConnected = true
        var place: (x: Int, y: Int)?
    }

    let gpu: VirglGPU
    let scanoutCount: Int
    let hostVisible: HostVisibleRegion?
    let framebuffer: HostVisibleRegion?
    private let framebufferMemory: AnonymousMemory?
    // Keeps guest RAM mapped while the renderer may hold pointers into it, which it holds none of after `stop`; guarded
    // by `deviceLock`.
    private var ram: AnyObject?
    private let system: GuestOperatingSystem?
    private let highDynamicRange: Bool
    private let work = DispatchQueue(label: "com.osmates.hypervisor.virtio-gpu-3d", qos: .userInitiated)
    private let isScheduled = Mutex(false)
    // Serializes reading BAR 2 and placing the region, so that the last of two concurrent writes places it.
    private let following = Mutex(())
    private var displays: [Display]
    private var events: UInt32 = 0
    private var changes = 0
    // A driver that can have Venus contexts started, and whether it took BLOB_ALIGNMENT, which decides the pages its
    // machine needs (ADR-0193 point 7).
    private let venusDriverReady: @Sendable (_ blobAlignment: Bool) -> Void

    // `gpu` started, with as many displays as the machine, or its ports, and the host-visible region when
    // `hostVisible` is there. The first `connected` scanouts have a monitor. `ram` owns `memory`.
    init(
        memory: GuestMemory, ram: AnyObject, gpu: VirglGPU, display: DisplaySpec, system: GuestOperatingSystem?,
        connected: Int? = nil, highDynamicRange: Bool = false, hostVisible: HostVisibleRegion?,
        framebuffer: HostVisibleRegion? = nil, powerManaged: Bool = false,
        venusDriverReady: @escaping @Sendable (_ blobAlignment: Bool) -> Void = { _ in },
        interruptLine: @escaping @Sendable (Bool) -> Void,
        sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void
    ) {
        self.gpu = gpu
        self.venusDriverReady = venusDriverReady
        self.ram = ram
        self.system = system
        self.highDynamicRange = highDynamicRange
        self.hostVisible = hostVisible
        let backing = framebuffer.flatMap { AnonymousMemory(size: Int($0.size)) }
        self.framebuffer = backing == nil ? nil : framebuffer
        framebufferMemory = backing
        scanoutCount = gpu.scanoutCount
        let connected = connected ?? gpu.scanoutCount
        displays = (0..<gpu.scanoutCount).map {
            Display(preferred: display, applied: (0, display), isConnected: $0 < max(connected, 1))
        }
        let regions = hostVisible.map {
            [SharedMemoryRegion(id: GPUProtocol.hostVisibleRegion, bar: Self.hostVisibleBAR, size: $0.size)]
        }
        super.init(
            memory: memory, deviceType: GPUProtocol.deviceType,
            classCode: VirtioGPU.classCode(for: system),
            revision: DeviceIdentifiers.acceleratedGPURevision, features: UInt64(GPUFeatures.offered.rawValue),
            queueSizes: [256, 256], barSize: Self.barSize, structuresBAR: backing == nil ? 0 : Self.structuresBAR,
            sharedMemory: regions ?? [], powerManaged: powerManaged, interruptLine: interruptLine,
            sendMessage: sendMessage)
        if let hostVisible {
            gpu.attach(sharedMemory: hostVisible)
        }
        if let framebuffer = self.framebuffer, let backing {
            framebuffer.map(backing.bytes, at: 0, length: framebuffer.size) { _ in }
        }
        let work = work
        gpu.onDisplayRead { [weak self] in
            work.async { [weak self] in self?.displayRead() }
        }
    }

    // The scanouts as the window and its readers see them.
    var scanouts: [VirglScanout] {
        (0..<scanoutCount).map(gpu.scanout)
    }

    // What the renderer starts with: each of `count` scanouts at the machine's display, the first `connected` with a
    // monitor; nil when no EDID holds the display.
    static func displays(
        _ display: DisplaySpec, count: Int, connected: Int? = nil, system: GuestOperatingSystem?,
        highDynamicRange: Bool = false
    ) -> [GPUDisplay]? {
        let connected = connected ?? count
        let displays = (0..<count).map { index in
            edid(of: display, system: system, highDynamicRange: highDynamicRange, scanout: index).map {
                GPUDisplay(
                    width: display.width, height: display.height, edid: $0.bytes,
                    isConnected: index < max(connected, 1))
            }
        }
        guard displays.allSatisfy({ $0 != nil }) else { return nil }
        return displays.compactMap(\.self)
    }

    // The display's size at its scale tells a Linux desktop which scale to pick, as on Virtualization.framework
    // (ADR-0157), and Windows its default scale (ADR-0206); the EDID offers 120 Hz as the engine's 2D GPU's does
    // (ADR-0189), HDR where the machine has it, and where the guest draws every scanout each port's serial number
    // (ADR-0226). Nil for a size no EDID holds.
    static func edid(
        of display: DisplaySpec, system: GuestOperatingSystem?, highDynamicRange: Bool = false, scanout: Int = 0
    ) -> EDID? {
        let size: (width: Int, height: Int)? =
            switch system {
            case .linux: display.linuxPhysicalSize
            case .windows: display.windowsPhysicalSize
            case .macOS, .freeBSD, nil: nil
            }
        return EDID(
            width: display.width, height: display.height,
            limits: DisplaySpec.limits(engine: .hypervisor, system: system, scale: display.scale),
            imageSize: size.map { EDID.ImageSize(width: $0.width, height: $0.height) }, offersHighRefresh: true,
            highDynamicRange: highDynamicRange ? .standard : nil,
            serial: system?.displayDriverDrawsEveryScanout == true ? UInt32(scanout + 1) : nil)
    }

    // MARK: - Configuration (5.7.4)

    // events_read, events_clear, num_scanouts, num_capsets and blob_alignment, the region's page.
    override func readDeviceSpecific(at offset: UInt64, width: Int) -> UInt64 {
        let alignment = hostVisible.map { UInt32($0.page) } ?? GPUProtocol.blobAlignment
        return Self.read(
            AML.bytes(events) + AML.bytes(UInt32(0)) + AML.bytes(UInt32(scanoutCount))
                + AML.bytes(UInt32(gpu.capsets.count)) + AML.bytes(alignment),
            at: offset, width: width)
    }

    // Writing a bit of events_clear clears that event; one display event announces the changes of every scanout.
    override func writeDeviceSpecific(_ value: UInt64, at offset: UInt64, width: Int) {
        guard (4..<8).contains(offset) else { return }
        let cleared = UInt32(truncatingIfNeeded: value << (8 * (offset - 4))) & events
        events &= ~cleared
        guard cleared & Self.displayEvent != 0 else { return }
        for index in displays.indices where displays[index].change?.state == .announced {
            displays[index].change?.isCleared = true
            settle(index)
        }
    }

    // The features the driver took go to the device before any request after DRIVER_OK. A driver that took blobs and
    // context init on a device that offers Venus is told of, as the firmware's never is.
    override func driverReady() {
        let features = GPUFeatures(rawValue: UInt32(truncatingIfNeeded: negotiatedFeatures)).intersection(.offered)
        gpu.driverReady(features: features)
        if features.isSuperset(of: .serverContexts), gpu.capsets.contains(GPUProtocol.Capset.venus) {
            venusDriverReady(features.contains(.blobAlignment))
        }
        let names: [(GPUFeatures, String)] = [
            (.virgl, "virgl"), (.edid, "EDID"), (.resourceBlob, "blob resources"), (.contextInit, "context init"),
            (.blobAlignment, "blob alignment"),
        ]
        let taken = names.filter { features.contains($0.0) }.map(\.1).joined(separator: ", ")
        let interrupts = configurationMessageVector == nil ? "without MSI-X" : "with MSI-X"
        Self.logger.notice(
            "The accelerated GPU's driver is ready \(interrupts, privacy: .public), with \(taken.isEmpty ? "no features" : taken, privacy: .public)"
        )
    }

    // The renderer lets go of everything the guest gave it; the sizes stay, as they describe the monitors, and the
    // event goes with the driver that did not take it.
    override func resetDeviceSpecific() {
        gpu.reset()
        hostVisible?.dropScratchPages()
        events = 0
        for index in displays.indices {
            displays[index].served = nil
            if displays[index].change?.state == .announced {
                displays[index].change?.state = .pending("the driver reset the device")
            }
        }
    }

    // BAR 0's framebuffer for a Windows guest, in the high PCI window as the host-visible region is.
    static func framebuffer(
        window: Range<UInt64>, page: UInt64, space: HostVisibleRegion.AddressSpace = .hypervisor
    ) -> HostVisibleRegion {
        HostVisibleRegion(
            size: barSize, window: window, page: page, bar: 0, name: "framebuffer memory", space: space)
    }

    // Withdrawn before the device's reset inside it, so the log names a conventional reset.
    override func resetDevice() {
        followBAR()
        hostVisible?.withdraw(.conventionalReset)
        framebuffer?.withdraw(.conventionalReset)
        super.resetDevice()
    }

    // The BARs may have moved, or decoding turned on or off.
    override func configurationWritten(_ value: UInt64, at offset: Int, width: Int) {
        followBAR()
    }

    override func barsWillDecode(_ bars: [(address: UInt64, size: UInt64)]) {
        hostVisible?.barsWillDecode(bars)
        framebuffer?.barsWillDecode(bars)
    }

    private func followBAR() {
        guard hostVisible != nil || framebuffer != nil else { return }
        following.withLock { _ in
            let decoded = decodedBARs
            hostVisible?.place(at: decoded.first { $0.index == Self.hostVisibleBAR }?.address)
            framebuffer?.place(at: decoded.first { $0.index == 0 }?.address)
        }
    }

    // MARK: - Display size (ADR-0044)

    func setPreferredSize(_ display: DisplaySpec, scanout index: Int) -> (number: Int, state: VirtioGPU.ChangeState) {
        deviceLock.withLock {
            changes += 1
            let number = changes
            guard displays.indices.contains(index) else {
                return (number, .failed("the GPU has no scanout \(index)"))
            }
            guard
                let edid = Self.edid(of: display, system: system, highDynamicRange: highDynamicRange, scanout: index)
            else {
                return (number, .failed("no EDID describes \(display.width) x \(display.height)"))
            }
            if displays[index].preferred.sameSize(as: display),
                displays[index].served.map({ $0.sameSize(as: display) }) == true, events & Self.displayEvent == 0
            {
                displays[index].change = Change(number: number, isServed: true, isCleared: true, state: .acknowledged)
                return (number, .acknowledged)
            }
            displays[index].preferred = display
            // The renderer has the size before any GET_DISPLAY_INFO the event makes the driver send.
            let work = work
            gpu.setDisplay(
                GPUDisplay(
                    width: display.width, height: display.height, edid: edid.bytes,
                    isConnected: displays[index].isConnected, place: displays[index].place), scanout: index
            ) { [weak self] in
                work.async { [weak self] in self?.applied(display, number: number, scanout: index) }
            }
            events |= Self.displayEvent
            announceConfigurationChange()
            let state: VirtioGPU.ChangeState =
                if !isDriverReady {
                    .pending("the display driver has not started")
                } else if !takesConfigurationChanges {
                    .pending("the display driver does not use MSI-X")
                } else {
                    .announced
                }
            displays[index].change = Change(number: number, state: state)
            return (number, state)
        }
    }

    func state(ofChange number: Int) -> VirtioGPU.ChangeState? {
        deviceLock.withLock { displays.lazy.compactMap(\.change).first { $0.number == number }?.state }
    }

    // On the device's queue, in the renderer's order, as the reads below.
    private func applied(_ display: DisplaySpec, number: Int, scanout index: Int) {
        deviceLock.withLock {
            guard displays[index].applied.map({ $0.number < number }) ?? true else { return }
            displays[index].applied = (number, display)
        }
    }

    // GET_DISPLAY_INFO answered with every size the renderer had taken before it.
    private func displayRead() {
        deviceLock.withLock {
            for index in displays.indices {
                guard let applied = displays[index].applied else { continue }
                displays[index].served = applied.display
                if let change = displays[index].change, change.state == .announced, applied.number >= change.number {
                    displays[index].change?.isServed = true
                    settle(index)
                }
            }
        }
    }

    // With `deviceLock` held.
    private func settle(_ index: Int) {
        guard let change = displays[index].change, change.state == .announced, change.isServed, change.isCleared
        else { return }
        displays[index].change?.state = .acknowledged
    }

    func pointer(onScanout index: Int) -> (x: Int, y: Int)? {
        gpu.pointer(onScanout: index)
    }

    // One display event for the whole change, none while one the driver has not cleared is set; the renderer has the
    // connections before any GET_DISPLAY_INFO it makes the driver send. Port 0 stays connected (ADR-0226).
    func setConnections(_ connected: Set<Int>, places: [Int: (x: Int, y: Int)]) {
        deviceLock.withLock {
            var changed = false
            for index in displays.indices {
                let isConnected = index == 0 || connected.contains(index)
                let place = places[index]
                guard
                    displays[index].isConnected != isConnected || displays[index].place?.x != place?.x
                        || displays[index].place?.y != place?.y
                else { continue }
                displays[index].isConnected = isConnected
                displays[index].place = place
                changed = true
                let preferred = displays[index].preferred
                let edid = Self.edid(
                    of: preferred, system: system, highDynamicRange: highDynamicRange, scanout: index)
                gpu.setDisplay(
                    GPUDisplay(
                        width: preferred.width, height: preferred.height, edid: edid?.bytes,
                        isConnected: isConnected, place: place), scanout: index
                ) {}
            }
            guard changed else { return }
            let isAnnounced = events & Self.displayEvent != 0
            events |= Self.displayEvent
            if !isAnnounced {
                announceConfigurationChange()
            }
        }
    }

    var placements: [ScanoutPlacement] {
        gpu.placements
    }

    // MARK: - Queues

    // On the vCPU thread that rang, with `deviceLock` held: the work runs on the device's queue.
    override func process(queue index: Int) {
        let wasScheduled = isScheduled.withLock { scheduled in
            defer { scheduled = true }
            return scheduled
        }
        guard !wasScheduled else { return }
        work.async { [self] in
            isScheduled.withLock { $0 = false }
            deviceLock.withLock { drainQueues() }
        }
    }

    // With `deviceLock` held.
    private func drainQueues() {
        guard isDriverReady else { return }
        for index in queues.indices where queues[index].enabled {
            drain(queue: index)
        }
    }

    private func drain(queue index: Int) {
        let chains: [Virtqueue.Chain]
        do {
            chains = try queues[index].takeAvailable(from: memory)
        } catch {
            // A driver that describes a chain wrongly gets a device that needs a reset (2.1.2).
            needsReset()
            return
        }
        for chain in chains {
            let reply = replying(to: chain, on: index, since: resets)
            let readable = chain.readableLength
            // No fence of the guest's is claimed for a request whose header was not read.
            guard let source = GPUQueue(rawValue: index), readable >= GPURequest.Header.size,
                readable <= gpu.requestLimit
            else {
                reply(GPUReply.header(GPUResponse.unspecified, for: GPURequest.Header(type: 0)))
                continue
            }
            gpu.receive(Virtqueue.read(chain, from: memory, limit: readable), on: source, map: region, reply: reply)
        }
    }

    // Guest RAM a backing entry names, nil outside it; with `deviceLock` held.
    private func region(_ address: UInt64, _ length: Int) -> GPUMemoryRegion? {
        guard let ram, let bytes = memory.host(address, count: length) else { return nil }
        return GPUMemoryRegion(bytes: bytes, length: length, owner: ram)
    }

    // The reply goes into the chain on the device's queue, as much as the driver gave room for, unless the device was
    // reset or stopped since the chain was taken.
    private func replying(to chain: Virtqueue.Chain, on index: Int, since resets: Int) -> @Sendable (Data) -> Void {
        let (memory, work) = (memory, work)
        return { [weak self] reply in
            work.async { [weak self] in
                _ = self?.unlessReset(since: resets) {
                    self?.complete(chain, written: Virtqueue.write(reply, into: chain, of: memory), on: index)
                }
            }
        }
    }

    // Waits until the renderer did what was asked of it so far and its replies are back in their chains.
    func finishWork() {
        work.sync {}
        let done = DispatchSemaphore(value: 0)
        gpu.afterQueuedWork { done.signal() }
        done.wait()
        work.sync {}
    }

    func quiesce() {
        quiesceTransport()
        finishWork()
    }

    func resume() {
        resumeTransport()
        process(queue: 0)
    }

    // The renderer lets go without waiting for the host, as the guest runs no more; the GPU's handlers, which hold the
    // displays that hold the GPU, go with it.
    override func stop() {
        let counters = gpu.counters
        super.stop()
        gpu.stop()
        gpu.onDisplayChange(nil)
        gpu.onDisplayRead(nil)
        work.sync {}
        deviceLock.withLock { ram = nil }
        // Out of the guest's addresses before the memory can go.
        if let framebuffer {
            framebuffer.unmap(at: 0, length: framebuffer.size) { _ in }
            framebuffer.dropScratchPages()
        }
        Self.logger.notice(
            "The accelerated GPU's guest held at most \(counters.peakContexts) contexts, \(counters.peakServerContexts) of them in the render server, \(counters.peakResourceBytes >> 20) MiB of resources and \(counters.peakMappedBytes >> 20) MiB in the host-visible region at once; \(counters.refused) of \(counters.requests) requests were refused"
        )
        if let hostVisible, hostVisible.scratchFaults > 0 {
            Self.logger.notice(
                "The accelerated GPU stopped after \(hostVisible.scratchFaults) guest faults on its host-visible memory where no blob was mapped, \(hostVisible.staleFaults) of them while BAR 2 did not decode, each given a scratch page (ADR-0193)"
            )
        }
        if let framebuffer, framebuffer.scratchFaults > 0 {
            Self.logger.notice(
                "The accelerated GPU stopped after \(framebuffer.scratchFaults) guest faults on BAR 0's framebuffer memory, \(framebuffer.staleFaults) of them while BAR 0 did not decode, each given a scratch page (ADR-0193)"
            )
        }
    }

    // MARK: - Saved state (ADR-0248)

    struct SavedDisplay: Codable, Equatable, Sendable {
        var preferredWidth: Int
        var preferredHeight: Int
        var preferredScale: Int
        var isConnected: Bool
        var place: VirtioGPU.SavedPlace?
    }

    // A page of BAR 0's framebuffer memory that is not all zeros.
    struct SavedPage: Codable, Equatable, Sendable {
        var offset: UInt64
        var bytes: Data
    }

    // No renderer object: virglrenderer serializes none (ADR-0157 point 6), so only a device whose renderer holds
    // nothing of the guest's saves.
    struct SavedState: Codable, Equatable, Sendable {
        var transport: TransportState
        var events: UInt32
        var displays: [SavedDisplay]
        var hostVisible: HostVisibleRegion.SavedPlace?
        var framebuffer: HostVisibleRegion.SavedPlace?
        var framebufferPages: [SavedPage]
    }

    static let savedPage = 4096
    private static let name = "the virtio GPU with 3D acceleration"

    // Its driver reset the device, or Windows stopped the driver, which ended every context, mapping and fence; the
    // resources such a driver keeps are its own, and it resets the device before it starts again (ADR-0248).
    var holdsNoContext: Bool {
        deviceLock.withLock { holdsNoContextLocked }
    }

    // With `deviceLock` held: the renderer's thread never waits for it.
    private var holdsNoContextLocked: Bool {
        guard capturedTransport().status & Self.driverOK != 0 else { return true }
        let counters = gpu.counters
        return counters.contexts == 0 && counters.mappedBytes == 0 && counters.pendingFences == 0
            && (hostVisible?.mapped.isEmpty ?? true)
    }

    func capture() throws -> DeviceState {
        try deviceLock.withLock {
            let transport = capturedTransport()
            guard holdsNoContextLocked else {
                let counters = gpu.counters
                Self.logger.notice(
                    "The accelerated GPU is not saved: its renderer holds \(counters.contexts) contexts, \(counters.resources) resources, \(counters.mappedBytes >> 10) KiB mapped and \(counters.pendingFences) fences of the guest's"
                )
                throw HypervisorError.snapshotFailed(AcceleratedGraphics.gpuInUse)
            }
            return .acceleratedGPU(
                SavedState(
                    transport: transport, events: events,
                    displays: displays.map { display in
                        SavedDisplay(
                            preferredWidth: display.preferred.width, preferredHeight: display.preferred.height,
                            preferredScale: display.preferred.scale, isConnected: display.isConnected,
                            place: display.place.map { VirtioGPU.SavedPlace(x: $0.x, y: $0.y) })
                    }, hostVisible: hostVisible?.savedPlace, framebuffer: framebuffer?.savedPlace,
                    framebufferPages: framebufferMemory.map(Self.pages) ?? []))
        }
    }

    // Into a device whose renderer started and holds nothing of a guest's; checked as if the guest had written it.
    func restore(_ saved: DeviceState) throws {
        guard case .acceleratedGPU(let saved) = saved else { throw DeviceState.mismatch(Self.name, saved) }
        guard saved.displays.count == scanoutCount else {
            throw DeviceState.invalid(
                Self.name, "has \(saved.displays.count) scanouts, and the machine \(scanoutCount)")
        }
        let preferred = saved.displays.map {
            DisplaySpec(width: $0.preferredWidth, height: $0.preferredHeight, scale: $0.preferredScale)
        }
        let edids = preferred.enumerated().map { index, display in
            DisplaySpec.scales.contains(display.scale)
                ? Self.edid(of: display, system: system, highDynamicRange: highDynamicRange, scanout: index) : nil
        }
        guard edids.allSatisfy({ $0 != nil }), saved.displays.first?.isConnected == true,
            saved.events & ~Self.displayEvent == 0
        else { throw DeviceState.invalid(Self.name, "has a display this device cannot have") }
        guard (saved.hostVisible == nil || hostVisible != nil) && (saved.framebuffer == nil || framebuffer != nil),
            saved.framebufferPages.isEmpty || framebufferMemory != nil
        else { throw DeviceState.invalid(Self.name, "has memory behind a BAR this device does not have") }
        try framebufferMemory.map { try Self.check(saved.framebufferPages, in: $0) }
        try deviceLock.withLock {
            try restoreTransport(saved.transport, device: Self.name)
            // A stopped driver that stays set up finds the features it took; it resets the device before it starts.
            if saved.transport.status & Self.driverOK != 0 {
                gpu.driverReady(
                    features: GPUFeatures(rawValue: UInt32(truncatingIfNeeded: negotiatedFeatures)).intersection(
                        .offered))
            }
            events = saved.events
            for (index, display) in saved.displays.enumerated() {
                displays[index] = Display(
                    preferred: preferred[index], applied: (0, preferred[index]), isConnected: display.isConnected,
                    place: display.place.map { (x: $0.x, y: $0.y) })
                gpu.setDisplay(
                    GPUDisplay(
                        width: preferred[index].width, height: preferred[index].height, edid: edids[index]?.bytes,
                        isConnected: display.isConnected, place: displays[index].place), scanout: index
                ) {}
            }
        }
        if let framebufferMemory {
            for page in saved.framebufferPages {
                page.bytes.copyBytes(
                    to: framebufferMemory.bytes.advanced(by: Int(page.offset)).assumingMemoryBound(to: UInt8.self),
                    count: page.bytes.count)
            }
        }
        try saved.hostVisible.map { try hostVisible?.restore($0) }
        try saved.framebuffer.map { try framebuffer?.restore($0) }
        followBAR()
    }

    private static let zeroPage = [UInt8](repeating: 0, count: savedPage)

    private static func pages(of memory: AnonymousMemory) -> [SavedPage] {
        stride(from: 0, to: memory.size, by: savedPage).compactMap { offset in
            let page = memory.bytes.advanced(by: offset)
            guard memcmp(page, zeroPage, savedPage) != 0 else { return nil }
            return SavedPage(offset: UInt64(offset), bytes: Data(bytes: page, count: savedPage))
        }
    }

    private static func check(_ pages: [SavedPage], in memory: AnonymousMemory) throws {
        let offsets = pages.map(\.offset)
        guard Set(offsets).count == offsets.count,
            pages.allSatisfy({
                $0.offset % UInt64(savedPage) == 0 && $0.offset < UInt64(memory.size) && $0.bytes.count == savedPage
            })
        else { throw DeviceState.invalid(name, "has framebuffer memory of another shape") }
    }
}

// Host pages the kernel commits only as they are touched, for BAR 0's framebuffer.
final class AnonymousMemory: @unchecked Sendable {
    let bytes: UnsafeMutableRawPointer
    let size: Int

    init?(size: Int) {
        guard let bytes = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), bytes != MAP_FAILED
        else { return nil }
        self.bytes = bytes
        self.size = size
    }

    // Hypervisor.framework's VM goes before the machine lets its GPU go.
    deinit {
        munmap(bytes, size)
    }
}
