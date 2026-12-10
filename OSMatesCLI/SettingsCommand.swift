import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesXPC

// How a machine's clipboard meets the Mac's pasteboard, as an option takes it.
struct SharingArgument: ExpressibleByArgument {
    var sharing: ClipboardSharing

    init?(argument: String) {
        guard let sharing = ClipboardSharing(rawValue: argument) else { return nil }
        self.sharing = sharing
    }

    static var allValueStrings: [String] { ClipboardSharing.allCases.map(\.rawValue) }
}

// Whether agents' sessions on a machine are recorded, as --record takes it (ADR-0101).
struct RecordingArgument: ExpressibleByArgument {
    var setting: RecordingSetting

    init?(argument: String) {
        guard let setting = RecordingSetting(rawValue: argument) else { return nil }
        self.setting = setting
    }

    static var allValueStrings: [String] { RecordingSetting.allCases.map(\.rawValue) }
}

struct PresetArgument: ExpressibleByArgument {
    var preset: MachinePreset

    init?(argument: String) {
        guard let preset = MachinePreset(rawValue: argument) else { return nil }
        self.preset = preset
    }

    static var allValueStrings: [String] { MachinePreset.allCases.map(\.rawValue) }
}

// How Command reaches a Windows or Linux guest from the window, as an option takes it.
struct ShortcutsArgument: ExpressibleByArgument {
    var profile: ShortcutProfile

    init?(argument: String) {
        guard let profile = ShortcutProfile(rawValue: argument) else { return nil }
        self.profile = profile
    }

    static var allValueStrings: [String] { ShortcutProfile.allCases.map(\.rawValue) }
}

// A network as --network takes it: nat, shared:<name> or host-only:<name> (ADR-0148).
struct NetworkArgument: ExpressibleByArgument {
    var choice: NetworkChoice

    init?(argument: String) {
        guard let choice = NetworkChoice(argument) else { return nil }
        self.choice = choice
    }
}

// A fixed address as --address takes it, in dotted-quad form.
struct AddressArgument: ExpressibleByArgument {
    var address: IPv4Address

    init?(argument: String) {
        guard let address = IPv4Address(argument) else { return nil }
        self.address = address
    }
}

// A share as --share takes it: its name, then = and the folder, which may start with ~ or be relative to the current
// directory. `.` and `..` go by their names, as the shell's `cd` has them, without looking at the disk.
struct ShareArgument: ExpressibleByArgument {
    var name: String
    var folder: URL

    init?(argument: String) {
        guard let separator = argument.firstIndex(of: "="), separator != argument.startIndex else { return nil }
        let path = (String(argument[argument.index(after: separator)...]) as NSString).expandingTildeInPath
        guard !path.isEmpty else { return nil }
        name = String(argument[..<separator])
        let absolute = path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path
        var names: [Substring] = []
        for name in absolute.split(separator: "/") where name != "." {
            if name == ".." {
                _ = names.popLast()
            } else {
                names.append(name)
            }
        }
        folder = URL(filePath: "/" + names.joined(separator: "/"))
    }
}

extension PortForward {
    // For --forward, whose error names what is wrong with the text.
    static func argument(_ text: String) throws -> PortForward {
        do {
            return try PortForward(parsing: text)
        } catch {
            throw ValidationError(error.description)
        }
    }
}

extension PortForward.Key {
    static func argument(_ text: String) throws -> PortForward.Key {
        do {
            return try PortForward.Key(parsing: text)
        } catch {
            throw ValidationError(error.description)
        }
    }
}

