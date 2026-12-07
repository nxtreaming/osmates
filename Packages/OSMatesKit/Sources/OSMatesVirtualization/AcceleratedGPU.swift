import Foundation
import OSMatesDomain
import OSMatesGPU
import Virtualization
import os

// A Linux machine's displays on the app's virgl GPU in place of the framework's 2D one, as a machine holds them: the
// custom virtio device it rides on is macOS 27's, and nothing that holds this needs to know (ADR-0157, ADR-0221). Its
// scanouts are ports a display connects to, as monitors plug in (ADR-0226).
public protocol AcceleratedDisplay: AnyObject, Sendable {
    var gpu: VirglGPU { get }
    // Another GPU in the process waits for this, as virglrenderer keeps its state in the process; never on its queue.
    func stop()
    // A port's new size: `read` comes once the driver read it, at once while none runs; false for a port the GPU
    // lacks or a size no EDID describes.
    func resize(display index: Int, to display: DisplaySpec, read: @escaping @Sendable () -> Void) -> Bool
    // Which ports have a monitor, port 0 always, in one display event; `read` as for a size.
    func setConnections(_ connected: Set<Int>, read: @escaping @Sendable () -> Void)
    // The GPU in place of the framework's display, keyboard and pointer: the guest agent makes those (ADR-0175).
    func replaceDisplay(of configuration: VZVirtualMachineConfiguration)
}

