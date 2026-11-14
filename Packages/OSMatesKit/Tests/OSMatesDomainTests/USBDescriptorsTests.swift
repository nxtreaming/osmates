import Foundation
import Testing

@testable import OSMatesDomain

// The descriptors a device sends, read with every length checked (ADR-0191).
@Suite struct USBDescriptorsTests {
    @Test func readsAFlashDrivesDeviceAndInterfaces() throws {
        let bytes = USBDescriptorBytes.flashDrive
        let descriptors = try USBDescriptors(
            device: Data(bytes.prefix(18)), configuration: Data(bytes.dropFirst(18)))
        #expect(descriptors.vendorID == 0x0781)
        #expect(descriptors.productID == 0x5581)
        #expect(descriptors.usbVersion == 0x0320)
        #expect(descriptors.classes == [.massStorage])
        #expect(descriptors.interfaces.count == 1)
        #expect(descriptors.interfaces[0].endpoints.map(\.transfer) == [.bulk, .bulk])
        #expect(descriptors.interfaces[0].endpoints.map(\.maximumPacketSize) == [1024, 1024])
        #expect(descriptors.interfaces[0].endpoints[0].isIn)
        #expect(!descriptors.hasIsochronousEndpoints)
        #expect(descriptors.speed == .superSpeed)
    }