extension VirtualMachineCommand {
    struct Settings: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            commandName: "set",
            abstract: "Change a machine's settings, at once when it runs.",
            discussion: """
                Most settings change at once, also while the machine runs. --cpus, --memory, --processor-name, \
                --network, --rosetta, --3d, --secure-boot, --security-key, --hdr and --nested-virtualization change \
                only while it's shut down, and so does --displays, except on a Linux machine, which plugs its \
                displays in at once.

                --disk grows the disk of a shut-down machine as a job that Control-C cancels. The other options apply \
                once the disk has grown.

                A machine from a spec file changes only while it runs. Then only its clipboard, drag and drop, \
                shortcuts, shares, forwards and --keep-awake change, and on the OSMates engine its mute, microphone \
                and camera. A clone made with --preset agent-sandbox takes no clipboard, drag and drop or share.

                Each setting in the app: https://osmates.com/docs/settings

                Examples:
                $ osmates vm set dev --cpus 8 --memory 16G
                $ osmates vm set dev --share code=$HOME/src --forward 8080:80
                $ osmates vm set dev --clipboard off
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        @Option(
            help: ArgumentHelp(
                "How the clipboard meets the Mac's: off, to-guest, to-mac or both.",
                discussion: """
                    to-guest gives the guest the Mac's content on Edit > Paste in the machine's window. to-mac gives \
                    the Mac what changes in the guest while its window is in front. Linux shares plain text only.
                    """))
        var clipboard: SharingArgument?

        @Flag(
            inversion: .prefixedNo,
            help: ArgumentHelp(
                "Drag files between this Mac and a Windows or macOS machine's window.",
                discussion: """
                    It's on for new machines. --no-drag-and-drop refuses a drop on the window and carries nothing \
                    dragged out of it, at once. `osmates vm isolate` turns it off too.
                    """))
        var dragAndDrop: Bool?

        @Flag(
            inversion: .prefixedNo,
            help: ArgumentHelp(
                "Add a Windows machine's apps to the Applications folder.",
                discussion: """
                    Windows machines on the OSMates engine only, where it's on for new machines: each app of the \
                    guest's Start menu gets an app in ~/Applications/OSMates/<machine>, which opens it in Mac \
                    windows of its own. --no-app-launchers removes them, and the apps show in the machine's window.
                    """))
        var appLaunchers: Bool?

        @Option(
            help: ArgumentHelp(
                "How Command reaches a Windows or Linux guest: mac or pc.",
                discussion: """
                    mac, which new machines have, makes Command-C Ctrl+C, Command-Tab Alt+Tab and Command-Space the \
                    Windows or Super key. pc makes Command the Windows or Super key. An agent's keys go as named \
                    either way. macOS machines get the Mac's keys as they are.
                    """))
        var shortcuts: ShortcutsArgument?

        @Option(
            help: ArgumentHelp(
                "A share's name and its folder on the Mac.",
                discussion: """
                    Windows shows it on its share drive, such as Z:\\name. Linux and macOS show it in \
                    /mnt/osmates/name and /Volumes/osmates/name once the guest agent mounts it. A share of the same \
                    name is replaced, which is how --read-only goes on or off for one.
                    """,
                valueName: "name=folder"))
        var share: [ShareArgument] = []

        @Flag(help: "The guest only reads the shares this command gives.")
        var readOnly = false

        @Flag(help: "The Mac's changes to the shares this command gives don't reach the guest's file watchers.")
        var noEvents = false

        @Option(help: ArgumentHelp("The name of a share to take away.", valueName: "name"))
        var unshare: [String] = []

        @Option(
            help: ArgumentHelp(
                "A port of the Mac's 127.0.0.1 and ::1 to forward to the guest.",
                discussion: """
                    Each connection goes through the guest agent to the guest's localhost, or to an address the guest \
                    has, as in 9000:[::1]:9000. Other forms: 8080, 8080:80 and 15353:53/udp. A new forward of a \
                    forwarded port replaces its target. Mac ports below 1024 are refused, as only root binds them. A \
                    Mac program that starts later on the same port loses its localhost clients to the forward. Clones \
                    and `osmates run` get no forwards.
                    """,
                valueName: "mac-port[:[guest-address:]guest-port][/udp]"),
            transform: PortForward.argument)
        var forward: [PortForward] = []

        @Option(
            help: ArgumentHelp("A forward to remove, such as 8080 or 15353/udp.", valueName: "mac-port[/udp]"),
            transform: PortForward.Key.argument)
        var unforward: [PortForward.Key] = []

        @Option(
            help: ArgumentHelp(
                "The number of processors.",
                discussion: "At most the Mac's processors and the engine's limit, at least the system's minimum."))
        var cpus: Int?

        @Option(
            help: ArgumentHelp(
                "The memory, such as 8G or 6144M.",
                discussion: "At most what the Mac and the engine allow, at least the system's minimum."))
        var memory: ByteCount?

        @Option(
            help: ArgumentHelp(
                "nat, shared:<name> or host-only:<name>.",
                discussion: """
                    Machines on a shared network reach each other, this Mac and the internet. On a host-only \
                    network, they reach each other and this Mac only. A name is one kind, and a name another machine \
                    uses with the other kind is refused. The machine keeps its MAC address. When osmatesd restarts, \
                    machines on either kind lose their connection for a few seconds and get new addresses. When the \
                    route this Mac takes to the internet changes, as a VPN turns on or off, machines on a shared \
                    network lose their connection for a few seconds and keep their addresses.
                    """,
                valueName: "network"))
        var network: NetworkArgument?

        @Option(
            help: ArgumentHelp(
                "A fixed address on the shared or host-only network --network names, at each start.",
                discussion: """
                    The first fixed address on a network sets its subnet, the address's /24, and the others must be \
                    in it. Use a private /24 this Mac doesn't reach already, as through Wi-Fi or a VPN. Another \
                    machine's address is refused, and so is any new address while other machines run on the network. \
                    --network without --address takes the fixed address away. Clones get an address of their own.
                    """,
                valueName: "address"))
        var address: AddressArgument?

        @Option(
            help: ArgumentHelp(
                "The Mac interface the shared network --network names sends through, such as en0, or auto.",
                discussion: """
                    By default a shared network follows the route this Mac takes to the internet, into a VPN when one \
                    turns on, and its machines lose their connection for a few seconds each time the route changes. \
                    A network that names an interface always sends through it. Name one for a machine that runs a VPN \
                    server this Mac connects to, so its traffic doesn't loop back into its own tunnel. auto follows \
                    the route again. The setting belongs to the network, so it applies to every machine on it, and \
                    it can change only while none of them runs.
                    """,
                valueName: "interface"))
        var interface: String?

        @Option(
            help: ArgumentHelp(
                "The processor name a guest on the OSMates engine sees.",
                discussion: """
                    It changes only while the machine is shut down. Windows shows it as the processor's name. The \
                    maker, speed and ID stay as they were when the machine was made.
                    """,
                valueName: "name"))
        var processorName: String?

        @Option(
            help: ArgumentHelp(
                "The disk's new size, such as 96G.",
                discussion: """
                    A disk never shrinks, and the same size asks the guest to grow into it again. The guest grows \
                    its system volume at its next start, which `osmates vm info` shows. A macOS machine's recovery \
                    container moves to the disk's new end first. A snapshot keeps its own size, which a revert to \
                    it or a clone of it gives back.
                    """))
        var disk: ByteCount?

        @Option(
            help: ArgumentHelp(
                "Record agents' sessions: off, on, video or trajectory.",
                discussion: """
                    on keeps each session for 14 days, outside Time Machine: the screenshots the agent got, a screen \
                    after each of its steps, the accessibility trees it read, its programs' output and the egress \
                    log's lines. video adds an HEVC video of the display while the agent holds the machine, without \
                    sound. trajectory adds every input the agent sends, timed on the video, and a tree after each \
                    step that changes the screen. It applies at once, to a session already going from its next call. \
                    Clones keep it, and the agent-sandbox preset turns it on. Agents can't change it or read \
                    recordings through OSMates. `osmates recordings` lists, shows and exports them.
                    """,
                valueName: "off|on|video|trajectory"))
        var record: RecordingArgument?

        @Flag(
            inversion: .prefixedNo,
            help: ArgumentHelp(
                "Mute the machine on the Mac; --no-mute plays its sound.",
                discussion: """
                    Muted, the guest still plays. macOS machines and machines on the OSMates engine have sound. On \
                    Apple Virtualization, a Linux machine has it only as a desktop from the catalog, such as \
                    ubuntu-26.04-desktop, or a clone of one. On the OSMates engine it applies at once, on Apple \
                    Virtualization from the next start. Machines that agents make or clone, and throwaway runs, start \
                    muted.
                    """))
        var mute: Bool?

        @Flag(
            inversion: .prefixedNo,
            help: ArgumentHelp(
                "Whether the guest hears the Mac's microphone. It's off on new machines and clones.",
                discussion: """
                    macOS asks once for access to the microphone. On the OSMates engine it applies at once, and the \
                    guest hears it only while it records and no agent drives the machine. On Apple Virtualization it \
                    applies from the next start, on the Mac's default input. No agent drives the machine while its \
                    run hears the microphone, and a run that starts during an agent's session records silence.
                    """))
        var microphone: Bool?

        @Flag(
            inversion: .prefixedNo,
            help: ArgumentHelp(
                "A USB camera in a Windows or Linux guest on the OSMates engine that shows the Mac's camera, at once.",
                discussion: """
                    It's off on new machines and clones. macOS asks once for access to the camera, and the camera \
                    light is on while the guest streams. While an agent drives the machine, the guest sees black. \
                    Agents can't change it.
                    """))
        var camera: Bool?

        @Option(
            help: ArgumentHelp(
                "The Mac's camera by its name, such as \"FaceTime HD Camera\", or unique ID, or default for the one "
                    + "macOS prefers.",
                valueName: "camera"))
        var cameraDevice: String?

        @Flag(
            inversion: .prefixedNo,
            help: ArgumentHelp(
                "Keep the Mac from sleeping on its own while the machine starts, runs or stops, on either engine.",
                discussion: """
                    Closing a laptop's lid, choosing Sleep and a low battery still sleep the Mac. The machine pauses \
                    then and continues when the Mac wakes. The display still turns off. It's off on new machines. \
                    Clones and `osmates run` keep it; machines that agents make or clone don't.
                    """))
        var keepAwake: Bool?

        @Flag(
            inversion: .prefixedNo,
            help: ArgumentHelp(
                "Start the machine without a window when you log in to the Mac, or resume it when it was suspended.",
                discussion: """
                    After the Mac restarts, it starts once someone logs in. With FileVault on, macOS can't log in by \
                    itself, so after a power loss the Mac waits at its login screen. Machines start one at a time, by \
                    name. OSMates notifies you of one that doesn't start: one that would leave the Mac under 4 GiB of \
                    memory, a third macOS machine, or one that failed to start twice. Clones don't keep it. \
                    Temporary machines and machines a program owns can't have it.
                    """))
        var startAtLogin: Bool?

        @Flag(
            inversion: .prefixedNo,
            help: ArgumentHelp(
                "Restart the machine when its guest agent doesn't answer for 3 minutes, at most 3 times an hour.",
                discussion: """
                    The minutes count while the machine runs and the Mac is awake, and not in a run whose guest \
                    agent never answered. OSMates shuts the machine down as `osmates vm stop` does, then starts it \
                    again, and `osmates vm events` shows each restart. After 3 restarts within an hour, also across a \
                    restart of OSMates, the machine stays stopped and OSMates notifies you. Clones don't keep it. \
                    Temporary machines can't have it.
                    """))
        var watchdog: Bool?

        @Flag(
            inversion: .prefixedNo,
            help: ArgumentHelp(
                "Run x86_64 Linux programs with Rosetta.",
                discussion: "It changes only while the machine is shut down."))
        var rosetta: Bool?

        @Flag(
            name: .customLong("3d"), inversion: .prefixedNo,
            help: ArgumentHelp(
                "Draw the machine's display with the Mac's GPU: OpenGL ES 3.0 and Vulkan on Linux, Direct3D 11 and "
                    + "Vulkan on Windows.",
                discussion: """
                    It changes only while the machine is shut down. --no-3d goes back to the engine's 2D display. A \
                    Linux machine with 3D can't be suspended or keep its memory in a snapshot. On Windows, a suspend \
                    or a snapshot with memory restarts the GPU, and most open apps quit, as Windows' own apps draw \
                    with it too. Windows machines have it unless it is turned off, and so do ubuntu-26.04-desktop, \
                    debian-13-desktop, omarchy and fedora-44-workstation-iso machines from their creation. With it \
                    off, Windows draws Direct3D on its processors.
                    """))
        var graphics3D: Bool?

        @Flag(
            name: .customLong("secure-boot"), inversion: .prefixedNo,
            help: ArgumentHelp(
                "A Linux machine's Secure Boot with Apple's default keys.",
                discussion: """
                    It changes only while the machine is shut down. The keys are Microsoft's UEFI CAs, which sign the \
                    shims of Debian, Ubuntu, Fedora and most distributions. The firmware then starts only a signed \
                    boot loader, and most distributions load only signed kernel modules. --no-secure-boot turns it off \
                    and keeps the keys. Clones keep it.
                    """))
        var secureBoot: Bool?

        @Flag(
            name: .customLong("security-key"), inversion: .prefixedNo,
            help: ArgumentHelp(
                "A FIDO2 security key in a Windows or Linux guest on the OSMates engine.",
                discussion: """
                    It changes only while the machine is shut down. Each time a site uses it, the machine's window \
                    asks you, and Touch ID or your Mac's password confirms it. Agents can't. Its passkeys stay in this \
                    machine on this Mac. --no-security-key takes it away and erases them. Clones start without one.
                    """))
        var securityKey: Bool?

        @Option(
            help: ArgumentHelp(
                "The displays of a machine on the OSMates engine, or of a Linux machine on Apple Virtualization, 1 "
                    + "to 4.",
                discussion: """
                    Linux draws each in a window of its own, and a running machine connects or disconnects them at \
                    once, as monitors plug in. On Apple Virtualization, Linux needs 3D acceleration for more than \
                    one, which needs macOS 27; a macOS machine has one. The Windows display driver draws only the \
                    first, and with more than one, that display loses its EDID modes, 120 Hz among them; Windows \
                    takes the count from its next start.
                    """,
                valueName: "count"))
        var displays: Int?

        @Flag(
            inversion: .prefixedNo,
            help: ArgumentHelp(
                "Let a Windows or Linux machine run its own hypervisor, such as WSL2, Hyper-V or KVM.",
                discussion: """
                    It changes only while the machine is shut down. It needs a Mac with an M3 chip or later, and it's \
                    off on new machines. A snapshot with memory keeps it, and a revert to one puts it back.
                    """))
        var nestedVirtualization: Bool?

        @Flag(
            name: .customLong("hdr"), inversion: .prefixedNo,
            help: ArgumentHelp(
                "An HDR display on the OSMates engine, or for a Linux machine with --3d.",
                discussion: """
                    It changes only while the machine is shut down. Its EDID says HDR10, and a 3D scanout of 16-bit \
                    floating point shows in EDR, tone mapped to the Mac's screen. No Windows or Linux display driver \
                    draws HDR yet, so the guest stays SDR. It's off on new machines.
                    """))
        var hdr: Bool?

        @OptionGroup var output: OutputOptions<MachineInfo>

        func validate() throws {
            guard
                clipboard != nil || dragAndDrop != nil || appLaunchers != nil || shortcuts != nil || !share.isEmpty
                    || !unshare.isEmpty
                    || cpus != nil
                    || memory != nil || network != nil || processorName != nil || !forward.isEmpty
                    || !unforward.isEmpty || disk != nil || record != nil || mute != nil || microphone != nil
                    || camera != nil || cameraDevice != nil
                    || keepAwake != nil || startAtLogin != nil || watchdog != nil || rosetta != nil
                    || graphics3D != nil || secureBoot != nil || securityKey != nil || displays != nil
                    || nestedVirtualization != nil || hdr != nil
            else { throw ValidationError("Name a setting to change, such as --cpus, --clipboard or --forward.") }
            guard !readOnly || !share.isEmpty else { throw ValidationError("--read-only goes with --share.") }
            if address != nil, network?.choice.network == nil {
                throw ValidationError("--address goes with --network shared:<name> or host-only:<name>.")
            }
            if interface != nil, network?.choice.network?.mode != .shared {
                throw ValidationError("--interface goes with --network shared:<name>.")
            }
            guard !noEvents || !share.isEmpty else { throw ValidationError("--no-events goes with --share.") }
        }

        func run() async throws {
            let changes =
                unshare.map { MachineSettingChange.unshare(name: $0) }
                + share.map {
                    .share(SharedFolder(name: $0.name, folder: $0.folder, readOnly: readOnly, events: !noEvents))
                }
                + [
                    clipboard.map { MachineSettingChange.clipboard($0.sharing) },
                    dragAndDrop.map { MachineSettingChange.dragAndDrop($0) },
                    appLaunchers.map { MachineSettingChange.appLaunchers($0) },
                    shortcuts.map { MachineSettingChange.shortcuts($0.profile) },
                    cpus.map { MachineSettingChange.cpuCount($0) },
                    memory.map { MachineSettingChange.memorySize($0.bytes) },
                    network.map {
                        MachineSettingChange.network(
                            $0.choice, address: address?.address, interface: interface.map(NetworkInterfaceChoice.init))
                    },
                    processorName.map { MachineSettingChange.processorName($0) },
                    record.map { MachineSettingChange.recording($0.setting) },
                    mute.map { MachineSettingChange.mute($0) },
                    microphone.map { MachineSettingChange.microphone($0) },
                    cameraDevice.map { MachineSettingChange.cameraDevice($0 == "default" ? nil : $0) },
                    camera.map { MachineSettingChange.camera($0) },
                    keepAwake.map { MachineSettingChange.keepsMacAwake($0) },
                    startAtLogin.map { MachineSettingChange.startsAtLogin($0) },
                    watchdog.map { MachineSettingChange.watchdog($0) },
                    rosetta.map { MachineSettingChange.rosetta($0) },
                    graphics3D.map { MachineSettingChange.acceleratedGraphics($0) },
                    secureBoot.map { MachineSettingChange.secureBoot($0) },
                    securityKey.map { MachineSettingChange.securityKey($0) },
                    displays.map { MachineSettingChange.displayCount($0) },
                    nestedVirtualization.map { MachineSettingChange.nestedVirtualization($0) },
                    hdr.map { MachineSettingChange.highDynamicRange($0) },
                ].compactMap(\.self)
            let service = makeService()
            if let disk {
                let growth = try await growDisk(to: disk.bytes, in: service)
                if !output.json {
                    print(describe(growth))
                }
            }
            var info: MachineInfo?
            for change in changes {
                info = try await service.change(change, of: machine)
            }
            var forwards: [ForwardStatus]?
            if !forward.isEmpty || !unforward.isEmpty {
                forwards = try await service.changeForwards(of: machine, adding: forward, removing: unforward)
            }
            // The machine's info after every change: its new size, a growth its guest still owes and its forwards.
            if output.json {
                var latest: MachineInfo
                if let info {
                    latest = info
                } else {
                    latest = try await service.info(of: machine)
                }
                if let forwards {
                    latest.forwards = forwards
                }
                try output.printJSON(latest)
                return
            }
            if info == nil, let forwards {
                print(VirtualMachineToolbox.describeForwards(forwards))
                return
            }
            guard var info else { return }
            if let forwards {
                info.forwards = forwards
            }
            var lines: [String] = []
            if clipboard != nil, let status = info.clipboard {
                lines.append(VirtualMachineToolbox.describe(status).description)
            }
            if dragAndDrop != nil {
                let on = info.configuration.map { $0.dragAndDrop != false } ?? (dragAndDrop == true)
                lines.append("Drag and drop: \(on ? "on" : "off").")
            }
            if appLaunchers != nil {
                let on = info.configuration.map { $0.appLaunchers != false } ?? (appLaunchers == true)
                lines.append(VirtualMachineToolbox.describe(appLaunchers: on))
            }
            if let shortcuts {
                lines.append("Shortcuts: \(VirtualMachineToolbox.describe(shortcuts.profile)).")
            }
            if !share.isEmpty || !unshare.isEmpty {
                lines.append(VirtualMachineToolbox.describeShares(info).description)
            }
            // A share a program in the machine can write, holding a repository whose hooks the Mac runs (ADR-0168).
            let holding = Set((info.repositoryShares ?? []).map { $0.lowercased() })
            for added in share where !readOnly && holding.contains(added.name.lowercased()) {
                lines.append(
                    Self.repositoryCaution(
                        machine: info.configuration?.name ?? info.status.name,
                        folder: added.folder.path(percentEncoded: false)))
            }
            if let forwards {
                lines.append(VirtualMachineToolbox.describeForwards(forwards).description)
            }
            if let machine = info.configuration, cpus != nil || memory != nil || network != nil {
                lines.append(
                    "\(machine.cpuCount) processors, \(ByteCount(machine.memorySize)) of memory, network "
                        + "\(NetworkChoice(machine.network))" + (info.fixedAddress.map { " at \($0)" } ?? "")
                        + (info.networkInterface.map { " through \($0)" } ?? "") + ".")
            }
            if processorName != nil, let processor = info.configuration?.processor {
                lines.append(VirtualMachineToolbox.describe(processor))
            }
            if record != nil, let machine = info.configuration {
                lines.append(VirtualMachineToolbox.describe(machine.recording ?? .off))
            }
            if mute != nil || microphone != nil, let sound = info.sound {
                lines.append(VirtualMachineToolbox.describe(sound, namesMacDevices: true))
            }
            if camera != nil || cameraDevice != nil, let status = info.camera {
                lines.append(VirtualMachineToolbox.describe(status, namesMacDevices: true))
            }
            if keepAwake != nil {
                let keeps = info.configuration.map { $0.keepsMacAwake == true } ?? (keepAwake == true)
                lines.append(VirtualMachineToolbox.describe(keepsMacAwake: keeps))
            }
            if startAtLogin != nil {
                let starts = info.configuration.map { $0.startsAtLogin == true } ?? (startAtLogin == true)
                lines.append(VirtualMachineToolbox.describe(startsAtLogin: starts))
            }
            if watchdog != nil {
                let watches = info.configuration.map { $0.watchdog == true } ?? (watchdog == true)
                lines.append(VirtualMachineToolbox.describe(watchdog: watches))
            }
            if rosetta != nil, let status = info.rosetta {
                lines.append(
                    VirtualMachineToolbox.describe(status)?.description ?? "Rosetta: off from the machine's next start."
                )
            }
            if graphics3D != nil {
                let on = info.configuration.map(\.isAcceleratedGraphicsOn) ?? (graphics3D == true)
                lines.append(VirtualMachineToolbox.describe(acceleratedGraphics: on, of: info.configuration))
            }
            if secureBoot != nil {
                lines.append(
                    Self.describe(secureBoot: info.configuration?.secureBoot ?? secureBoot, of: info.configuration))
            }
            if securityKey != nil {
                let on = info.configuration.map { $0.securityKey == true } ?? (securityKey == true)
                lines.append(VirtualMachineToolbox.describe(securityKey: on))
            }
            if displays != nil {
                let count = info.configuration.map { $0.displayCount ?? 1 } ?? displays ?? 1
                // A running machine with display ports connects them at once (ADR-0226).
                let isLive = info.displays != nil
                lines.append(
                    VirtualMachineToolbox.describe(
                        displayCount: count, guestDrawsOne: info.guestDrawsOneDisplay == true, fromNextStart: !isLive))
            }
            if nestedVirtualization != nil {
                let on = info.configuration.map { $0.nestedVirtualization == true } ?? (nestedVirtualization == true)
                lines.append(VirtualMachineToolbox.describe(nestedVirtualization: on))
            }
            if hdr != nil {
                let on =
                    info.configuration.map { $0.highDynamicRange == true && $0.takesHighDynamicRange } ?? (hdr == true)
                lines.append(
                    VirtualMachineToolbox.describe(
                        highDynamicRange: on, guestDrawsNone: info.guestDrawsNoHighDynamicRange == true,
                        fromNextStart: true))
            }
            print(lines.isEmpty ? "Changed \(machine)." : lines.joined(separator: "\n"))
        }

        // A Debug build's switch on a Windows clone keeps the keys Windows' firmware has (ADR-0193 point 11).
        static func describe(secureBoot: Bool?, of machine: MachineDetails?) -> String {
            #if DEBUG
                if secureBoot == true, let machine, DeveloperSecureBoot.isSwitch(.secureBoot(true), for: machine) {
                    return "Secure Boot: on from the machine's next start; the firmware's keys stay as they are."
                }
            #endif
            return VirtualMachineToolbox.describe(secureBoot: secureBoot)
        }

        static func repositoryCaution(machine: String, folder: String) -> String {
            "Programs in \(machine) can change files in \(folder) that this Mac runs later, such as git hooks and "
                + "editor tasks. Share a repository with --read-only, or copy it in with `osmates workspace push` "
                + "instead."
        }

        // The rule and the machine's state are checked before anything changes, as osmatesd checks them again.
        private func growDisk(to size: UInt64, in service: XPCVirtualMachineService) async throws -> DiskGrowthResult {
            let info = try await service.info(of: machine)
            let name = info.configuration?.name ?? machine
            if let current = info.configuration?.diskSize {
                do {
                    _ = try DiskGrowth.validate(current: current, requested: size)
                } catch {
                    throw ServiceError.diskNotGrowable(name, error)
                }
            }
            guard info.status.state.isFinal else { throw ServiceError.diskGrowsWhileStopped(name) }
            let job = try await service.startJob(.growDisk(machine: machine, size: size))
            guard case .diskGrowth(let growth) = try result(of: try await follow(job, in: service, quiet: output.json))
            else { throw ValidationError("Job \(job.id) has no growth.") }
            return growth
        }

        private func describe(_ growth: DiskGrowthResult) -> String {
            VirtualMachineToolbox.describe(
                growth, of: machine, info: "`osmates vm info \(ShellWords.machine(machine))`",
                events: "`osmates vm events \(ShellWords.machine(machine))`")
        }
    }
}
