import Foundation
import OSMatesApplication
import OSMatesDomain
import os

// The Mac's devices in a running machine, each on a port of its xHCI controller, by registry ID (ADR-0192). A device
// goes back to macOS on every way out: its detach, its removal from the Mac, the machine's end, and an attach that
// fails once it was opened.
final class MachineUSBPassthrough: @unchecked Sendable {
    // Opens the device the person gave OSMates for this worker alone; throws `USBAttachFailure`.
    typealias Opener = @Sendable (UInt64) async throws -> any USBHostConnection
    // A device's queue for the work that waits on the Mac's stack.
    typealias QueueMaker = @Sendable (UInt64) -> @Sendable (@escaping @Sendable () -> Void) -> Void

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")
    private let controller: XHCIController
    private let open: Opener
    private let makeQueue: QueueMaker
    private let pause: (@Sendable (Duration) -> Void)?
    private let left: @Sendable (UInt64) -> Void
    // Guards everything below; the controller is called with it held, never the other way.
    private let lock = NSLock()
    private var plugged: [UInt64: (port: Int, device: USBPassthroughDevice)] = [:]
    private var opening: Set<UInt64> = []
    private var isStopped = false
    // The guest may choose any configuration it reads, so a limited machine judges them all (ADR-0086 decision 17).
    private var networkLimit: USBNetworkLimit?

    // `left` hears of a device that left the Mac by itself.
    init(
        controller: XHCIController, open: @escaping Opener, limit: USBNetworkLimit? = nil,
        makeQueue: @escaping QueueMaker = MachineUSBPassthrough.serialQueue,
        pause: (@Sendable (Duration) -> Void)? = nil, left: @escaping @Sendable (UInt64) -> Void
    ) {
        self.controller = controller
        self.open = open
        networkLimit = limit
        self.makeQueue = makeQueue
        self.pause = pause
        self.left = left
    }

    static func serialQueue(_ registryID: UInt64) -> @Sendable (@escaping @Sendable () -> Void) -> Void {
        let queue = DispatchQueue(label: "com.osmates.hypervisor.usb.\(registryID)", qos: .userInitiated)
        return { queue.async(execute: $0) }
    }

    var attached: Set<UInt64> {
        lock.withLock { Set(plugged.keys) }
    }

    // A device with isochronous endpoints is refused before it is opened: IOUSBHost moves isochronous data by the
    // Mac's frame numbers, which the guest's schedule by its own counter cannot be kept to (ADR-0192). A limited
    // machine refuses one with a network adapter's class in any configuration once they are read.
    func attach(_ device: HostUSBDevice) async throws {
        guard !device.isochronous else { throw USBRefusal.isochronous }
        let registryID = device.registryID
        let refusal = lock.withLock { () -> USBAttachFailure? in
            guard !isStopped else { return .refused("the machine is stopping") }
            guard plugged[registryID] == nil, opening.insert(registryID).inserted else { return .alreadyAttached }
            return nil
        }
        if let refusal { throw refusal }
        defer { lock.withLock { _ = opening.remove(registryID) } }
        let connection = try await open(registryID)
        let perform = makeQueue(registryID)
        let descriptors: Result<USBPassthroughDescriptors, USBDescriptorError> = await withCheckedContinuation {
            continuation in
            perform {
                continuation.resume(
                    returning: Result { () throws(USBDescriptorError) in
                        try USBPassthroughDescriptors(reading: connection)
                    })
            }
        }
        let passthrough: USBPassthroughDevice
        switch descriptors {
        case .success(let descriptors):
            passthrough = USBPassthroughDevice(
                registryID: registryID, name: device.displayName, connection: connection, descriptors: descriptors,
                perform: perform, pause: pause ?? { Thread.sleep(forTimeInterval: $0 / .seconds(1)) })
        case .failure(let error):
            perform { connection.close() }
            throw USBAttachFailure.refused("its descriptors cannot be read: \(error)")
        }
        let superSpeed = connection.speed.isSuperSpeed
        let classes = passthrough.classes
        let placed = lock.withLock { () -> Result<Int, any Error> in
            guard !isStopped else { return .failure(XHCIController.PlugRefusal.notNow) }
            if let refusal = networkLimit?.refusal(of: classes) { return .failure(refusal) }
            return Result {
                let port = try controller.plug(passthrough, superSpeed: superSpeed)
                plugged[registryID] = (port, passthrough)
                return port
            }
        }
        let port: Int
        switch placed {
        case .success(let placed):
            port = placed
        case .failure(let error):
            passthrough.stop()
            guard let refusal = error as? XHCIController.PlugRefusal else { throw error }
            let ports = superSpeed ? XHCIController.superSpeedPorts : XHCIController.passthroughPorts
            throw USBAttachFailure.refused(
                refusal == .full
                    ? "each of the machine's \(ports.count) \(superSpeed ? "USB 3" : "USB 2") ports for the Mac's "
                        + "devices has one: detach one first"
                    : "the machine is stopping or saving its memory")
        }
        connection.onRemoval { [weak self] in self?.remove(registryID) }
        Self.logger.notice(
            "\(device.displayName, privacy: .public) (\(device.hexID, privacy: .public)) is on USB port \(port) at \(connection.speed.rawValue, privacy: .public) speed"
        )
    }

    // Unplugged from the guest, and back to macOS; nothing when the machine does not have it.
    func detach(_ registryID: UInt64) {
        guard let (port, device) = lock.withLock({ plugged.removeValue(forKey: registryID) }) else { return }
        _ = controller.unplug(port: port)
        device.stop()
        Self.logger.notice("USB port \(port): its device of the Mac's was detached")
    }

    // The device left the Mac: the guest sees it unplugged, and the run hears of it.
    private func remove(_ registryID: UInt64) {
        guard lock.withLock({ plugged[registryID] != nil }) else { return }
        detach(registryID)
        left(registryID)
    }

    // From now on attaches are held to `limit`; returns the devices in that it refuses, for the runner to detach.
    func limit(_ limit: USBNetworkLimit?) -> [UInt64: USBRefusal] {
        lock.withLock {
            networkLimit = limit
            guard let limit else { return [:] }
            return plugged.compactMapValues { limit.refusal(of: $0.device.classes) }
        }
    }

    // The run ended: every device goes back to macOS, and an attach still opening one closes it.
    func stop() {
        let devices = lock.withLock { () -> [USBPassthroughDevice] in
            isStopped = true
            defer { plugged = [:] }
            return plugged.values.map(\.device)
        }
        for device in devices {
            device.stop()
        }
    }
}
