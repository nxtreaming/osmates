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
                your account and logs in; without, Setup Assistant runs in its window. A Windows machine installs \
                Windows 11 Pro from the ISO image that --iso names, which takes about 20 minutes, and needs \
                --password-stdin for its account.
                """
        )

        @Argument(help: "The machine's name: lowercase letters, digits and hyphens. It is also the guest's host name.")
        var name: String

        @Option(help: "The image to create the machine from; see `osmates vm images`.")
        var image = "debian-13"

        @Option(help: "Number of virtual CPUs.")
        var cpus = 4

        @Option(help: "Memory, such as 4G or 512M. Defaults to 4G, or 8G for macOS and Windows.")
        var memory: ByteCount?

        @Option(help: "Size of the root disk, such as 32G. Defaults to 32G, or 64G for macOS and Windows.")
        var disk: ByteCount?

        @Option(help: "Give the machine a screen of this size, such as 1600x900, with a keyboard and pointer.")
        var display: DisplaySize?

        @Option(help: "Windows: with --display, 2 to draw at 200% in a window of half as many points, 1 at 100%.")
        var scale: Int?

        @Option(help: "The guest account's name. Defaults to your user name.")
        var user: String?

        @Option(name: .customLong("ssh-key"), help: "A public key file that may log in over SSH; repeatable.")
        var sshKeys: [String] = []

        @Option(help: "macOS: a restore image (IPSW) file to install instead of the newest one.")
        var ipsw: String?

        @Option(help: "Windows: the ISO image of Windows 11 for Arm, from Microsoft, to install.")
        var iso: String?

        @Flag(help: "macOS and Windows: read the account's password from standard input.")
        var passwordStdin = false

        @Flag(help: "macOS: turn on Remote Login (SSH) for the account.")
        var remoteLogin = false

        @Option(help: "How the clipboard meets the Mac's: off, to-guest, to-mac or both; both for Windows by default.")
        var clipboard: SharingArgument?

        @OptionGroup var output: OutputOptions

        func validate() throws {
            if scale != nil, display == nil {
                throw ValidationError("--scale goes with --display.")
            }
        }

        func run() async throws {
            let keys = try sshKeys.map { path in
                try String(contentsOf: URL(filePath: (path as NSString).expandingTildeInPath), encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            // The systems that install into the machine, and are larger than a cloud image.
            let installs = [RestoreImage.catalogID, WindowsInstallation.catalogID].contains(image)
            let password = passwordStdin ? readLine(strippingNewline: true) ?? "" : nil
            let file = { (path: String) in URL(filePath: (path as NSString).expandingTildeInPath) }
            let request = MachineRequest(
                name: name, image: image, cpuCount: cpus,
                memorySize: memory?.bytes ?? (installs ? 8 << 30 : 4 << 30),
                diskSize: disk?.bytes ?? (installs ? 64 << 30 : 32 << 30),
                display: display.map { DisplaySpec(width: $0.spec.width, height: $0.spec.height, scale: scale ?? 1) },
                user: user, authorizedKeys: keys,
                restoreImageFile: ipsw.map(file), installationMedia: iso.map(file),
                password: password, enablesRemoteLogin: remoteLogin, clipboard: clipboard?.sharing)
            let service = makeService()
            let job = try await service.startJob(.createMachine(request))
            guard case .machine(let machine) = try result(of: try await follow(job, in: service, quiet: output.json))
            else { return }
            if output.json {
                try output.printJSON(machine)
                return
            }
            print(
                "Created \(machine.name): \(machine.cpuCount) CPUs, \(ByteCount(machine.memorySize)) memory, "
                    + "\(ByteCount(machine.diskSize)) disk. Start it with `osmates vm start \(machine.name)`.")
        }
    }

    struct Clone: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Make a new machine from another, or from one of its snapshots, without copying its disk.",
            discussion: """
                The clone gets a new name, identity and MAC address. A running machine is cloned as it is now and \
                keeps running. --ephemeral deletes the clone once it stops; --owner-pid stops it once that process \
                exits, so `--ephemeral --owner-pid $$` makes a machine for the life of a shell.
                """)

        @Argument(help: "The machine to clone.")
        var source: String

        @Argument(help: "The clone's name: lowercase letters, digits and hyphens.")
        var name: String

        @Option(help: "A snapshot of the source to clone instead of its current state.")
        var snapshot: String?

        @Flag(help: "Delete the clone once it stops.")
        var ephemeral = false

        @Option(name: .customLong("owner-pid"), help: "Stop the clone once this process exits.")
        var owner: Int32?

        @Option(help: "How the clipboard meets the Mac's: off, to-guest, to-mac or both; the source's by default.")
        var clipboard: SharingArgument?

        @OptionGroup var output: OutputOptions

        func run() async throws {
            let clone = try await makeService().cloneMachine(
                CloneRequest(
                    source: source, snapshot: snapshot, name: name, isEphemeral: ephemeral, ownerProcess: owner,
                    clipboard: clipboard?.sharing))
            if output.json {
                try output.printJSON(clone)
                return
            }
            print("Cloned \(source) as \(clone.name). Start it with `osmates vm start \(clone.name)`.")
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
            for (id, title) in [
                (RestoreImage.catalogID, "The newest macOS this Mac runs"),
                (WindowsInstallation.catalogID, "Windows 11 for Arm, from the ISO image that --iso names"),
            ] {
                print("\(id.padding(toLength: 12, withPad: " ", startingAt: 0))  \(title)")
            }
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
