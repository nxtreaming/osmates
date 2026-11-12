import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// macOS's Virtual Machine Accessories menu as a test drives it: the devices given when the run starts following, and
// each one given or taken back after (ADR-0191).
public final class FakeUSBAccessories: USBAccessories, Sendable {
    private struct State {
        var given: [HostUSBDevice]
        var unavailable: String?
        var continuation: AsyncStream<USBAccessoryEvent>.Continuation?
        var follows = 0
    }

    private let state: Mutex<State>

    public init(given: [HostUSBDevice] = [], unavailable: String? = nil) {
        state = Mutex(State(given: given, unavailable: unavailable))
    }

    public func follow() -> AsyncStream<USBAccessoryEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: USBAccessoryEvent.self)
        let (given, unavailable) = state.withLock { state in
            state.follows += 1
            state.continuation = continuation
            return (state.given, state.unavailable)
        }
        continuation.yield(unavailable.map(USBAccessoryEvent.unavailable) ?? .listed(given))
        return stream
    }

    public var follows: Int {
        state.withLock { $0.follows }
    }

    public var isFollowed: Bool {
        state.withLock { $0.continuation != nil }
    }

    public func give(_ device: HostUSBDevice) {
        let continuation = state.withLock { state in
            state.given.append(device)
            return state.continuation
        }
        continuation?.yield(.connected(device))
    }

    public func takeBack(_ registryID: UInt64) {
        let continuation = state.withLock { state in
            state.given.removeAll { $0.registryID == registryID }
            return state.continuation
        }
        continuation?.yield(.disconnected(registryID: registryID))
    }
}

// Devices as their descriptors describe them, for the tests of USB passthrough.
public enum FakeUSBDevices {
    public static func flashDrive(registryID: UInt64 = 1, serial: String? = "4C530001") -> HostUSBDevice {
        HostUSBDevice(
            registryID: registryID,
            descriptors: USBDescriptors(
                vendorID: 0x0781, productID: 0x5581, usbVersion: 0x0320, controlPacketSize: 9,
                configuration: USBConfiguration(interfaces: [
                    USBInterface(
                        number: 0, interfaceClass: .massStorage, subclass: 0x06, interfaceProtocol: 0x50,
                        endpoints: [
                            USBEndpoint(address: 0x81, transfer: .bulk, maximumPacketSize: 1024),
                            USBEndpoint(address: 0x02, transfer: .bulk, maximumPacketSize: 1024),
                        ])
                ])),
            name: "Ultra", manufacturer: "SanDisk", serial: serial)
    }

    public static func securityKey(registryID: UInt64 = 2) -> HostUSBDevice {
        HostUSBDevice(
            registryID: registryID,
            descriptors: USBDescriptors(
                vendorID: 0x1050, productID: 0x0407, usbVersion: 0x0200, controlPacketSize: 64,
                configuration: USBConfiguration(interfaces: [
                    USBInterface(
                        number: 0, interfaceClass: .hid,
                        endpoints: [USBEndpoint(address: 0x81, transfer: .interrupt, maximumPacketSize: 8)]),
                    USBInterface(
                        number: 1, interfaceClass: .hid,
                        endpoints: [
                            USBEndpoint(address: 0x04, transfer: .interrupt, maximumPacketSize: 64),
                            USBEndpoint(address: 0x84, transfer: .interrupt, maximumPacketSize: 64),
                        ]),
                    USBInterface(
                        number: 2, interfaceClass: .smartCard,
                        endpoints: [
                            USBEndpoint(address: 0x02, transfer: .bulk, maximumPacketSize: 64),
                            USBEndpoint(address: 0x82, transfer: .bulk, maximumPacketSize: 64),
                        ]),
                ])),
            name: "YubiKey OTP+FIDO+CCID", manufacturer: "Yubico", serial: nil)
    }

    public static func webcam(registryID: UInt64 = 3) -> HostUSBDevice {
        HostUSBDevice(
            registryID: registryID,
            descriptors: USBDescriptors(
                vendorID: 0x046D, productID: 0x082D, deviceClass: .miscellaneous, deviceSubclass: 2,
                deviceProtocol: 1,
                configuration: USBConfiguration(
                    interfaces: [
                        USBInterface(
                            number: 0, interfaceClass: .video, subclass: 1,
                            endpoints: [USBEndpoint(address: 0x83, transfer: .interrupt, maximumPacketSize: 64)]),
                        USBInterface(number: 1, interfaceClass: .video, subclass: 2),
                        USBInterface(
                            number: 1, alternate: 1, interfaceClass: .video, subclass: 2,
                            endpoints: [USBEndpoint(address: 0x81, transfer: .isochronous, maximumPacketSize: 192)]),
                    ],
                    functions: [USBFunction(firstInterface: 0, interfaceCount: 2, functionClass: .video)])),
            name: "HD Pro Webcam C920", manufacturer: "Logitech", serial: "A1B2C3D4")
    }

    // A USB Ethernet adapter, which uses the vendor class as common chips do.
    public static func ethernetAdapter(registryID: UInt64 = 4) -> HostUSBDevice {
        HostUSBDevice(
            registryID: registryID,
            descriptors: USBDescriptors(
                vendorID: 0x0BDA, productID: 0x8153, usbVersion: 0x0300, controlPacketSize: 9,
                configuration: USBConfiguration(interfaces: [
                    USBInterface(
                        number: 0, interfaceClass: .vendorSpecific, subclass: 0xFF,
                        endpoints: [
                            USBEndpoint(address: 0x81, transfer: .bulk, maximumPacketSize: 1024),
                            USBEndpoint(address: 0x02, transfer: .bulk, maximumPacketSize: 1024),
                            USBEndpoint(address: 0x83, transfer: .interrupt, maximumPacketSize: 2),
                        ])
                ])),
            name: "USB 10/100/1000 LAN", manufacturer: "Realtek", serial: "000001")
    }
}
