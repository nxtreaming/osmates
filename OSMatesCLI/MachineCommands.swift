import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain

extension VirtualMachineCommand {
    struct Create: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create a machine from an image.",
            discussion: """
                The first machine made from an image downloads the image, which can take a few minutes. A macOS \
                machine downloads Apple's newest restore image for this Mac, about 17 GB, unless --ipsw names one, \
                and installs it, which takes several minutes more. With --password-stdin, its first boot creates \
                your account and logs in; without, Setup Assistant runs in its window.
                """
        )

        @Argument(help: "The machine's name: lowercase letters, digits and hyphens. It is also the guest's host name.")
        var name: String

        @Option(help: "The image to create the machine from; see `osmates vm images`.")
        var image = "debian-13"

        @Option(help: "Number of virtual CPUs.")
        var cpus = 4

        @Option(help: "Memory, such as 4G or 512M. Defaults to 4G, or 8G for macOS.")
        var memory: ByteCount?

        @Option(help: "Size of the root disk, such as 32G. Defaults to 32G, or 64G for macOS.")
        var disk: ByteCount?

        @Option(help: "Give the machine a screen of this size, such as 1600x900, with a keyboard and pointer.")
        var display: DisplaySize?

        @Option(help: "The guest account's name. Defaults to your user name.")
        var user: String?

        @Option(name: .customLong("ssh-key"), help: "A public key file that may log in over SSH; repeatable.")
        var sshKeys: [String] = []

        @Option(help: "macOS: a restore image (IPSW) file to install instead of the newest one.")
        var ipsw: String?

        @Flag(help: "macOS: read the account's password from standard input.")
        var passwordStdin = false

        @Flag(help: "macOS: turn on Remote Login (SSH) for the account.")
        var remoteLogin = false

        @OptionGroup var output: OutputOptions

        func run() async throws {
            let keys = try sshKeys.map { path in
                try String(contentsOf: URL(filePath: (path as NSString).expandingTildeInPath), encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let macOS = image == RestoreImage.catalogID
            let password = passwordStdin ? readLine(strippingNewline: true) ?? "" : nil
            let request = MachineRequest(
                name: name, image: image, cpuCount: cpus,
                memorySize: memory?.bytes ?? (macOS ? 8 << 30 : 4 << 30),
                diskSize: disk?.bytes ?? (macOS ? 64 << 30 : 32 << 30),
                display: display?.spec, user: user, authorizedKeys: keys,
                restoreImageFile: ipsw.map { URL(filePath: ($0 as NSString).expandingTildeInPath) },
                password: password, enablesRemoteLogin: remoteLogin)
            let service = makeService()
            // Installing macOS takes minutes; its progress shows in the machine's status meanwhile.
            let progress = macOS && !output.json ? Task { await printProgress(of: name, in: service) } : nil
            defer { progress?.cancel() }
            let machine = try await service.createMachine(request)
            if output.json {
                try output.printJSON(machine)
                return
            }
            print(
                "Created \(machine.name): \(machine.cpuCount) CPUs, \(ByteCount(machine.memorySize)) memory, "
                    + "\(ByteCount(machine.diskSize)) disk. Start it with `osmates vm start \(machine.name)`.")
        }
    }

    struct Delete: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete a stopped machine and its disk.")

        @Argument(help: "The machine's name or identifier.")
        var machine: String

        func run() async throws {
            try await makeService().deleteMachine(named: machine)
            print("Deleted \(machine).")
        }
    }

    struct Images: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List the images machines can be created from.")

        @OptionGroup var output: OutputOptions

        func run() async throws {
            let images = try await makeService().images()
            if output.json {
                try output.printJSON(images)
                return
            }
            for image in images {
                print("\(image.id.padding(toLength: 12, withPad: " ", startingAt: 0))  \(image.title)")
            }
            print(
                "\(RestoreImage.catalogID.padding(toLength: 12, withPad: " ", startingAt: 0))  The newest macOS this Mac runs"
            )
        }
    }
}

struct ByteCount: ExpressibleByArgument, CustomStringConvertible {
    var bytes: UInt64

    init(_ bytes: UInt64) {
        self.bytes = bytes
    }

    init?(argument: String) {
        let text = argument.uppercased().replacingOccurrences(of: "IB", with: "").replacingOccurrences(
            of: "B", with: "")
        let units: [Character: UInt64] = ["K": 1 << 10, "M": 1 << 20, "G": 1 << 30, "T": 1 << 40]
        let (digits, scale) =
            if let unit = text.last, let scale = units[unit] { (text.dropLast(), scale) } else { (Substring(text), 1) }
        guard let value = UInt64(digits), value > 0, value <= UInt64.max / scale else { return nil }
        bytes = value * scale
    }

    var defaultValueDescription: String { description }

    var description: String {
        for (unit, scale) in [("TiB", UInt64(1) << 40), ("GiB", 1 << 30), ("MiB", 1 << 20), ("KiB", 1 << 10)]
        where bytes >= scale && bytes % scale == 0 {
            return "\(bytes / scale) \(unit)"
        }
        return "\(bytes) bytes"
    }
}

struct DisplaySize: ExpressibleByArgument {
    var spec: DisplaySpec

    init?(argument: String) {
        let parts = argument.lowercased().split(separator: "x")
        guard parts.count == 2, let width = Int(parts[0]), let height = Int(parts[1]) else { return nil }
        spec = DisplaySpec(width: width, height: height)
    }
}

// Prints each change of the machine's status detail, such as installation progress, until cancelled.
private func printProgress(of name: String, in service: any VirtualMachineService) async {
    var last: String?
    while !Task.isCancelled {
        let detail = try? await service.virtualMachines().first { $0.name == name }?.detail
        if let detail, detail != last {
            // Written at once: print buffers until exit when the output is not a terminal.
            FileHandle.standardOutput.write(Data((detail + "\n").utf8))
            last = detail
        }
        try? await Task.sleep(for: .seconds(2))
    }
}
