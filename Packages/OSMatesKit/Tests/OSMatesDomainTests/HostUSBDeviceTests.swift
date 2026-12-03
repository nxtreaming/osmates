import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// A device's record, how a machine remembers and names it, and which devices a limited machine refuses (ADR-0191,
// ADR-0086 decision 17).
@Suite struct HostUSBDeviceTests {
    @Test func aLimitedMachineRefusesANetworkAdaptersClasses() {
        let adapter = FakeUSBDevices.ethernetAdapter()
        #expect(adapter.networkClasses == [.vendorSpecific])
        #expect(USBRefusal.policy(for: adapter, egress: .open, sandbox: false) == nil)
        #expect(
            USBRefusal.policy(for: adapter, egress: .allowlist, sandbox: false)
                == .networkClass(.vendorSpecific, sandbox: false))
        #expect(
            USBRefusal.policy(for: adapter, egress: .blocked, sandbox: false)
                == .networkClass(.vendorSpecific, sandbox: false))
        // A sandbox is never open, but refuses whatever its policy says.
        #expect(
            USBRefusal.policy(for: adapter, egress: .open, sandbox: true)
                == .networkClass(.vendorSpecific, sandbox: true))
    }

    @Test(arguments: [USBClassCode.communications, .cdcData, .wirelessController, .vendorSpecific])
    func eachNetworkClassOfAnyInterfaceIsRefused(_ code: USBClassCode) {
        let device = HostUSBDevice(
            registryID: 9,
            descriptors: USBDescriptors(
                vendorID: 1, productID: 2,
                configuration: USBConfiguration(interfaces: [
                    USBInterface(number: 0, interfaceClass: .massStorage),
                    USBInterface(number: 1, alternate: 2, interfaceClass: code),
                ])))
        #expect(
            USBRefusal.policy(for: device, egress: .allowlist, sandbox: false) == .networkClass(code, sandbox: false))
    }

    @Test func aNetworkDevicesOwnClassIsRefusedToo() {
        let modem = HostUSBDevice(
            registryID: 9,
            descriptors: USBDescriptors(
                vendorID: 1, productID: 2, deviceClass: .communications,
                configuration: USBConfiguration()))
        #expect(
            USBRefusal.policy(for: modem, egress: .blocked, sandbox: false)
                == .networkClass(.communications, sandbox: false))
    }

    @Test func storageKeysAndCamerasGoToALimitedMachine() {
        for device in [FakeUSBDevices.flashDrive(), FakeUSBDevices.securityKey(), FakeUSBDevices.webcam()] {
            #expect(USBRefusal.policy(for: device, egress: .blocked, sandbox: true) == nil, "\(device.displayName)")
        }
    }

    @Test func anUnconfiguredDeviceGoesOnlyToAnOpenMachine() {
        let unconfigured = HostUSBDevice(
            registryID: 5, descriptors: USBDescriptors(vendorID: 0x05E3, productID: 0x0749))
        #expect(!unconfigured.configured)
        #expect(USBRefusal.policy(for: unconfigured, egress: .open, sandbox: false) == nil)
        #expect(
            USBRefusal.policy(for: unconfigured, egress: .allowlist, sandbox: false)
                == .interfacesUnknown(sandbox: false))
    }

    @Test func warnsOfIsochronousEndpointsOnly() {
        #expect(USBWarning.warnings(for: FakeUSBDevices.webcam()) == [.isochronous])
        #expect(USBWarning.warnings(for: FakeUSBDevices.flashDrive()).isEmpty)
        #expect(USBWarning.warnings(for: FakeUSBDevices.securityKey()).isEmpty)
        #expect(USBDeviceEntry(device: FakeUSBDevices.webcam()).warnings == [.isochronous])
    }

    @Test func showsTheSerialOfDevicesOfTheSameModel() {
        let one = FakeUSBDevices.flashDrive(registryID: 1, serial: "4C530001")
        let two = FakeUSBDevices.flashDrive(registryID: 2, serial: "4C530002")
        let key = FakeUSBDevices.securityKey()
        #expect(one.label(among: [one, key]) == "Ultra")
        #expect(one.label(among: [one, two, key]) == "Ultra (serial 4C530001)")
        #expect(two.label(among: [one, two, key]) == "Ultra (serial 4C530002)")
        let bare = FakeUSBDevices.flashDrive(registryID: 3, serial: nil)
        #expect(bare.label(among: [one, bare]) == "Ultra (no serial)")
    }

    @Test func namesADeviceByItsStringsElseItsID() {
        let named = HostUSBDevice(
            registryID: 1, descriptors: USBDescriptors(vendorID: 0x046D, productID: 0xC52B), name: "Receiver")
        #expect(named.displayName == "Receiver")
        let maker = HostUSBDevice(
            registryID: 1, descriptors: USBDescriptors(vendorID: 0x046D, productID: 0xC52B), manufacturer: "Logitech")
        #expect(maker.displayName == "Logitech device 046d:c52b")
        #expect(
            HostUSBDevice(registryID: 1, descriptors: USBDescriptors(vendorID: 0x046D, productID: 0xC52B)).displayName
                == "USB device 046d:c52b")
    }

    @Test func cleansTheDevicesStrings() {
        #expect(USBStrings.cleaned("  Ultra\u{0}\u{1B}[31m Drive\n ") == "Ultra[31m Drive")
        #expect(USBStrings.cleaned("\u{202E}evil") == "evil")
        #expect(USBStrings.cleaned("   ") == nil)
        #expect(USBStrings.cleaned(nil) == nil)
        let long = String(repeating: "é", count: 200)
        #expect(USBStrings.cleaned(long)?.utf16.count == USBStrings.longest)
        let emoji = String(repeating: "🔑", count: 100)
        #expect((USBStrings.cleaned(emoji)?.utf16.count ?? 0) <= USBStrings.longest)
    }

    @Test func picksADeviceByItsIDAndSerial() throws {
        let one = FakeUSBDevices.flashDrive(registryID: 1, serial: "4C530001")
        let two = FakeUSBDevices.flashDrive(registryID: 2, serial: "4C530002")
        let selector = try USBDeviceSelector("0781:5581")
        #expect(throws: USBSelectorError.ambiguous(selector, serials: ["4C530001", "4C530002"])) {
            try selector.pick(from: [one, two])
        }
        #expect(try USBDeviceSelector("0781:5581", serial: "4C530002").pick(from: [one, two]) == two)
        #expect(try USBDeviceSelector("0781:5581").pick(from: [one]) == one)
        #expect(throws: USBSelectorError.noDevice(try USBDeviceSelector("1050:0407"))) {
            try USBDeviceSelector("1050:0407").pick(from: [one, two])
        }
        #expect(try USBDeviceSelector("0781:5581 ") == USBDeviceSelector(vendorID: 0x0781, productID: 0x5581))
        #expect(try USBDeviceSelector("0BDA:8153").hexID == "0bda:8153")
    }

    @Test(arguments: ["0781", "0781:558", "0781:5581:1", "g781:5581", "", "0781-5581"])
    func refusesWhatIsNoID(_ text: String) {
        #expect(throws: USBSelectorError.notAnID(text)) { try USBDeviceSelector(text) }
    }

    @Test func refusesAnEmptySerial() {
        #expect(throws: USBSelectorError.emptySerial) { try USBDeviceSelector("0781:5581", serial: " ") }
    }

    @Test func remembersEachDeviceOnceAndForgetsIt() {
        let one = USBDeviceKey(vendorID: 0x0781, productID: 0x5581, serial: "1", name: "Ultra")
        let renamed = USBDeviceKey(vendorID: 0x0781, productID: 0x5581, serial: "1", name: "Ultra Fit")
        let two = USBDeviceKey(vendorID: 0x0781, productID: 0x5581, serial: "2")
        var keys = USBDeviceKey.remembering(one, in: [])
        keys = USBDeviceKey.remembering(two, in: keys)
        keys = USBDeviceKey.remembering(renamed, in: keys)
        #expect(keys == [two, renamed])
        #expect(USBDeviceKey.forgetting(one, in: keys) == [two])
        let many = (0..<40).map { USBDeviceKey(vendorID: 1, productID: UInt16($0)) }
        let kept = many.reduce([]) { USBDeviceKey.remembering($1, in: $0) }
        #expect(kept.count == USBDeviceKey.mostRemembered)
        #expect(kept.last == many.last)
    }

    @Test func aKeyMatchesItsDeviceBySerial() {
        let drive = FakeUSBDevices.flashDrive(registryID: 1, serial: "4C530001")
        #expect(drive.key.matches(drive))
        #expect(!USBDeviceKey(vendorID: 0x0781, productID: 0x5581, serial: "other").matches(drive))
        // A device without a serial is any device of its model.
        let bare = FakeUSBDevices.flashDrive(registryID: 2, serial: nil)
        #expect(USBDeviceKey(vendorID: 0x0781, productID: 0x5581).matches(bare))
        #expect(!USBDeviceKey(vendorID: 0x0781, productID: 0x5581).matches(drive))
    }

    @Test func eachRefusalAndAvailabilityRoundTrips() throws {
        let refusals: [USBRefusal] = [
            .networkClass(.cdcData, sandbox: true), .interfacesUnknown(sandbox: false), .noController, .notOnThisEngine,
        ]
        #expect(Set(refusals.map(\.encodedCase)) == Set(USBRefusal.EncodedCase.allCases))
        let availabilities: [USBAvailability] = [
            .ready, .notRunning, .notNow(.paused), .refused(.noController), .unavailable("no entitlement"),
            .needsMacOS(MacOSVersion(27)),
        ]
        #expect(Set(availabilities.map(\.encodedCase)) == Set(USBAvailability.EncodedCase.allCases))
        for refusal in refusals {
            #expect(try JSONDecoder().decode(USBRefusal.self, from: JSONEncoder().encode(refusal)) == refusal)
            #expect(!refusal.reason.isEmpty)
        }
        for availability in availabilities {
            #expect(
                try JSONDecoder().decode(USBAvailability.self, from: JSONEncoder().encode(availability)) == availability
            )
        }
        #expect(
            String(decoding: try JSONEncoder().encode(USBRefusal.noController), as: UTF8.self) == #""noController""#)
        let listing = USBDeviceListing(
            machine: "ubuntu", availability: .ready,
            devices: [USBDeviceEntry(device: FakeUSBDevices.webcam(), attached: true, remembered: true)],
            remembered: [USBRememberedDevice(key: FakeUSBDevices.webcam().key, present: true)])
        #expect(try JSONDecoder().decode(USBDeviceListing.self, from: JSONEncoder().encode(listing)) == listing)
    }

    @Test func pointsToTheAccessoriesMenuWhenNothingIsGiven() {
        #expect(USBDeviceListing(machine: "ubuntu", availability: .ready).pointsToAccessoriesMenu)
        #expect(!USBDeviceListing(machine: "ubuntu", availability: .notRunning).pointsToAccessoriesMenu)
        #expect(
            !USBDeviceListing(
                machine: "ubuntu", availability: .ready, devices: [USBDeviceEntry(device: FakeUSBDevices.flashDrive())]
            ).pointsToAccessoriesMenu)
        #expect(USBDeviceListing.accessoriesMenu.contains("Virtual Machine Accessories"))
    }

    @Test func aRememberedMachineGetsTheFrameworksController() {
        var spec = VirtualMachineSpec(
            name: "debian", cpuCount: 2, memorySize: 2 << 30,
            boot: .uefi(UEFIBoot(variableStore: URL(filePath: "/tmp/vars"))), disks: [])
        spec.discDrives = [DiscDrive()]
        #expect(!spec.hasFrameworkUSBController)
        spec.usbDevices = [USBDeviceKey(vendorID: 0x0781, productID: 0x5581)]
        #expect(spec.hasFrameworkUSBController)
        spec.discController = false
        #expect(!spec.hasFrameworkUSBController)
        // A spec file's machine without drives gets the controller for its remembered devices alone.
        spec.discController = nil
        spec.discDrives = nil
        #expect(spec.hasFrameworkUSBController)
        #expect(!spec.takesDiscsWhileRunning)
    }
}
