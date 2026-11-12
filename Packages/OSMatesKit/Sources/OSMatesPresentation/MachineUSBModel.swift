import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The USB pane of a machine's Settings window: the devices given to OSMates as the machine sees them, those it
// remembers, and the person's attach, detach and forget through osmatesd (ADR-0191). Devices come and go with the Mac's,
// so the pane reads the listing again while it shows.
@MainActor
@Observable
public final class MachineUSBModel {
    public struct Timing: Sendable {
        public var refresh: Duration

        public init(refresh: Duration = .seconds(2)) {
            self.refresh = refresh
        }
    }

    public let machine: VirtualMachineID
    public private(set) var listing: USBDeviceListing?
    // Why the last read failed, while the pane keeps what it showed.
    public private(set) var readProblem: (any Error)?
    // Devices with a change on its way, by their registry IDs, and remembered ones being forgotten.
    public private(set) var changing: Set<UInt64> = []
    public private(set) var forgetting: Set<USBDeviceKey> = []
    // A change osmatesd refused, which the pane shows under its list.
    public private(set) var failure: (any Error)?
    // A device with isochronous endpoints the person asked to attach, which the pane asks about first.
    public var confirming: USBDeviceEntry?

    private let service: any VirtualMachineService
    private let timing: Timing

    public init(machine: VirtualMachineID, service: any VirtualMachineService, timing: Timing = Timing()) {
        self.machine = machine
        self.service = service
        self.timing = timing
    }

    public var devices: [USBDeviceEntry] {
        listing?.devices ?? []
    }

    // Remembered devices that are not given now; a given one shows in the devices' list.
    public var away: [USBRememberedDevice] {
        listing?.remembered.filter { !$0.present } ?? []
    }

    public var takesDevices: Bool {
        listing?.availability == .ready
    }

    public var pointsToAccessoriesMenu: Bool {
        listing?.pointsToAccessoriesMenu ?? false
    }

    public func load() async {
        do {
            listing = try await service.usbDevices(of: machine.description)
            readProblem = nil
        } catch {
            readProblem = error
        }
    }

    // Until cancelled, as long as the pane shows.
    public func follow() async {
        while !Task.isCancelled {
            await load()
            try? await Task.sleep(for: timing.refresh)
        }
    }

    // A device with isochronous endpoints waits for the person's answer.
    public func attach(_ entry: USBDeviceEntry, confirmed: Bool = false) async {
        if !confirmed, !entry.warnings.isEmpty {
            confirming = entry
            return
        }
        confirming = nil
        await change(entry) { [service, machine] selector in
            _ = try await service.attachUSB(selector, to: machine.description)
        }
    }

    public func detach(_ entry: USBDeviceEntry) async {
        await change(entry) { [service, machine] selector in
            _ = try await service.detachUSB(selector, from: machine.description)
        }
    }

    public func forget(_ remembered: USBRememberedDevice) async {
        let key = remembered.key
        forgetting.insert(key)
        defer { forgetting.remove(key) }
        do {
            _ = try await service.detachUSB(
                USBDeviceSelector(vendorID: key.vendorID, productID: key.productID, serial: key.serial),
                from: machine.description)
            failure = nil
        } catch {
            failure = error
        }
        await load()
    }

    public func dismissFailure() {
        failure = nil
    }

    // Each device by its own serial, so that one of two of the same model is the one named.
    private func change(_ entry: USBDeviceEntry, _ request: (USBDeviceSelector) async throws -> Void) async {
        let device = entry.device
        changing.insert(device.registryID)
        defer { changing.remove(device.registryID) }
        let twins = devices.filter { $0.device.vendorID == device.vendorID && $0.device.productID == device.productID }
        let selector = USBDeviceSelector(
            vendorID: device.vendorID, productID: device.productID, serial: twins.count > 1 ? device.serial : nil)
        do {
            try await request(selector)
            failure = nil
        } catch {
            failure = error
        }
        await load()
    }
}