    @Test func findsIsochronousEndpointsInAnAlternateSetting() throws {
        let bytes = USBDescriptorBytes.webcam
        let descriptors = try USBDescriptors(device: Data(bytes.prefix(18)), configuration: Data(bytes.dropFirst(18)))
        #expect(descriptors.hasIsochronousEndpoints)
        #expect(descriptors.interfaces.map(\.alternate) == [0, 0, 1])
        #expect(
            descriptors.interfaces[2].endpoints == [
                USBEndpoint(
                    address: 0x81, transfer: .isochronous, maximumPacketSize: 960, additionalTransactions: 1,
                    interval: 1)
            ])
        // The device's own class says its interfaces' association does: the function, then the interfaces.
        #expect(descriptors.classes == [.miscellaneous, .video])
        #expect(
            descriptors.configuration?.functions == [
                USBFunction(firstInterface: 0, interfaceCount: 2, functionClass: .video)
            ])
        #expect(descriptors.speed == .high)
    }

    // A SuperSpeed endpoint's companion gives its bytes a service interval, and a SuperSpeedPlus isochronous one's
    // follow (ADR-0208); a companion too short, or before any endpoint, is left out.
    @Test func readsTheBytesASuperSpeedEndpointMovesAnInterval() throws {
        let set = USBDescriptorBytes.configuration(
            [
                [0x06, 0x30, 0x00, 0x00, 0x00, 0x00],
                USBDescriptorBytes.interface(0, endpoints: 0, class: 0x0E, subclass: 2),
                USBDescriptorBytes.interface(0, alternate: 1, endpoints: 3, class: 0x0E, subclass: 2),
                USBDescriptorBytes.endpoint(0x81, 0x05, size: 1024, interval: 1), [0x06, 0x30, 0x02, 0x01, 0x00, 0x18],
                USBDescriptorBytes.endpoint(0x82, 0x05, size: 1024, interval: 1), [0x06, 0x30, 0x0F, 0x82, 0x00, 0x00],
                [0x08, 0x31, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00],
                USBDescriptorBytes.endpoint(0x83, 0x05, size: 1024, interval: 4), [0x05, 0x30, 0x00, 0x00, 0x00],
            ], interfaces: 1)
        let configuration = try USBConfiguration(Data(set))
        let endpoints = configuration.interfaces[1].endpoints
        #expect(endpoints.map(\.bytesPerInterval) == [0x1800, 0x2_0000, nil])
        #expect(endpoints.map(\.interval) == [1, 1, 4])
        #expect(configuration.interfaces[0].endpoints.isEmpty)
    }

    @Test func skipsClassDescriptorsAndReadsFullSpeedFromBulkEndpoints() throws {
        let bytes = USBDescriptorBytes.securityKey
        let descriptors = try USBDescriptors(device: Data(bytes.prefix(18)), configuration: Data(bytes.dropFirst(18)))
        #expect(descriptors.interfaces.map(\.interfaceClass) == [.hid, .hid, .smartCard])
        #expect(descriptors.interfaces.map(\.endpoints.count) == [1, 2, 2])
        #expect(descriptors.classes == [.hid, .smartCard])
        #expect(descriptors.speed == .full)
    }

    @Test func aDeviceWithoutAConfigurationHasNoInterfaces() throws {
        let descriptors = try USBDescriptors(device: Data(USBDescriptorBytes.flashDrive.prefix(18)), configuration: nil)
        #expect(descriptors.configuration == nil)
        #expect(descriptors.interfaces.isEmpty)
        #expect(descriptors.classes.isEmpty)
    }

    @Test func refusesADeviceDescriptorThatIsShortOrNotOne() {
        let device = Array(USBDescriptorBytes.flashDrive.prefix(18))
        #expect(throws: USBDescriptorError.short(.device, 17)) {
            try USBDescriptors(device: Data(device.prefix(17)), configuration: nil)
        }
        var wrongType = device
        wrongType[1] = 2
        #expect(throws: USBDescriptorError.wrongType(.device, 2)) {
            try USBDescriptors(device: Data(wrongType), configuration: nil)
        }
        var wrongLength = device
        wrongLength[0] = 9
        #expect(throws: USBDescriptorError.badLength(.device, 9)) {
            try USBDescriptors(device: Data(wrongLength), configuration: nil)
        }
    }

    @Test func refusesASetWhoseLengthsRunPastItsEnd() {
        let set = Array(USBDescriptorBytes.flashDrive.dropFirst(18))
        // wTotalLength past the bytes read.
        #expect(throws: USBDescriptorError.truncated(declared: set.count, read: set.count - 1)) {
            try USBConfiguration(Data(set.dropLast()))
        }
        // An endpoint whose length runs past the set.
        var long = set
        long[9 + 9] = 0x40
        #expect(throws: USBDescriptorError.self) { try USBConfiguration(Data(long)) }
        // A descriptor of length 0 would loop forever, and of 1 has no type.
        for length: UInt8 in [0, 1] {
            var zero = set
            zero[9] = length
            #expect(throws: USBDescriptorError.badLength(.other, Int(length))) { try USBConfiguration(Data(zero)) }
        }
        // An interface descriptor shorter than its fields.
        var shortInterface = USBDescriptorBytes.configuration([[0x05, 0x04, 0, 0, 0]], interfaces: 1)
        shortInterface[9] = 5
        #expect(throws: USBDescriptorError.badLength(.interface, 5)) { try USBConfiguration(Data(shortInterface)) }
        // A total shorter than the configuration descriptor itself.
        var total = set
        total[2] = 4
        total[3] = 0
        #expect(throws: USBDescriptorError.badLength(.configuration, 4)) { try USBConfiguration(Data(total)) }
    }

    @Test func readsOnlyTheBytesTheSetNames() throws {
        // Bytes after wTotalLength are another configuration's, which a set does not read.
        let set = USBDescriptorBytes.flashDrive.dropFirst(18) + [0x09, 0x04, 1, 0, 0, 0xFF, 0, 0, 0]
        let configuration = try USBConfiguration(Data(set))
        #expect(configuration.interfaces.map(\.interfaceClass) == [.massStorage])
    }

    @Test func anEndpointBeforeAnyInterfaceBelongsToNone() throws {
        let set = USBDescriptorBytes.configuration(
            [
                USBDescriptorBytes.endpoint(0x81, 0x01, size: 64),
                USBDescriptorBytes.interface(0, endpoints: 0, class: 3),
            ],
            interfaces: 1)
        let configuration = try USBConfiguration(Data(set))
        #expect(configuration.interfaces.count == 1)
        #expect(configuration.interfaces[0].endpoints.isEmpty)
    }

    @Test func wordsTheVersionAsBCD() {
        #expect(USBStrings.version(0x0320) == "3.2")
        #expect(USBStrings.version(0x0200) == "2.0")
        #expect(USBStrings.version(0x0201) == "2.01")
        #expect(USBStrings.version(0x0110) == "1.1")
    }
}
