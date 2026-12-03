import AccessoryAccess
import Foundation
import IOKit
import IOKit.usb
import OSMatesApplication
import OSMatesDomain
import Synchronization
import os

// The devices the person gives OSMates in macOS's Virtual Machine Accessories menu, which the worker follows with one
// listener while its machine runs. The menu shows while a listener of a Dock app is registered, so only the worker,
// whose machine holds the device, registers one; no app can ask for a device (ADR-0191). AccessoryAccess is macOS
// 27's, which the worker checks before it makes this (ADR-0221).
@available(macOS 27.0, *)
public final class AccessoryAccessDevices: NSObject, USBAccessories, AAUSBAccessoryListener, Sendable {
    private struct State {
        var continuation: AsyncStream<USBAccessoryEvent>.Continuation?
        // The framework's objects of the devices given now, which an engine attaches by registry ID.
        var accessories: [UInt64: AAUSBAccessory] = [:]
        var isFollowing = false
    }

    private let state = Mutex(State())
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "usb")

    override public init() {
        super.init()
    }

    public func follow() -> AsyncStream<USBAccessoryEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: USBAccessoryEvent.self)
        let started = state.withLock { state -> Bool in
            guard !state.isFollowing else { return false }
            state.isFollowing = true
            state.continuation = continuation
            return true
        }
        guard started else {
            continuation.yield(.unavailable("another follower has the devices"))
            continuation.finish()
            return stream
        }
        continuation.onTermination = { [weak self] _ in self?.stop() }
        // An empty list matches every device the person gives OSMates.
        AAUSBAccessoryManager.shared.registerListener(self, matchingCriteria: []) { [weak self] accessories, error in
            guard let self else { return }
            if let error {
                Self.logger.error(
                    "AccessoryAccess refused the listener: \(error.localizedDescription, privacy: .public)")
                self.yield(.unavailable(Self.reason(error)))
                return
            }
            self.yield(.listed(accessories.compactMap(self.keep)))
        }
        return stream
    }

    // The framework's object of a device given now, for an engine to attach; nil once it left.
    public func accessory(_ registryID: UInt64) -> AAUSBAccessory? {
        state.withLock { $0.accessories[registryID] }
    }

    // The device for this worker alone, for the engine of OSMates' own to pass through (ADR-0192). Another worker of
    // the app that opened it makes it in use.
    public func open(_ registryID: UInt64) async throws(USBAttachFailure) -> any USBHostConnection {
        guard let accessory = accessory(registryID) else { throw .gone }
        let queue = DispatchQueue(label: "com.osmates.usb.\(registryID)", qos: .userInitiated)
        do {
            let device = try await accessory.open(serviceQueue: queue)
            return IOUSBHostConnection(accessory: accessory, device: device, queue: queue)
        } catch {
            throw Self.attachFailure(error)
        }
    }

    // AccessoryAccess's documented codes, worded as Virtualization.framework's attach words them.
    static func attachFailure(_ error: any Error) -> USBAttachFailure {
        let error = error as NSError
        switch (error.domain, error.code) {
        case (AAErrorDomain, AAError.Code.accessoryNotAccessible.rawValue): return .inUse
        case (AAErrorDomain, AAError.Code.invalidAccessoryState.rawValue): return .notReady
        default: return .refused(reason(error))
        }
    }

    public func usbAccessoryDidConnect(_ usbAccessory: AAUSBAccessory) {
        guard let device = keep(usbAccessory) else { return }
        yield(.connected(device))
    }

    public func usbAccessoryDidDisconnect(_ usbAccessory: AAUSBAccessory) {
        let registryID = usbAccessory.registryID
        state.withLock { _ = $0.accessories.removeValue(forKey: registryID) }
        yield(.disconnected(registryID: registryID))
    }

    private func stop() {
        let wasFollowing = state.withLock { state -> Bool in
            let was = state.isFollowing
            state = State()
            return was
        }
        guard wasFollowing else { return }
        AAUSBAccessoryManager.shared.unregisterListener(self) {}
    }

    private func yield(_ event: USBAccessoryEvent) {
        _ = state.withLock { $0.continuation }?.yield(event)
    }

    // A device whose descriptors do not parse is left out with a log line; one whose configuration does not parse is
    // listed as not configured, which a limited machine refuses.
    private func keep(_ accessory: AAUSBAccessory) -> HostUSBDevice? {
        let registryID = accessory.registryID
        let descriptors: USBDescriptors
        do {
            descriptors = try USBDescriptors(
                device: accessory.deviceDescriptorData, configuration: accessory.configurationDescriptorData)
        } catch {
            Self.logger.error(
                "USB device \(registryID): its configuration cannot be read, \(error.description, privacy: .public)")
            guard let device = try? USBDescriptors(device: accessory.deviceDescriptorData, configuration: nil) else {
                return nil
            }
            descriptors = device
        }
        let strings = Self.strings(of: registryID)
        state.withLock { $0.accessories[registryID] = accessory }
        return HostUSBDevice(
            registryID: registryID, descriptors: descriptors, name: strings.product, manufacturer: strings.vendor,
            serial: strings.serial)
    }

    // USBSpec.h's documented keys of the device's own strings, which IOKit read from it.
    private static func strings(of registryID: UInt64) -> (product: String?, vendor: String?, serial: String?) {
        guard let matching = IORegistryEntryIDMatching(registryID) else { return (nil, nil, nil) }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != IO_OBJECT_NULL else { return (nil, nil, nil) }
        defer { IOObjectRelease(service) }
        func string(_ key: String) -> String? {
            IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
                as? String
        }
        return (string(kUSBProductString), string(kUSBVendorString), string(kUSBSerialNumberString))
    }

    // The framework's reasons, worded for a person; an internal error without the entitlement says it cannot
    // communicate with its service.
    static func reason(_ error: any Error) -> String {
        let error = error as NSError
        guard error.domain == AAErrorDomain, let code = AAError.Code(rawValue: error.code) else {
            return error.localizedFailureReason ?? error.localizedDescription
        }
        switch code {
        case .accessoryListenerAlreadyRegistered: return "another follower has the devices"
        case .accessoryNotAccessible: return "macOS gives the devices to another app now"
        case .invalidAccessoryState: return "macOS has the devices in a state they cannot be followed in"
        default:
            return "macOS's accessory service did not answer: "
                + (error.localizedFailureReason ?? error.localizedDescription)
        }
    }
}
