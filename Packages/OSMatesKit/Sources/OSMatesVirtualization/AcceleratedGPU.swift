import Foundation
import OSMatesDomain
import OSMatesGPU
import Virtualization
import os

// On Virtualization.framework's custom virtio device; its state is not part of a machine's saved state.
public final class AcceleratedGPU: NSObject, VZCustomVirtioDeviceConfigurationDelegate, VZCustomVirtioDeviceDelegate,
    @unchecked Sendable
{
    // The framework calls the delegate on `queue`, which guards the transport and the display's events.
    let transport: GPUTransport
    private var device: VZCustomVirtioDevice?
    private var driverRuns = false
    private var unread: [@Sendable () -> Void] = []
    private var announced = false
    var writesConfiguration: ((Data) -> Void)?

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "gpu")
    // VIRTIO_GPU_EVENT_DISPLAY in events_read (5.7.4).
    static let displayEvent: UInt32 = 1

    // A scanout of the machine's display; `renderer` runs on the GPU's thread.
    public init(display: DisplaySpec, renderer: @escaping @Sendable () throws -> any GPURenderer) throws {
        let gpu = VirglGPU(width: display.width, height: display.height, edid: Self.edid(of: display)?.bytes)
        try gpu.start(renderer: renderer)
        transport = GPUTransport(
            gpu: gpu, queue: DispatchQueue(label: "com.osmates.virtualization.gpu", qos: .userInitiated))
        super.init()
        let queue = transport.queue
        gpu.onDisplayRead { [weak self] in
            guard let self else { return }
            queue.async { self.displayRead() }
        }
    }

    // events_read, events_clear, num_scanouts and num_capsets (5.7.4).
    static func configurationSpace(events: UInt32 = 0) -> Data {
        var space = Data()
        for value in [events, 0, 1, UInt32(GPUProtocol.capsets.count)] as [UInt32] {
            withUnsafeBytes(of: value.littleEndian) { space.append(contentsOf: $0) }
        }
        return space
    }

    public func configuration() -> VZCustomVirtioDeviceConfiguration {
        let configuration = VZCustomVirtioDeviceConfiguration()
        configuration.deviceID = GPUProtocol.deviceType
        configuration.pciClassID = GPUProtocol.pciClass
        configuration.pciSubclassID = GPUProtocol.pciSubclass
        configuration.virtioQueueCount = 2
        configuration.optionalFeatures.subset0 = GPUProtocol.virglFeature | GPUProtocol.edidFeature
        configuration.deviceSpecificConfiguration = VZVirtioDeviceSpecificConfiguration(
            configurationData: Self.configurationSpace())
        configuration.provider = VZCustomVirtioDeviceDelegateProvider(deviceQueue: transport.queue, delegate: self)
        configuration.supportsSaveRestore = false
        return configuration
    }

    public var gpu: VirglGPU { transport.gpu }

    public var counters: GPUCounters { transport.gpu.counters }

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
    // (ADR-0157). Nil for a display outside Linux's rule.
    static func edid(of display: DisplaySpec) -> EDID? {
        let size = display.linuxPhysicalSize
        return EDID(
            width: display.width, height: display.height,
            limits: DisplaySpec.limits(engine: .virtualization, system: .linux, scale: display.scale),
            imageSize: EDID.ImageSize(width: size.width, height: size.height))
    }

    // `read` comes once the driver read them, at once while none runs; false for a size no EDID describes.
    public func resize(to display: DisplaySpec, read: @escaping @Sendable () -> Void) -> Bool {
        guard let edid = Self.edid(of: display) else { return false }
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
        writeConfiguration(Self.configurationSpace(events: Self.displayEvent))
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
        writeConfiguration(Self.configurationSpace())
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
    func driverStarted(acceptsVirgl: Bool) {
        driverRuns = true
        transport.gpu.driverReady(acceptsVirgl: acceptsVirgl)
    }

    func driverEnded() {
        driverRuns = false
        if announced {
            announced = false
            writeConfiguration(Self.configurationSpace())
        }
        answerUnread()
    }

    // MARK: - Framework

    public func customVirtioConfiguration(
        _ deviceConfiguration: VZCustomVirtioDeviceConfiguration, didCreateDevice device: VZCustomVirtioDevice
    ) {
        device.delegate = self
        self.device = device
    }

    public func customVirtioDeviceDidAcceptDriverOk(_ device: VZCustomVirtioDevice) {
        let features = device.negotiatedFeatures?.subset0 ?? 0
        let virgl = features & GPUProtocol.virglFeature != 0
        driverStarted(acceptsVirgl: virgl)
        Self.logger.notice(
            "The GPU's driver is ready, with virgl \(virgl ? "on" : "off", privacy: .public) and EDID \(features & GPUProtocol.edidFeature != 0 ? "on" : "off", privacy: .public)"
        )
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
        driverEnded()
        transport.reset()
    }

    // Guest memory mappings do not outlive the machine; the renderer waits for a start or `stop`.
    public func customVirtioDeviceWillStop(_ device: VZCustomVirtioDevice) {
        driverEnded()
        transport.reset()
    }
}
