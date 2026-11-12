import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// vm_usb_devices in every profile, vm_usb_attach and vm_usb_detach in the full one, and the words `vm usb` shares
// with them (ADR-0191).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineToolboxUSBTests {
    let control = FakeMachineControl()
    let harness: Harness

    init() {
        harness = Harness(control: control)
    }

    func startMachine(given devices: [HostUSBDevice]) async throws {
        control.usb = FakeMachineControl.USBWorker(
            listing: USBDeviceListing(
                machine: "alpine", availability: .ready, devices: devices.map { USBDeviceEntry(device: $0) }))
        var spec = VirtualMachineSpec(
            name: "alpine", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: "")))
        spec.id = VirtualMachineID()
        _ = try await harness.supervisor.start(spec)
        _ = try await harness.supervisor.checkIn(spec.id, worker: 7, control: control)
        try await harness.supervisor.report(.running, detail: nil, for: spec.id)
    }

    func text(_ result: JSONValue) -> String {
        (result["content"]?.arrayValue ?? []).compactMap { $0["text"]?.stringValue }.joined(separator: "\n")
    }

    @Test func listingIsInEveryProfileAndChangesOnlyInTheFullOne() {
        for profile in AgentProfile.allCases {
            #expect(VirtualMachineToolbox.allows(profile, "vm_usb_devices"), "\(profile)")
            #expect(VirtualMachineToolbox.allows(profile, "vm_usb_attach") == (profile == .full), "\(profile)")
            #expect(VirtualMachineToolbox.allows(profile, "vm_usb_detach") == (profile == .full), "\(profile)")
        }
        #expect(AgentProfile.operator.allows(.usb) == false)
        let names = Set(VirtualMachineToolbox.allTools.map(\.name))
        #expect(names.isSuperset(of: ["vm_usb_devices", "vm_usb_attach", "vm_usb_detach"]))
    }

    @Test func listsTheGivenDevicesAndPointsToTheMenuWithoutOne() async throws {
        try await startMachine(given: [])
        let empty = try await harness.callTool("vm_usb_devices", ["vm": "alpine"])
        #expect(text(empty).contains("Virtual Machine Accessories menu"))
        ToolResultCheck.check(empty, tool: "vm_usb_devices")

        control.usb = FakeMachineControl.USBWorker(
            listing: USBDeviceListing(
                machine: "alpine", availability: .ready,
                devices: [FakeUSBDevices.webcam(), FakeUSBDevices.flashDrive()].map { USBDeviceEntry(device: $0) }))
        let result = try await harness.callTool("vm_usb_devices", ["vm": "alpine"])
        #expect(result["isError"] != true)
        #expect(text(result).contains("HD Pro Webcam C920 (046d:082d)"))
        #expect(text(result).contains("isochronous endpoints"))
        #expect(result["structuredContent"]?["usb"]?["devices"]?.arrayValue?.count == 2)
        ToolResultCheck.check(result, tool: "vm_usb_devices")
    }

    @Test func attachesAndDetachesByIDAndSerial() async throws {
        try await startMachine(given: [FakeUSBDevices.flashDrive()])

        let attached = try await harness.callTool(
            "vm_usb_attach", ["vm": "alpine", "device": "0781:5581", "serial": "4C530001"])
        #expect(attached["isError"] != true)
        #expect(control.usb.attached == [try USBDeviceSelector("0781:5581", serial: "4C530001")])
        #expect(text(attached).contains("Ultra is attached to alpine"))
        ToolResultCheck.check(attached, tool: "vm_usb_attach")

        let detached = try await harness.callTool("vm_usb_detach", ["vm": "alpine", "device": "0781:5581"])
        #expect(detached["isError"] != true)
        #expect(control.usb.detached == [try USBDeviceSelector("0781:5581")])
        ToolResultCheck.check(detached, tool: "vm_usb_detach")
    }

    @Test func refusesAnArgumentThatIsNoID() async throws {
        try await startMachine(given: [FakeUSBDevices.flashDrive()])
        let result = try await harness.callTool("vm_usb_attach", ["vm": "alpine", "device": "SanDisk"])
        #expect(result["isError"] == true)
        #expect(text(result).contains("vendor and product in hex"))
        #expect(control.usb.attached.isEmpty)
    }

    @Test func aRefusalNamesTheDeviceAndTheReason() async throws {
        try await startMachine(given: [FakeUSBDevices.ethernetAdapter()])
        var worker = control.usb
        worker.attachFailure = .usbDeviceRefused(
            machine: "alpine", device: "USB 10/100/1000 LAN", reason: .networkClass(.vendorSpecific, sandbox: false),
            remembered: false)
        control.usb = worker
        let result = try await harness.callTool("vm_usb_attach", ["vm": "alpine", "device": "0bda:8153"])
        #expect(result["isError"] == true)
        #expect(text(result).contains("alpine does not take USB 10/100/1000 LAN"))
        #expect(result["structuredContent"]?["error"]?["code"] == "usbDeviceRefused")
    }

    @Test func warnsOfAnIsochronousDeviceBeforeItsAttach() throws {
        let listing = USBDeviceListing(
            machine: "alpine", availability: .ready,
            devices: [
                USBDeviceEntry(device: FakeUSBDevices.webcam()), USBDeviceEntry(device: FakeUSBDevices.flashDrive()),
            ])
        let webcam = VirtualMachineToolbox.warnings(attaching: try USBDeviceSelector("046d:082d"), in: listing)
        #expect(
            webcam.map(\.description) == [
                "HD Pro Webcam C920: " + USBWarning.isochronous.sentence
            ])
        #expect(VirtualMachineToolbox.warnings(attaching: try USBDeviceSelector("0781:5581"), in: listing).isEmpty)
    }

    @Test func describesADevicesStateAndWhatTheMachineRemembers() throws {
        let away = USBDeviceKey(vendorID: 0x1050, productID: 0x0407, name: "YubiKey OTP+FIDO+CCID")
        let listing = USBDeviceListing(
            machine: "alpine", availability: .ready,
            devices: [
                USBDeviceEntry(device: FakeUSBDevices.flashDrive(), attached: true, remembered: true),
                USBDeviceEntry(
                    device: FakeUSBDevices.ethernetAdapter(), refusal: .networkClass(.vendorSpecific, sandbox: true)),
            ],
            remembered: [USBRememberedDevice(key: away, present: false)])
        let lines = VirtualMachineToolbox.describe(listing).map(\.description)
        #expect(lines.contains("  Ultra (0781:5581), mass storage, SuperSpeed (5 Gb/s or more): attached, remembered."))
        #expect(
            lines.contains {
                $0.contains("USB 10/100/1000 LAN (0bda:8153)") && $0.contains("refused: it has a vendor-specific")
            })
        #expect(lines.last == "Remembered, attached again when given: YubiKey OTP+FIDO+CCID (1050:0407).")
        let stopped = VirtualMachineToolbox.describe(
            USBDeviceListing.remembered([away], machine: "alpine", availability: .notRunning)
        ).map(\.description)
        #expect(stopped.first == "alpine: It takes devices while it runs: macOS gives them to a running machine.")
    }
}
