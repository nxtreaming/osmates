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
                --clipboard says how a machine's clipboard meets the Mac's pasteboard: off, to-guest \
                (the Mac's content on Edit > Paste in the machine's window), to-mac (what changes in the guest while \
                its window is in front) or both. Linux shares plain text only.

                --shortcuts says how Command reaches a Windows or Linux guest from the machine's window: mac, the \
                default, makes ⌘C Ctrl+C, ⌘Tab Alt+Tab and ⌘Space the Windows or Super key; pc makes Command the \
                Windows or Super key. Agents' keys go as named either way. macOS machines get the Mac's keys as they are.

                --share gives a machine a folder of the Mac, which Windows shows under its share drive, such as \
                Z:\\name, and Linux and macOS under /mnt/osmates/name and /Volumes/osmates/name once the guest agent \
                has mounted them. A share of the same name is replaced, which is how --read-only goes on or off for \
                one. --read-only keeps the guest from changing the shares the command gives. The Mac's changes to a \
                writable share reach the guest's file watchers as changes; --no-events leaves them out for the shares \
                the command gives. --unshare takes one away.

                --forward listens on the Mac's 127.0.0.1 and ::1 and carries each connection through the guest agent \
                to the guest: to its localhost unless an address it has is given, such as 8080:80, 15353:53/udp or \
                9000:[::1]:9000. A forward of a port already forwarded replaces its target; --unforward 8080 or \
                15353/udp removes one. Mac ports below 1024 are refused: only root binds them there. A Mac program \
                that starts later on the same port loses its localhost clients to the forward until --unforward \
                removes it. Clones and `osmates run` get none.

                --cpus, --memory, --processor-name, --network, --rosetta, --3d, --secure-boot, --security-key, \
                --displays, --hdr and --nested-virtualization change only while the machine is shut down. --cpus and --memory stay within what the machine may have on this Mac: the Mac's processors and memory, its \
                engine's limits and its system's minimums. --network is nat, shared:<name> or host-only:<name>. \
                Machines on a shared network reach each other, this Mac and the internet; on a host-only network, \
                each other and this Mac only. A name is one kind: one another machine uses with the other kind is \
                refused. The machine keeps its MAC address. Machines on either lose their connection for a few \
                seconds, and get new addresses, when osmatesd restarts.

                --address gives the machine a fixed address on the shared or host-only network --network names, such \
                as --network host-only:lab --address 10.77.0.10, at each start. The first fixed address on a \
                network sets its subnet, the address's /24; the others must be in it. Use a private address in a /24 \
                this Mac does not reach already, as through its Wi-Fi or a VPN. Another \
                machine's address is refused, and so is any new address while other machines run on the network: \
                it takes fixed addresses only as it is made. --network without --address takes the fixed address \
                away. Clones get an address of the network's own.

                --record on keeps each agent's session on the machine: the screenshots it got, a screen after each of \
                its steps while it held the machine, the accessibility trees it read, its programs' output and the \
                lines the machine's egress log got, for 14 days, outside Time Machine; `osmates recordings` lists, \
                shows and exports them. --record video also \
                keeps an HEVC video of the display while the agent holds the machine, on the Mac's hardware encoder, \
                without sound. --record trajectory also keeps every input the agent sends, with its keys and text, \
                timed on the video, and a tree after each step that changes the screen. It applies at once, and an \
                agent's session already going is recorded from its next call. Clones keep it; the agent-sandbox \
                preset turns it on. Agents can't change it or read recordings through OSMates.

                --mute and --no-mute say whether the Mac plays the machine's sound; muted, the guest still plays. \
                Machines on the OSMates engine, Windows and Linux, and macOS machines have sound; on \
                Apple Virtualization a Linux machine has it only as debian-13-desktop or omarchy, or a clone of \
                one. --microphone and --no-microphone say whether the guest hears the Mac's microphone. It's off on \
                every new machine and clone. On the OSMates engine both apply at once: turned on while the machine \
                runs, macOS asks once whether OSMates may use the microphone, and the guest hears it only while it \
                records and no agent drives the machine, and silence otherwise. On Apple Virtualization both \
                apply from the next start, on the Mac's default output and input, and macOS asks once when a run \
                hears the microphone; no agent drives the machine while its run hears it, and a run started while an \
                agent's session holds the machine records silence. Machines that agents make or clone, and throwaway \
                runs, start muted.

                --camera gives a Windows or Linux machine on the OSMates engine a USB camera that shows the Mac's \
                camera, at once; --no-camera, the default, takes it out. macOS asks once whether OSMates may use the \
                camera, and the Mac's camera light is on while the guest streams. While an agent drives the machine, \
                the guest sees black. --camera-device picks the Mac's camera by its name, such as "FaceTime HD \
                Camera", or its unique ID; default follows the camera macOS prefers. Agents can't change either. \
                Clones start with the camera off.

                --keep-awake keeps the Mac from sleeping on its own while the machine starts, runs or stops, on \
                either engine; --no-keep-awake, the default, lets it sleep. Closing a laptop's lid, the Apple menu's \
                Sleep and a low battery still sleep the Mac; the machine pauses then and continues when the Mac \
                wakes. The display still turns off. Clones and osmates run keep it; machines agents make or clone \
                don't.

                --start-at-login starts the machine without a window when you log in to the Mac, and resumes it when \
                it was suspended; --no-start-at-login, the default, leaves it stopped or suspended at a login. After \
                the Mac restarts, it starts once someone logs in; with FileVault on, macOS can't log in by itself, so \
                after a power loss the Mac waits at its login screen until someone does. Machines start one at a time, \
                by name; a second one that would leave the Mac less than 4 GiB of memory, a third macOS machine and \
                one that fails to start twice don't, and OSMates notifies you. Clones don't keep it; temporary \
                machines and machines a program owns can't have it.

                --watchdog restarts the machine when its guest agent doesn't answer for 3 minutes while the machine \
                runs and the Mac is awake: OSMates shuts it down as `osmates vm stop` does, waiting for Windows that \
                installs updates, turns it off if it doesn't shut down in time otherwise, and starts it again; \
                `osmates vm events` shows each restart, and why one had to wait. After 3 restarts within an hour, \
                also across a restart of OSMates, the next time it stays stopped and OSMates notifies you. Time the \
                machine is paused or the Mac sleeps doesn't count, nor a run whose guest agent never answered. \
                --no-watchdog, the default, leaves the machine running. Clones don't keep it; temporary machines \
                can't have it.

                --3d draws a Linux machine's display with the Mac's GPU, with OpenGL ES 3.0, from its next start; \
                --no-3d goes back to its engine's 2D display. A machine with it can't be suspended or keep its \
                memory in a snapshot. debian-13-desktop and omarchy machines have it from their creation.

                --secure-boot turns a Linux machine's Secure Boot on from its next start, with Apple's default keys: \
                Microsoft's UEFI CAs in db, which sign the shims of Debian, Ubuntu, Fedora and most distributions. The \
                firmware then starts only a signed boot loader, and most distributions load only signed kernel \
                modules. --no-secure-boot turns it off and keeps the keys. A Linux machine has it from its creation \
                when its image's loader is signed under Microsoft's 2011 UEFI CA, as Debian's and Ubuntu's are; \
                Fedora 44's starts without it. Clones keep it.

                --security-key gives a Windows or Linux machine on the OSMates engine a FIDO2 security key from its \
                next start, for passkeys and security keys in the guest. Each time a site uses it, the machine's \
                window asks you, and Touch ID or your Mac's password confirms it; agents can't. Its passkeys stay in \
                this machine on this Mac. --no-security-key takes it away and erases them. Clones start without one.

                --nested-virtualization lets a Windows or Linux machine run its own hypervisor from its next start, \
                such as WSL2 and Hyper-V in Windows or KVM in Linux, on a Mac with an M3 chip or later. It's off on \
                new machines; --no-nested-virtualization turns it off. A snapshot with memory keeps it, and a revert \
                to one puts it back.

                --displays gives a machine on the OSMates engine 1 to 4 displays from its next start. Linux draws each \
                in a window of its own. Windows' display driver draws only the first, and with more than one, that \
                display loses its EDID modes, 120 Hz among them.

                --hdr makes a machine's display HDR from its next start, on the OSMates engine or for a Linux machine \
                with --3d: its EDID says HDR10, and a 3D scanout of 16-bit floating point shows in EDR, tone mapped \
                to the Mac's screen. No display driver Windows or Linux has draws HDR yet, so the guest stays SDR. \
                --no-hdr, the default, turns it off.

                --processor-name renames the processor a machine on the OSMates engine shows its guest, which Windows \
                reads as the processor's name, from its next start. Its maker, speed and ID stay as they were when \
                the machine was made.

                --disk grows the disk of a machine that is shut down, such as to 96G, as a job that Control-C \
                cancels; a disk never shrinks, and the same size asks the guest again. The guest grows its system \
                volume to fill the disk at its next start, which `osmates vm info` shows. A macOS machine's recovery \
                container moves to the disk's new end first. A snapshot keeps the size it was taken with, which a \
                revert to it or a clone of it gives back. The other options apply once the disk has grown.

                A machine from a spec file changes while it runs only, and only its clipboard, shortcuts, shares, \
                forwards, --keep-awake and, on the OSMates engine, mute, microphone and camera.

                A clone made with --preset agent-sandbox takes no clipboard and no share.
                """)

        @Argument(help: "The machine's name or identifier.")
        var machine: String

        @Option(help: "off, to-guest, to-mac or both.")
        var clipboard: SharingArgument?

        @Option(help: "mac or pc.")
        var shortcuts: ShortcutsArgument?

        @Option(help: ArgumentHelp("A share's name and its folder on the Mac.", valueName: "name=folder"))
        var share: [ShareArgument] = []

        @Flag(help: "The guest only reads the shares this command gives.")
        var readOnly = false

        @Flag(help: "The Mac's changes to the shares this command gives do not reach the guest's watchers.")
        var noEvents = false

        @Option(help: ArgumentHelp("The name of a share to take away.", valueName: "name"))
        var unshare: [String] = []

        @Option(
            help: ArgumentHelp(
                "A port of the Mac's 127.0.0.1 and ::1 to forward to the guest.",
                valueName: "mac-port[:[guest-address:]guest-port][/udp]"),
            transform: PortForward.argument)
        var forward: [PortForward] = []

        @Option(
            help: ArgumentHelp("A forward to remove.", valueName: "mac-port[/udp]"),
            transform: PortForward.Key.argument)
        var unforward: [PortForward.Key] = []

        @Option(help: "The number of processors.")
        var cpus: Int?

        @Option(help: "The memory, such as 8G or 6144M.")
        var memory: ByteCount?

        @Option(help: ArgumentHelp("nat, shared:<name> or host-only:<name>.", valueName: "network"))
        var network: NetworkArgument?

        @Option(
            help: ArgumentHelp(
                "A fixed address on the shared or host-only network --network names.", valueName: "address"))
        var address: AddressArgument?

        @Option(help: ArgumentHelp("The name of the processor the guest sees, from its next start.", valueName: "name"))
        var processorName: String?

        @Option(help: "The disk's new size, such as 96G.")
        var disk: ByteCount?

        @Option(
            help: ArgumentHelp(
                "Record agents' sessions: off, on, video or trajectory.", valueName: "off|on|video|trajectory"))
        var record: RecordingArgument?

        @Flag(inversion: .prefixedNo, help: "Mute the machine on the Mac; --no-mute plays its sound.")
        var mute: Bool?

        @Flag(inversion: .prefixedNo, help: "Whether the guest hears the Mac's microphone.")
        var microphone: Bool?

        @Flag(inversion: .prefixedNo, help: "A USB camera in the guest that shows the Mac's camera.")
        var camera: Bool?

        @Option(
            help: ArgumentHelp(
                "The Mac's camera by its name or unique ID, or default for the one macOS prefers.",
                valueName: "camera"))
        var cameraDevice: String?

        @Flag(
            inversion: .prefixedNo,
            help: "Keep the Mac from sleeping on its own while the machine runs; its lid still sleeps the Mac.")
        var keepAwake: Bool?

        @Flag(inversion: .prefixedNo, help: "Start the machine without a window when you log in to the Mac.")
        var startAtLogin: Bool?

        @Flag(
            inversion: .prefixedNo,
            help: "Restart the machine when its guest agent doesn't answer for 3 minutes, at most 3 times an hour.")
        var watchdog: Bool?

        @Flag(inversion: .prefixedNo, help: "Run x86_64 Linux programs with Rosetta, from the machine's next start.")
        var rosetta: Bool?

        @Flag(
            name: .customLong("3d"), inversion: .prefixedNo,
            help: "Draw a Linux machine's display with the Mac's GPU, OpenGL ES 3.0, from its next start.")
        var graphics3D: Bool?

        @Flag(
            name: .customLong("secure-boot"), inversion: .prefixedNo,
            help: """
                A Linux machine's Secure Boot with Apple's default keys, from its next start: the firmware then starts \
                only a signed boot loader, and most distributions load only signed kernel modules.
                """)
        var secureBoot: Bool?

        @Flag(
            name: .customLong("security-key"), inversion: .prefixedNo,
            help: """
                A FIDO2 security key whose every use you confirm on the Mac, from the machine's next start; \
                --no-security-key erases its passkeys.
                """)
        var securityKey: Bool?

        @Option(
            help: ArgumentHelp(
                "The displays of a machine on the OSMates engine, 1 to 4, from its next start; Windows draws only "
                    + "the first.",
                valueName: "count"))
        var displays: Int?

        @Flag(
            inversion: .prefixedNo,
            help: "Let the machine run its own hypervisor, such as WSL2 or KVM, from its next start; M3 and later.")
        var nestedVirtualization: Bool?

        @Flag(
            name: .customLong("hdr"), inversion: .prefixedNo,
            help:
                "An HDR display from the machine's next start, on the OSMates engine or for a Linux machine with --3d.")
        var hdr: Bool?

        @OptionGroup var output: OutputOptions<MachineInfo>

        func validate() throws {
            guard
                clipboard != nil || shortcuts != nil || !share.isEmpty || !unshare.isEmpty || cpus != nil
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
                    shortcuts.map { MachineSettingChange.shortcuts($0.profile) },
                    cpus.map { MachineSettingChange.cpuCount($0) },
                    memory.map { MachineSettingChange.memorySize($0.bytes) },
                    network.map { MachineSettingChange.network($0.choice, address: address?.address) },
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
                        + "\(NetworkChoice(machine.network))" + (info.fixedAddress.map { " at \($0)" } ?? "") + ".")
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
                let on = info.configuration.map { $0.acceleratedGraphics == true } ?? (graphics3D == true)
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
                lines.append(
                    VirtualMachineToolbox.describe(
                        displayCount: count, guestDrawsOne: info.guestDrawsOneDisplay == true, fromNextStart: true))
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
                growth, of: machine, info: "`osmates vm info \(machine)`", events: "`osmates vm events \(machine)`")
        }
    }
}