// On Virtualization.framework's custom virtio device; its state is not part of a machine's saved state.
@available(macOS 27.0, *)
public final class AcceleratedGPU: NSObject, AcceleratedDisplay, VZCustomVirtioDeviceConfigurationDelegate,
    VZCustomVirtioDeviceDelegate, @unchecked Sendable
{
    // The framework calls the delegate on `queue`, which guards the transport and the display's events.
    let transport: GPUTransport
    // The host-visible region's size, nil when the framework allows the device none.
    let hostVisibleSize: UInt64?
    // The EDID says HDR (ADR-0206).
    let highDynamicRange: Bool
    // Each port's preferred size and connection, on `queue`.
    private var ports: [Port]
    private var device: VZCustomVirtioDevice?
    private var driverRuns = false
    private var unread: [@Sendable () -> Void] = []
    private var announced = false
    var writesConfiguration: ((Data) -> Void)?

    private struct Port {
        var display: DisplaySpec
        var isConnected: Bool
    }

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "gpu")
    // VIRTIO_GPU_EVENT_DISPLAY in events_read (5.7.4).
    static let displayEvent: UInt32 = 1

    // `scanouts` ports at the machine's display, the first `connected` with a monitor; `renderer` runs on the GPU's
    // thread. A Linux machine's GPU has a port for each display it may have (ADR-0226).
    public init(
        display: DisplaySpec, scanouts: Int = 1, connected: Int = 1, highDynamicRange: Bool = false,
        renderer: @escaping @Sendable () throws -> any GPURenderer
    ) throws {
        self.highDynamicRange = highDynamicRange
        hostVisibleSize =
            VZCustomVirtioDeviceConfiguration.maximumAllowedSharedMemoryRegionCount > 0
            ? GPULimits.hostVisibleSize : nil
        if hostVisibleSize == nil {
            Self.logger.notice("The GPU has no host-visible region: the framework allows its devices none")
        }
        let count = max(scanouts, 1)
        let ports = (0..<count).map { Port(display: display, isConnected: $0 < max(connected, 1)) }
        self.ports = ports
        let displays = ports.indices.map { index in
            Self.display(ports[index], port: index, ports: count, highDynamicRange: highDynamicRange)
        }
        let gpu = VirglGPU(displays: displays, hostVisible: hostVisibleSize != nil, highDynamicRange: highDynamicRange)
        try gpu.start(renderer: renderer)
        transport = GPUTransport(
            gpu: gpu, queue: DispatchQueue(label: "com.osmates.virtualization.gpu", qos: .userInitiated))
        let names = gpu.capsets.map { GPUProtocol.Capset.name(of: $0) }.joined(separator: ", ")
        Self.logger.notice("The GPU offers the capability sets \(names, privacy: .public)")
        super.init()
        let queue = transport.queue
        gpu.onDisplayRead { [weak self] in
            guard let self else { return }
            queue.async { self.displayRead() }
        }
    }

    // events_read, events_clear, num_scanouts, num_capsets and blob_alignment (VIRTIO 1.4, 5.7.4); the size never
    // changes, as the framework requires of an update, and neither does the number of scanouts, which are ports.
    static func configurationSpace(events: UInt32 = 0, scanouts: Int, capsets: Int) -> Data {
        var space = Data()
        for value in [events, 0, UInt32(scanouts), UInt32(capsets), GPUProtocol.blobAlignment] as [UInt32] {
            withUnsafeBytes(of: value.littleEndian) { space.append(contentsOf: $0) }
        }
        return space
    }

    private func configurationSpace(events: UInt32 = 0) -> Data {
        Self.configurationSpace(events: events, scanouts: gpu.scanoutCount, capsets: gpu.capsets.count)
    }

    public func configuration() -> VZCustomVirtioDeviceConfiguration {
        let configuration = VZCustomVirtioDeviceConfiguration()
        configuration.deviceID = GPUProtocol.deviceType
        configuration.pciClassID = GPUProtocol.pciClass
        configuration.pciSubclassID = GPUProtocol.pciSubclass
        configuration.virtioQueueCount = 2
        configuration.optionalFeatures.subset0 = GPUFeatures.offered.rawValue
        configuration.deviceSpecificConfiguration = VZVirtioDeviceSpecificConfiguration(
            configurationData: configurationSpace())
        if let hostVisibleSize {
            configuration.sharedMemoryRegions = [
                VZVirtioSharedMemoryRegionConfiguration(regionID: GPUProtocol.hostVisibleRegion, size: hostVisibleSize)
            ]
        }
        configuration.provider = VZCustomVirtioDeviceDelegateProvider(deviceQueue: transport.queue, delegate: self)
        configuration.supportsSaveRestore = false
        return configuration
    }

    public func replaceDisplay(of configuration: VZVirtualMachineConfiguration) {
        VirtualMachineConfigurationBuilder.accelerate(configuration, with: self.configuration())
    }

    public var gpu: VirglGPU { transport.gpu }

    // Another GPU in the process waits for this, as virglrenderer keeps its state in the process; never on `queue`.
    public func stop() {
        transport.queue.sync {
            transport.stop()
            driverRuns = false
            announced = false
            answerUnread()
        }
    }

    // MARK: - Displays

    // The display's size, at the display's scale, tells a desktop that picks its scale from the density which to pick
    // (ADR-0157); HDR where the machine has it (ADR-0206); on a GPU of ports, the port's serial number, which the guest
    // agent matches outputs by (ADR-0226). Nil for a display outside Linux's rule.
    static func edid(of display: DisplaySpec, highDynamicRange: Bool = false, serial: UInt32? = nil) -> EDID? {
        let size = display.linuxPhysicalSize
        return EDID(
            width: display.width, height: display.height,
            limits: DisplaySpec.limits(engine: .virtualization, system: .linux, scale: display.scale),
            imageSize: EDID.ImageSize(width: size.width, height: size.height),
            highDynamicRange: highDynamicRange ? .standard : nil, serial: serial)
    }

    private static func display(_ port: Port, port index: Int, ports: Int, highDynamicRange: Bool) -> GPUDisplay {
        let edid = edid(
            of: port.display, highDynamicRange: highDynamicRange, serial: ports > 1 ? UInt32(index + 1) : nil)
        return GPUDisplay(
            width: port.display.width, height: port.display.height, edid: edid?.bytes, isConnected: port.isConnected)
    }

    public func resize(display index: Int, to display: DisplaySpec, read: @escaping @Sendable () -> Void) -> Bool {
        guard (0..<gpu.scanoutCount).contains(index),
            Self.edid(of: display, highDynamicRange: highDynamicRange) != nil
        else { return false }
        transport.queue.async { [self] in
            ports[index].display = display
            send(port: index, read: read)
        }
        return true
    }

    public func setConnections(_ connected: Set<Int>, read: @escaping @Sendable () -> Void) {
        transport.queue.async { [self] in
            var changed: [Int] = []
            for index in ports.indices {
                let isConnected = index == 0 || connected.contains(index)
                guard ports[index].isConnected != isConnected else { continue }
                ports[index].isConnected = isConnected
                changed.append(index)
            }
            guard let last = changed.last else {
                read()
                return
            }
            let none: @Sendable () -> Void = {}
            for index in changed {
                send(port: index, read: index == last ? read : none)
            }
        }
    }

    // On `queue`: the renderer has the port before any GET_DISPLAY_INFO the event makes the driver send.
    private func send(port index: Int, read: @escaping @Sendable () -> Void) {
        let display = Self.display(
            ports[index], port: index, ports: gpu.scanoutCount, highDynamicRange: highDynamicRange)
        let queue = transport.queue
        gpu.setDisplay(display, scanout: index) { [weak self] in
            guard let self else { return read() }
            queue.async { self.announce(read) }
        }
    }

    // One display event for the changes until the driver reads them: the renderer answers in order, so a change
    // announced while the event is set reaches the read that clears it.
    private func announce(_ read: @escaping @Sendable () -> Void) {
        guard driverRuns else { return read() }
        unread.append(read)
        guard !announced else { return }
        announced = true
        writeConfiguration(configurationSpace(events: Self.displayEvent))
    }

    private func writeConfiguration(_ data: Data) {
        if let writesConfiguration {
            return writesConfiguration(data)
        }
        device?.update(VZVirtioDeviceSpecificConfiguration(configurationData: data)) { error in
            if let error {
                Self.logger.error(
                    "The GPU's configuration did not reach the guest: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // The framework does not tell of Linux's write to events_clear, so reading the display info clears the event.
    private func displayRead() {
        guard announced else { return }
        announced = false
        writeConfiguration(configurationSpace())
        answerUnread()
    }

    private func answerUnread() {
        let waiting = unread
        unread = []
        for read in waiting {
            read()
        }
    }

    // On the device's queue, as the framework calls the delegate.
    func driverStarted(features: GPUFeatures) {
        driverRuns = true
        transport.gpu.driverReady(features: features)
    }

    func driverEnded() {
        driverRuns = false
        if announced {
            announced = false
            writeConfiguration(configurationSpace())
        }
        answerUnread()
    }

    // MARK: - Framework

    public func customVirtioConfiguration(
        _ deviceConfiguration: VZCustomVirtioDeviceConfiguration, didCreateDevice device: VZCustomVirtioDevice
    ) {
        device.delegate = self
        self.device = device
        if let region = device.sharedMemoryRegions.first(where: { $0.regionID == GPUProtocol.hostVisibleRegion }) {
            gpu.attach(sharedMemory: FrameworkSharedMemory(region, queue: transport.queue))
        }
    }

    public func customVirtioDeviceDidAcceptDriverOk(_ device: VZCustomVirtioDevice) {
        let features = GPUFeatures(rawValue: device.negotiatedFeatures?.subset0 ?? 0).intersection(.offered)
        driverStarted(features: features)
        let names: [(GPUFeatures, String)] = [
            (.virgl, "virgl"), (.edid, "EDID"), (.resourceBlob, "blob resources"), (.contextInit, "context init"),
            (.blobAlignment, "blob alignment"),
        ]
        let taken = names.filter { features.contains($0.0) }.map(\.1).joined(separator: ", ")
        Self.logger.notice("The GPU's driver is ready, with \(taken.isEmpty ? "no features" : taken, privacy: .public)")
    }

    // The framework holds back notifications until the queue is empty, so every element is taken.
    public func customVirtioDevice(_ device: VZCustomVirtioDevice, didReceiveNotificationFor queue: VZVirtioQueue) {
        let index = Int(queue.queueIndex)
        while let element = queue.nextElement() {
            transport.receive(element, from: index) { address, length in
                guard let mapping = device.guestMemoryMapping(atPhysicalAddress: address, length: length) else {
                    return nil
                }
                return GPUMemoryRegion(bytes: mapping.mutableBytes, length: Int(mapping.length), owner: mapping)
            }
        }
    }

    public func customVirtioDeviceWillReset(_ device: VZCustomVirtioDevice) {
        Self.logger.notice("The guest resets the GPU")
        driverEnded()
        transport.reset()
    }

    // Guest memory mappings do not outlive the machine; the renderer waits for a start or `stop`.
    public func customVirtioDeviceWillStop(_ device: VZCustomVirtioDevice) {
        Self.logger.notice("The GPU stops with the machine")
        driverEnded()
        transport.reset()
    }
}

// The framework's host-visible region, which maps and unmaps on the device's queue and answers there.
@available(macOS 27.0, *)
final class FrameworkSharedMemory: GPUSharedMemory, @unchecked Sendable {
    // `region` is used on `queue` alone.
    private let region: VZVirtioSharedMemoryRegion
    private let queue: DispatchQueue
    let size: UInt64
    let page = UInt64(GPUProtocol.blobAlignment)

    init(_ region: VZVirtioSharedMemoryRegion, queue: DispatchQueue) {
        self.region = region
        self.queue = queue
        size = region.size
    }

    func map(
        _ bytes: UnsafeMutableRawPointer, at offset: UInt64, length: UInt64,
        done: @escaping @Sendable ((any Error)?) -> Void
    ) {
        let memory = HostMemory(bytes: bytes)
        queue.async { self.region.mapMemory(memory.bytes, atOffset: offset, size: length) { done($0) } }
    }

    func unmap(at offset: UInt64, length: UInt64, done: @escaping @Sendable ((any Error)?) -> Void) {
        queue.async { self.region.unmapMemory(atOffset: offset, size: length) { done($0) } }
    }
}

// Host memory on its way to the device's queue, which the renderer keeps until the guest no longer sees it.
private struct HostMemory: @unchecked Sendable {
    let bytes: UnsafeMutableRawPointer
}
