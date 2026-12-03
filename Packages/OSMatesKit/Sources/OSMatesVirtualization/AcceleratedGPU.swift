import Foundation
import OSMatesDomain
import OSMatesGPU
import Virtualization
import os

// A Linux display on the app's virgl GPU in place of the framework's 2D one, as a machine holds it: the custom virtio
// device it rides on is macOS 27's, and nothing that holds this needs to know (ADR-0157, ADR-0221).
public protocol AcceleratedDisplay: AnyObject, Sendable {
    var gpu: VirglGPU { get }
    // Another GPU in the process waits for this, as virglrenderer keeps its state in the process; never on its queue.
    func stop()
    // `read` comes once the driver read them, at once while none runs; false for a size no EDID describes.
    func resize(to display: DisplaySpec, read: @escaping @Sendable () -> Void) -> Bool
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
    private var device: VZCustomVirtioDevice?
    private var driverRuns = false
    private var unread: [@Sendable () -> Void] = []
    private var announced = false
    var writesConfiguration: ((Data) -> Void)?

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "gpu")
    // VIRTIO_GPU_EVENT_DISPLAY in events_read (5.7.4).
    static let displayEvent: UInt32 = 1

    // A scanout of the machine's display; `renderer` runs on the GPU's thread.
    public init(
        display: DisplaySpec, highDynamicRange: Bool = false,
        renderer: @escaping @Sendable () throws -> any GPURenderer
    ) throws {
        self.highDynamicRange = highDynamicRange
        hostVisibleSize =
            VZCustomVirtioDeviceConfiguration.maximumAllowedSharedMemoryRegionCount > 0
            ? GPULimits.hostVisibleSize : nil
        if hostVisibleSize == nil {
            Self.logger.notice("The GPU has no host-visible region: the framework allows its devices none")
        }
        let gpu = VirglGPU(
            width: display.width, height: display.height,
            edid: Self.edid(of: display, highDynamicRange: highDynamicRange)?.bytes,
            hostVisible: hostVisibleSize != nil, highDynamicRange: highDynamicRange)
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
    // changes, as the framework requires of an update.
    static func configurationSpace(events: UInt32 = 0, capsets: Int) -> Data {
        var space = Data()
        for value in [events, 0, 1, UInt32(capsets), GPUProtocol.blobAlignment] as [UInt32] {
            withUnsafeBytes(of: value.littleEndian) { space.append(contentsOf: $0) }
        }
        return space
    }

    private func configurationSpace(events: UInt32 = 0) -> Data {
        Self.configurationSpace(events: events, capsets: gpu.capsets.count)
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

    // MARK: - Display

    // The display's size, at the display's scale, tells a desktop that picks its scale from the density which to pick
    // (ADR-0157); HDR where the machine has it (ADR-0206). Nil for a display outside Linux's rule.
    static func edid(of display: DisplaySpec, highDynamicRange: Bool = false) -> EDID? {
        let size = display.linuxPhysicalSize
        return EDID(
            width: display.width, height: display.height,
            limits: DisplaySpec.limits(engine: .virtualization, system: .linux, scale: display.scale),
            imageSize: EDID.ImageSize(width: size.width, height: size.height),
            highDynamicRange: highDynamicRange ? .standard : nil)
    }

    // `read` comes once the driver read them, at once while none runs; false for a size no EDID describes.
    public func resize(to display: DisplaySpec, read: @escaping @Sendable () -> Void) -> Bool {
        guard let edid = Self.edid(of: display, highDynamicRange: highDynamicRange) else { return false }
        let queue = transport.queue
        gpu.setDisplay(width: display.width, height: display.height, edid: edid.bytes) { [weak self] in
            guard let self else { return read() }
            queue.async { self.announce(read) }
        }
        return true
    }

    private func announce(_ read: @escaping @Sendable () -> Void) {
        guard driverRuns else { return read() }
        unread.append(read)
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
