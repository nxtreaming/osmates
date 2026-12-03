import AccessoryAccess
import Foundation
import IOKit
import IOUSBHost
import OSMatesApplication
import Testing

@testable import OSMatesAccessories

// IOKit's and AccessoryAccess's codes as the engine's passthrough reads them (ADR-0192), on macOS 27 (ADR-0221).
@Suite struct IOUSBHostStatusTests {
    static func code(_ value: UInt32) -> IOReturn {
        IOReturn(bitPattern: value)
    }

    @available(macOS 27.0, *)
    @Test func mapsIOKitsReturnCodes() {
        let expected: [(IOReturn, USBHostFailure?)] = [
            (IOReturn(kIOReturnSuccess), nil),
            // A short read.
            (IOReturn(kIOReturnUnderrun), nil),
            // kUSBHostReturnPipeStalled and kIOUSBPipeStalled.
            (Self.code(0xE000_5000), .stalled),
            (Self.code(0xE000_404F), .stalled),
            (IOReturn(kIOReturnOverrun), .overrun),
            (IOReturn(kIOReturnNotReady), .notReady),
            (IOReturn(kIOReturnNoDevice), .gone),
            (IOReturn(kIOReturnOffline), .gone),
            (IOReturn(kIOReturnNotAttached), .gone),
            (IOReturn(kIOReturnNotResponding), .notResponding),
            (IOReturn(kIOReturnTimeout), .notResponding),
            // kIOUSBTransactionTimeout.
            (Self.code(0xE000_4051), .notResponding),
            (IOReturn(kIOReturnAborted), .aborted),
            (IOReturn(kIOReturnNoMemory), .failed(IOReturn(kIOReturnNoMemory))),
        ]
        for (status, failure) in expected {
            #expect(IOUSBHostConnection.failure(status) == failure, "\(String(UInt32(bitPattern: status), radix: 16))")
        }
    }

    @available(macOS 27.0, *)
    @Test func readsTheErrorsOfIOUSBHostsCalls() {
        let notReady = NSError(domain: IOUSBHostErrorDomain, code: Int(IOReturn(kIOReturnNotReady)))
        #expect(IOUSBHostConnection.failure(notReady as any Error) == .notReady)
        let other = NSError(domain: NSCocoaErrorDomain, code: 4)
        #expect(IOUSBHostConnection.failure(other as any Error) == .failed(4))
    }

    @available(macOS 27.0, *)
    @Test func keepsWhatAReadFilledAndNothingOfAWrite() {
        let buffer = IOBuffer(NSMutableData(data: Data([1, 2, 3, 4, 5, 6, 7, 8])))
        #expect(IOUSBHostConnection.result(IOReturn(kIOReturnSuccess), buffer, 3) == .success(Data([1, 2, 3])))
        #expect(IOUSBHostConnection.result(IOReturn(kIOReturnSuccess), buffer, 99).map(\.count) == .success(8))
        #expect(IOUSBHostConnection.result(IOReturn(kIOReturnSuccess), nil, 8) == .success(Data()))
        #expect(IOUSBHostConnection.result(IOReturn(kIOReturnOverrun), buffer, 8) == .failure(.overrun))
    }

    // Without IOKit's match: an endpoint 0 of 64 bytes, as a full-speed security key has, is no high speed.
    @available(macOS 27.0, *)
    @Test func takesTheSpeedTheDescriptorsTell() {
        func device(usb: UInt16, packetSize: UInt8) -> Data {
            Data([18, 1, UInt8(usb & 0xFF), UInt8(usb >> 8), 0, 0, 0, packetSize, 0x50, 0x10, 7, 4, 0, 1, 1, 2, 3, 1])
        }
        func configuration(bulk size: UInt16) -> Data {
            let (low, high) = (UInt8(size & 0xFF), UInt8(size >> 8))
            return Data(
                [9, 2, 32, 0, 1, 1, 0, 0x80, 50, 9, 4, 0, 0, 2, 0x08, 6, 0x50, 0]
                    + [7, 5, 0x81, 2, low, high, 0, 7, 5, 0x02, 2, low, high, 0])
        }
        let key = device(usb: 0x0200, packetSize: 64)
        #expect(IOUSBHostConnection.speed(described: key, configuration: nil) == .full)
        #expect(IOUSBHostConnection.speed(described: key, configuration: configuration(bulk: 64)) == .full)
        #expect(IOUSBHostConnection.speed(described: key, configuration: configuration(bulk: 512)) == .high)
        let drive = device(usb: 0x0320, packetSize: 9)
        #expect(IOUSBHostConnection.speed(described: drive, configuration: configuration(bulk: 1024)) == .superSpeed)
        #expect(IOUSBHostConnection.speed(described: Data([1, 2, 3]), configuration: nil) == .full)
    }

    @available(macOS 27.0, *)
    @Test func wordsAccessoryAccessCodesAsTheFrameworksAttachDoes() {
        func failure(_ code: AAError.Code) -> USBAttachFailure {
            AccessoryAccessDevices.attachFailure(NSError(domain: AAErrorDomain, code: code.rawValue))
        }
        #expect(failure(.accessoryNotAccessible) == .inUse)
        #expect(failure(.invalidAccessoryState) == .notReady)
        guard case .refused(let reason) = failure(.internalError) else {
            Issue.record("an internal error is refused with its words")
            return
        }
        #expect(reason.hasPrefix("macOS's accessory service did not answer"))
    }
}
