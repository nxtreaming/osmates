import AccessoryAccess
import Foundation
import OSMatesApplication
import OSMatesDomain
import Virtualization
import os

// The person's devices for the framework's passthrough, which the worker makes from AccessoryAccess's adapter: the
// framework's object of a device given to OSMates, by its registry ID, while it stays given (ADR-0191). Both are macOS
// 27's, so a machine holds the passthrough without knowing its types (ADR-0221).
public struct FrameworkUSBDevices: Sendable {
    let make: @MainActor @Sendable (_ left: @escaping @MainActor (UInt64) -> Void) -> any FrameworkUSBPassthrough

    @available(macOS 27.0, *)
    public init(lookup: @escaping @Sendable (UInt64) -> AAUSBAccessory?) {
        make = { left in USBPassthrough(lookup: lookup, left: left) }
    }
}

// A run's passthrough devices in the guest, by their registry IDs.
@MainActor
protocol FrameworkUSBPassthrough: AnyObject {
    // The run's xHCI controller tells when the framework detached a device whose IOService went away.
    func follow(_ controller: VZUSBController)
    // The UUID the framework gave the device in the guest.
    func attach(_ device: HostUSBDevice, to controller: VZUSBController) async throws -> UUID
    // A detach that failed keeps the record, as the device stays in the guest.
    func detach(registryID: UInt64, fallback controller: VZUSBController?) async throws
}

@available(macOS 27.0, *)
@MainActor
final class USBPassthrough: NSObject, FrameworkUSBPassthrough {
    private let lookup: @Sendable (UInt64) -> AAUSBAccessory?
    private let left: @MainActor (UInt64) -> Void
    private var devices: [UInt64: VZUSBPassthroughDevice] = [:]

    init(lookup: @escaping @Sendable (UInt64) -> AAUSBAccessory?, left: @escaping @MainActor (UInt64) -> Void) {
        self.lookup = lookup
        self.left = left
    }

    func follow(_ controller: VZUSBController) {
        controller.delegate = self
    }

    // The framework captures the device as it attaches it, on the machine's queue.
    func attach(_ device: HostUSBDevice, to controller: VZUSBController) async throws -> UUID {
        guard devices[device.registryID] == nil else { throw USBAttachFailure.alreadyAttached }
        guard let accessory = lookup(device.registryID) else { throw USBAttachFailure.gone }
        let passthroughDevice: VZUSBPassthroughDevice
        do {
            passthroughDevice = try VZUSBPassthroughDevice(
                configuration: VZUSBPassthroughDeviceConfiguration(device: accessory))
        } catch {
            throw Self.failure(error)
        }
        do {
            try await controller.attach(device: passthroughDevice)
        } catch {
            throw Self.failure(error)
        }
        devices[device.registryID] = passthroughDevice
        return passthroughDevice.uuid
    }

    func detach(registryID: UInt64, fallback controller: VZUSBController?) async throws {
        guard let device = devices[registryID] else { return }
        if let controller = device.usbController ?? controller {
            do {
                try await controller.detach(device: device)
            } catch let error as NSError
                where error.domain == VZErrorDomain
                && error.code == VZError.Code.deviceNotFound.rawValue
            {
                // Already out of the guest.
            } catch {
                throw Self.failure(error)
            }
        }
        if devices[registryID] === device {
            devices[registryID] = nil
        }
    }

    // AccessoryAccess's and the framework's documented codes; any other error keeps the framework's own words.
    static func failure(_ error: any Error) -> USBAttachFailure {
        let error = error as NSError
        switch (error.domain, error.code) {
        case (AAErrorDomain, AAError.Code.accessoryNotAccessible.rawValue): return .inUse
        case (AAErrorDomain, AAError.Code.invalidAccessoryState.rawValue): return .notReady
        case (VZErrorDomain, VZError.Code.deviceAlreadyAttached.rawValue): return .alreadyAttached
        default: return .refused(error.frameworkReason)
        }
    }
}

// The framework detached the device already, as its IOService went away (ADR-0191).
@available(macOS 27.0, *)
extension USBPassthrough: @MainActor VZUSBController.Delegate {
    func usbController(
        _ usbController: VZUSBController, usbPassthroughDeviceDidDisconnect device: VZUSBPassthroughDevice
    ) {
        guard let registryID = devices.first(where: { $0.value === device })?.key else { return }
        devices[registryID] = nil
        left(registryID)
    }
}
