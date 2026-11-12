import ArgumentParser
import Foundation
import OSMatesDomain
import OSMatesMCP

// The USB devices the person gives OSMates in macOS's Virtual Machine Accessories menu, as a machine takes them
// (ADR-0191).
extension VirtualMachineCommand {
    struct USB: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "usb",
            abstract: "List, attach and detach the USB devices of this Mac a machine uses.",
            discussion: """
                A machine takes a device only once you give it to OSMates: while a machine runs, choose the device \
                for OSMates in the Virtual Machine Accessories menu in the menu bar, once. Name a device by its \
                vendor and product ID, as list shows it, and by --serial when two devices share it. An attached \
                device is remembered, and goes in again whenever it is given while the machine runs; detach forgets \
                it. A machine whose network access is limited, and an agent sandbox, refuse a device with a \
                communications, CDC data, wireless controller or vendor-specific interface, as a USB network adapter \
                has. While a device is attached the machine saves no memory: detach it to suspend.
                """,
            subcommands: [List.self, Attach.self, Detach.self])

        struct List: AsyncParsableCommand, JSONCommand {
            static let configuration = CommandConfiguration(
                abstract: "List the devices given to OSMates and those the machine remembers.")

            @Argument(help: "The machine's name or identifier.")
            var machine: String

            @OptionGroup var output: OutputOptions<USBDeviceListing>

            func run() async throws {
                let listing = try await makeService().usbDevices(of: machine)
                if output.json {
                    try output.printJSON(listing)
                    return
                }
                for line in VirtualMachineToolbox.describe(listing) {
                    print(line)
                }
            }
        }

        struct Attach: AsyncParsableCommand, JSONCommand {
            static let configuration = CommandConfiguration(
                abstract: "Attach a device to a running machine, as if plugged in, and remember it.",
                discussion: """
                    A device with isochronous endpoints, as a camera or a sound device has, is warned of on standard \
                    error first: the machine may refuse it.
                    """)

            @Argument(help: "The machine's name or identifier.")
            var machine: String

            @Argument(help: ArgumentHelp("The device's vendor and product ID in hex.", valueName: "vendor:product"))
            var device: String

            @Option(help: "The device's serial, when two given devices share its ID.")
            var serial: String?

            @OptionGroup var output: OutputOptions<USBDeviceChange>

            func validate() throws {
                _ = try USB.selector(device, serial: serial)
            }

            func run() async throws {
                let selector = try USB.selector(device, serial: serial)
                let service = makeService()
                if let listing = try? await service.usbDevices(of: machine) {
                    for warning in VirtualMachineToolbox.warnings(attaching: selector, in: listing) {
                        FileHandle.standardError.write(Data("Warning: \(warning)\n".utf8))
                    }
                }
                let change = try await service.attachUSB(selector, to: machine)
                if output.json {
                    try output.printJSON(change)
                    return
                }
                print(VirtualMachineToolbox.describe(change, machine: machine, attached: true))
            }
        }

        struct Detach: AsyncParsableCommand, JSONCommand {
            static let configuration = CommandConfiguration(
                abstract: "Detach a device, as if unplugged, and forget it; a shut-down machine only forgets it.")

            @Argument(help: "The machine's name or identifier.")
            var machine: String

            @Argument(help: ArgumentHelp("The device's vendor and product ID in hex.", valueName: "vendor:product"))
            var device: String

            @Option(help: "The device's serial, when the machine has two of its ID.")
            var serial: String?

            @OptionGroup var output: OutputOptions<USBDeviceChange>

            func validate() throws {
                _ = try USB.selector(device, serial: serial)
            }

            func run() async throws {
                let change = try await makeService().detachUSB(try USB.selector(device, serial: serial), from: machine)
                if output.json {
                    try output.printJSON(change)
                    return
                }
                print(VirtualMachineToolbox.describe(change, machine: machine, attached: false))
            }
        }

        static func selector(_ device: String, serial: String?) throws -> USBDeviceSelector {
            do {
                return try USBDeviceSelector(device, serial: serial)
            } catch {
                throw ValidationError(error.description)
            }
        }
    }
}
