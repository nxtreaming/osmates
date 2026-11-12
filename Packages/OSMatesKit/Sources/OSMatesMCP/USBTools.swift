import Foundation
import OSMatesApplication
import OSMatesDomain

// A machine's USB devices, which `vm usb` and the vm_usb tools describe alike (ADR-0191). Device names are the
// device's own strings, which the Mac read and cleaned, not the guest's.
extension VirtualMachineToolbox {
    public static func describe(_ listing: USBDeviceListing) -> [HostText] {
        var lines: [HostText] = []
        if listing.availability != .ready {
            lines.append("\(host: listing.machine): \(host: listing.availability.sentence)")
        }
        if listing.pointsToAccessoriesMenu {
            lines.append("No USB device is given to OSMates. \(host: USBDeviceListing.accessoriesMenu)")
        } else if !listing.devices.isEmpty {
            lines.append("USB devices given to OSMates, as \(host: listing.machine) sees them:")
            lines += listing.devices.map { "  " + describe($0) }
        }
        let away = listing.remembered.filter { !$0.present }
        if !away.isEmpty {
            lines.append(
                "Remembered, attached again when given: "
                    + HostText(host: away.map { "\($0.key.displayName) (\($0.key))" }.joined(separator: ", ")) + ".")
        }
        return lines
    }

    // "Ultra (0781:5581), mass storage, SuperSpeed: attached, remembered."
    public static func describe(_ entry: USBDeviceEntry) -> HostText {
        let device = entry.device
        var facts = ["\(entry.label) (\(device.hexID))"]
        facts.append(contentsOf: device.classes.prefix(3).map(\.name))
        if let speed = device.speed { facts.append(speed.words) }
        var state: [String] = []
        if entry.attached {
            state.append("attached")
        } else if let refusal = entry.refusal {
            state.append("refused: \(refusal.reason)")
        } else {
            state.append("not attached")
        }
        if entry.remembered { state.append("remembered") }
        var line = HostText(host: facts.joined(separator: ", ") + ": " + state.joined(separator: ", ") + ".")
        for warning in entry.warnings where !entry.attached {
            line += " \(host: warning.sentence)"
        }
        return line
    }

    // What an attach or a detach did.
    public static func describe(_ change: USBDeviceChange, machine: String, attached: Bool) -> HostText {
        if attached {
            return "\(host: change.name) is attached to \(host: machine), which attaches it again whenever it is given."
        }
        guard let entry = change.entry else {
            return "\(host: machine) no longer remembers \(host: change.name)."
        }
        return "\(host: entry.label) was detached from \(host: machine), which no longer remembers it."
    }

    // The warnings an attach of `selector` would meet, read before it goes ahead; none when the listing cannot tell.
    public static func warnings(attaching selector: USBDeviceSelector, in listing: USBDeviceListing) -> [HostText] {
        guard let entry = listing.devices.first(where: { selector.matches($0.device) }), !entry.attached else {
            return []
        }
        return entry.warnings.map { "\(host: entry.label): \(host: $0.sentence)" }
    }

    static func usbSelector(_ arguments: [String: JSONValue]) throws -> USBDeviceSelector {
        let device = try Self.string(arguments, "device")
        let serial = arguments["serial"]?.stringValue
        do {
            return try USBDeviceSelector(device, serial: serial)
        } catch {
            throw ToolError(error.description)
        }
    }

    func usbDevices(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try Self.string(arguments, "vm")
        let listing = try await service.usbDevices(of: machine)
        return MCPToolResult(
            content: [.text(GuestData.text(Self.describe(listing).joined(separator: "\n")))],
            structuredContent: ["usb": try JSONValue(encoding: listing)])
    }

    // A device with isochronous endpoints is warned of in the result, beside the device as it went in.
    func usbAttach(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try Self.string(arguments, "vm")
        let selector = try Self.usbSelector(arguments)
        let change = try await service.attachUSB(selector, to: machine)
        var lines = [Self.describe(change, machine: machine, attached: true)]
        lines += (change.entry?.warnings ?? []).map { HostText(host: $0.sentence) }
        return MCPToolResult(
            content: [.text(GuestData.text(lines.joined(separator: " ")))],
            structuredContent: ["device": try JSONValue(encoding: change)])
    }

    func usbDetach(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try Self.string(arguments, "vm")
        let selector = try Self.usbSelector(arguments)
        let change = try await service.detachUSB(selector, from: machine)
        return MCPToolResult(
            content: [.text(GuestData.text(Self.describe(change, machine: machine, attached: false)))],
            structuredContent: ["device": try JSONValue(encoding: change)])
    }
}
